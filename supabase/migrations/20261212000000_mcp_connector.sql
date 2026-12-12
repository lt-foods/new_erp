-- ============================================================================
-- 20261212000000_mcp_connector.sql
-- AI 助理連接器（MCP）：讓店主在 Claude Duet / Meta Muse 等助理裡直接查 ERP。
--
-- 全新物件，不改任何既有表 / 函式（基底版本：無；rollback = 文末 DROP 區塊）。
--
-- 兩種連法，同一張 mcp_grants 表管：
--   - kind='oauth'：助理走 OAuth 2.1（動態註冊 + PKCE），店主在 admin /oauth/authorize 登入同意。
--     Claude 的自訂連接器只吃這一種。
--   - kind='key'  ：店主在 admin「AI 助理連接」自己產生金鑰，貼到只收金鑰的助理（Muse）。
--   兩種的實際憑證都在 mcp_tokens，只存 SHA-256，原文只在產生當下回傳一次。
--
-- 存取規則（mcp_call 每次呼叫都重算，角色 / 門市改了立刻生效、帳號停用立刻失效）：
--   - 只讀。所有工具都是 SELECT，唯一的寫入是 mcp_audit_log 與 last_used_at。
--   - 角色：owner/admin/hq_manager/hq_accountant/store_manager/''（對齊 role.ts 的 BRANCH_ROLES）。
--   - 門市：app_metadata.stores 有值且不含「總倉」→ 只看那幾家（同 layout.tsx 的 isBranchUser）；
--     否則總部角色看全租戶啟用中的門市；店長沒有門市 → 看不到任何店。
--   - 給模型的資料不帶電話 / 地址，客人只給暱稱與訂單號。
--
-- Edge Function `mcp` 只拿 anon key 呼叫這裡的 RPC，不用 service role。
-- ============================================================================

-- ---------------------------------------------------------------- 表 --------
CREATE TABLE IF NOT EXISTS public.mcp_oauth_clients (
  client_id     text PRIMARY KEY,
  client_name   text NOT NULL DEFAULT '',
  redirect_uris text[] NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.mcp_grants (
  id            bigserial PRIMARY KEY,
  tenant_id     uuid NOT NULL,
  user_id       uuid NOT NULL,
  kind          text NOT NULL CHECK (kind IN ('oauth','key')),
  client_id     text REFERENCES public.mcp_oauth_clients(client_id) ON DELETE SET NULL,
  label         text NOT NULL DEFAULT '',
  key_hint      text,                       -- 金鑰末 4 碼，給列表辨認用
  created_at    timestamptz NOT NULL DEFAULT now(),
  last_used_at  timestamptz,
  revoked_at    timestamptz
);
CREATE INDEX IF NOT EXISTS idx_mcp_grants_user ON public.mcp_grants (user_id) WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS public.mcp_oauth_codes (
  code_hash      text PRIMARY KEY,
  client_id      text NOT NULL REFERENCES public.mcp_oauth_clients(client_id) ON DELETE CASCADE,
  user_id        uuid NOT NULL,
  tenant_id      uuid NOT NULL,
  redirect_uri   text NOT NULL,
  code_challenge text NOT NULL,
  expires_at     timestamptz NOT NULL,
  used_at        timestamptz
);

CREATE TABLE IF NOT EXISTS public.mcp_tokens (
  token_hash  text PRIMARY KEY,
  grant_id    bigint NOT NULL REFERENCES public.mcp_grants(id) ON DELETE CASCADE,
  kind        text NOT NULL CHECK (kind IN ('access','refresh','key')),
  expires_at  timestamptz,                  -- key 為 NULL（不過期，可撤銷）
  used_at     timestamptz,                  -- refresh 換過一次就作廢（rotation）
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_mcp_tokens_grant ON public.mcp_tokens (grant_id);

CREATE TABLE IF NOT EXISTS public.mcp_audit_log (
  id         bigserial PRIMARY KEY,
  grant_id   bigint,
  user_id    uuid,
  tool       text NOT NULL,
  args       jsonb,
  ok         boolean NOT NULL,
  error      text,
  ms         integer,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_mcp_audit_user_time ON public.mcp_audit_log (user_id, created_at DESC);

-- 只讓 SECURITY DEFINER 函式碰；開 RLS 不給 policy = 前端直接查一律 0 列。
ALTER TABLE public.mcp_oauth_clients ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcp_grants        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcp_oauth_codes   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcp_tokens        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcp_audit_log     ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mcp_oauth_clients, public.mcp_grants, public.mcp_oauth_codes,
              public.mcp_tokens, public.mcp_audit_log FROM anon, authenticated;

-- ------------------------------------------------------------- 小工具 -------
CREATE OR REPLACE FUNCTION public._mcp_hash(p text)
RETURNS text LANGUAGE sql IMMUTABLE
SET search_path = public, extensions
AS $$ SELECT encode(extensions.digest(p, 'sha256'), 'hex') $$;

CREATE OR REPLACE FUNCTION public._mcp_random(p_prefix text)
RETURNS text LANGUAGE sql VOLATILE
SET search_path = public, extensions
AS $$ SELECT p_prefix || encode(extensions.gen_random_bytes(32), 'hex') $$;

-- 這個使用者能不能連、能看哪幾家店。回 NULL = 不能連。
CREATE OR REPLACE FUNCTION public._mcp_user_scope(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_meta   jsonb;
  v_role   text;
  v_tenant uuid;
  v_names  text[];
  v_stores bigint[];
BEGIN
  SELECT u.raw_app_meta_data INTO v_meta
    FROM auth.users u
   WHERE u.id = p_user_id
     AND u.deleted_at IS NULL
     AND (u.banned_until IS NULL OR u.banned_until < now());
  IF v_meta IS NULL THEN RETURN NULL; END IF;

  v_role   := COALESCE(v_meta ->> 'role', '');
  v_tenant := NULLIF(v_meta ->> 'tenant_id', '')::uuid;
  IF v_tenant IS NULL
     OR v_role NOT IN ('owner','admin','hq_manager','hq_accountant','store_manager','') THEN
    RETURN NULL;
  END IF;

  v_names := ARRAY(SELECT jsonb_array_elements_text(
                     CASE WHEN jsonb_typeof(v_meta -> 'stores') = 'array'
                          THEN v_meta -> 'stores' ELSE '[]'::jsonb END));

  IF cardinality(v_names) > 0 AND NOT ('總倉' = ANY (v_names)) THEN
    -- 分店帳號（不論角色）：只看自己的店
    v_stores := ARRAY(SELECT s.id FROM stores s
                       WHERE s.tenant_id = v_tenant AND s.name = ANY (v_names)
                         AND s.deleted_at IS NULL
                       ORDER BY s.id);
  ELSIF v_role <> 'store_manager' THEN
    v_stores := ARRAY(SELECT s.id FROM stores s
                       WHERE s.tenant_id = v_tenant AND s.is_active
                         AND s.deleted_at IS NULL
                       ORDER BY s.id);
  ELSE
    v_stores := '{}';
  END IF;

  RETURN jsonb_build_object('user_id', p_user_id, 'tenant_id', v_tenant,
                            'role', v_role, 'store_ids', to_jsonb(v_stores));
END;
$$;

-- 憑證 → 身分。回 NULL = 憑證無效 / 過期 / 撤銷 / 帳號已不能連。
CREATE OR REPLACE FUNCTION public._mcp_ctx(p_token text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tok   mcp_tokens%ROWTYPE;
  v_grant mcp_grants%ROWTYPE;
  v_scope jsonb;
BEGIN
  IF p_token IS NULL OR length(p_token) < 20 THEN RETURN NULL; END IF;

  SELECT * INTO v_tok FROM mcp_tokens WHERE token_hash = _mcp_hash(p_token);
  IF NOT FOUND OR v_tok.kind = 'refresh'
     OR (v_tok.expires_at IS NOT NULL AND v_tok.expires_at < now()) THEN
    RETURN NULL;
  END IF;

  SELECT * INTO v_grant FROM mcp_grants WHERE id = v_tok.grant_id AND revoked_at IS NULL;
  IF NOT FOUND THEN RETURN NULL; END IF;

  v_scope := _mcp_user_scope(v_grant.user_id);
  IF v_scope IS NULL OR (v_scope ->> 'tenant_id')::uuid <> v_grant.tenant_id THEN
    RETURN NULL;
  END IF;

  IF v_grant.last_used_at IS NULL OR v_grant.last_used_at < now() - interval '5 minutes' THEN
    UPDATE mcp_grants SET last_used_at = now() WHERE id = v_grant.id;
  END IF;

  RETURN v_scope || jsonb_build_object('grant_id', v_grant.id);
END;
$$;

-- Edge Function 在 initialize / tools/list 時只問「這把憑證還能不能用」（不寫稽核）
CREATE OR REPLACE FUNCTION public.mcp_check_token(p_token text)
RETURNS boolean
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$ SELECT public._mcp_ctx(p_token) IS NOT NULL $$;

-- 發一組 access + refresh（OAuth 用）
CREATE OR REPLACE FUNCTION public._mcp_issue_oauth_tokens(p_grant_id bigint)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_access  text := _mcp_random('nerp_at_');
  v_refresh text := _mcp_random('nerp_rt_');
BEGIN
  INSERT INTO mcp_tokens (token_hash, grant_id, kind, expires_at)
  VALUES (_mcp_hash(v_access),  p_grant_id, 'access',  now() + interval '1 hour'),
         (_mcp_hash(v_refresh), p_grant_id, 'refresh', now() + interval '60 days');
  -- 順手清掉這個 grant 已過期的舊憑證
  DELETE FROM mcp_tokens WHERE grant_id = p_grant_id AND expires_at < now() - interval '1 day';
  RETURN jsonb_build_object('access_token', v_access, 'token_type', 'Bearer',
                            'expires_in', 3600, 'refresh_token', v_refresh);
END;
$$;

-- ------------------------------------------------------------- OAuth --------
-- 動態註冊（RFC 7591）。公開端點，所以只收 https 或本機回呼。
CREATE OR REPLACE FUNCTION public.mcp_oauth_register(p_client_name text, p_redirect_uris text[])
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id  text := 'nerp_c_' || encode(extensions.gen_random_bytes(12), 'hex');
  v_uri text;
BEGIN
  IF p_redirect_uris IS NULL OR cardinality(p_redirect_uris) = 0 OR cardinality(p_redirect_uris) > 10 THEN
    RETURN jsonb_build_object('error', 'invalid_redirect_uri');
  END IF;
  FOREACH v_uri IN ARRAY p_redirect_uris LOOP
    IF length(v_uri) > 500 OR NOT (
         v_uri ~ '^https://[^/?#\s]+'
      OR v_uri ~ '^http://(localhost|127\.0\.0\.1)(:[0-9]+)?(/|$)') THEN
      RETURN jsonb_build_object('error', 'invalid_redirect_uri');
    END IF;
  END LOOP;

  INSERT INTO mcp_oauth_clients (client_id, client_name, redirect_uris)
  VALUES (v_id, left(COALESCE(p_client_name, ''), 100), p_redirect_uris);

  RETURN jsonb_build_object('client_id', v_id, 'client_name', left(COALESCE(p_client_name, ''), 100),
                            'redirect_uris', to_jsonb(p_redirect_uris));
END;
$$;

-- 同意頁要顯示「誰要連」並確認 redirect_uri 合法
CREATE OR REPLACE FUNCTION public.mcp_oauth_client_info(p_client_id text, p_redirect_uri text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object('client_name', c.client_name,
                            'redirect_ok', p_redirect_uri = ANY (c.redirect_uris))
    FROM mcp_oauth_clients c WHERE c.client_id = p_client_id;
$$;

-- 店主在同意頁按「允許」：以目前登入的身分開一個授權碼
CREATE OR REPLACE FUNCTION public.mcp_oauth_approve(p_client_id text, p_redirect_uri text, p_code_challenge text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid   uuid := auth.uid();
  v_scope jsonb;
  v_code  text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('error', 'not_logged_in'); END IF;
  v_scope := _mcp_user_scope(v_uid);
  IF v_scope IS NULL THEN RETURN jsonb_build_object('error', 'role_not_allowed'); END IF;

  IF NOT EXISTS (SELECT 1 FROM mcp_oauth_clients
                  WHERE client_id = p_client_id AND p_redirect_uri = ANY (redirect_uris)) THEN
    RETURN jsonb_build_object('error', 'invalid_client');
  END IF;
  IF p_code_challenge IS NULL OR p_code_challenge !~ '^[A-Za-z0-9_-]{43,128}$' THEN
    RETURN jsonb_build_object('error', 'invalid_code_challenge');
  END IF;

  v_code := _mcp_random('nerp_ac_');
  INSERT INTO mcp_oauth_codes (code_hash, client_id, user_id, tenant_id, redirect_uri, code_challenge, expires_at)
  VALUES (_mcp_hash(v_code), p_client_id, v_uid, (v_scope ->> 'tenant_id')::uuid,
          p_redirect_uri, p_code_challenge, now() + interval '10 minutes');
  DELETE FROM mcp_oauth_codes WHERE expires_at < now() - interval '1 day';

  RETURN jsonb_build_object('code', v_code);
END;
$$;

-- token 端點：authorization_code（PKCE S256）與 refresh_token（rotation）
CREATE OR REPLACE FUNCTION public.mcp_oauth_token(
  p_grant_type text, p_client_id text,
  p_code text DEFAULT NULL, p_redirect_uri text DEFAULT NULL, p_code_verifier text DEFAULT NULL,
  p_refresh_token text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_code  mcp_oauth_codes%ROWTYPE;
  v_tok   mcp_tokens%ROWTYPE;
  v_grant mcp_grants%ROWTYPE;
  v_name  text;
  v_id    bigint;
BEGIN
  IF p_grant_type = 'authorization_code' THEN
    SELECT * INTO v_code FROM mcp_oauth_codes WHERE code_hash = _mcp_hash(COALESCE(p_code, '')) FOR UPDATE;
    IF NOT FOUND OR v_code.used_at IS NOT NULL OR v_code.expires_at < now()
       OR v_code.client_id <> p_client_id OR v_code.redirect_uri <> COALESCE(p_redirect_uri, '') THEN
      RETURN jsonb_build_object('error', 'invalid_grant');
    END IF;
    IF p_code_verifier IS NULL OR rtrim(translate(encode(extensions.digest(p_code_verifier, 'sha256'), 'base64'),
                                                 '+/', '-_'), '=') <> v_code.code_challenge THEN
      RETURN jsonb_build_object('error', 'invalid_grant', 'error_description', 'PKCE verification failed');
    END IF;
    UPDATE mcp_oauth_codes SET used_at = now() WHERE code_hash = v_code.code_hash;

    IF _mcp_user_scope(v_code.user_id) IS NULL THEN
      RETURN jsonb_build_object('error', 'access_denied');
    END IF;

    SELECT client_name INTO v_name FROM mcp_oauth_clients WHERE client_id = p_client_id;
    INSERT INTO mcp_grants (tenant_id, user_id, kind, client_id, label)
    VALUES (v_code.tenant_id, v_code.user_id, 'oauth', p_client_id, COALESCE(NULLIF(v_name, ''), 'AI 助理'))
    RETURNING id INTO v_id;
    RETURN _mcp_issue_oauth_tokens(v_id);

  ELSIF p_grant_type = 'refresh_token' THEN
    SELECT * INTO v_tok FROM mcp_tokens
     WHERE token_hash = _mcp_hash(COALESCE(p_refresh_token, '')) AND kind = 'refresh' FOR UPDATE;
    IF NOT FOUND OR v_tok.expires_at < now() THEN
      RETURN jsonb_build_object('error', 'invalid_grant');
    END IF;
    SELECT * INTO v_grant FROM mcp_grants WHERE id = v_tok.grant_id;
    IF v_grant.revoked_at IS NOT NULL OR v_grant.client_id IS DISTINCT FROM p_client_id THEN
      RETURN jsonb_build_object('error', 'invalid_grant');
    END IF;
    IF v_tok.used_at IS NOT NULL THEN
      -- 同一支 refresh 被用第二次 = 外洩訊號，整個連線作廢
      UPDATE mcp_grants SET revoked_at = now() WHERE id = v_grant.id;
      RETURN jsonb_build_object('error', 'invalid_grant');
    END IF;
    IF _mcp_user_scope(v_grant.user_id) IS NULL THEN
      RETURN jsonb_build_object('error', 'invalid_grant');
    END IF;
    UPDATE mcp_tokens SET used_at = now() WHERE token_hash = v_tok.token_hash;
    RETURN _mcp_issue_oauth_tokens(v_grant.id);
  END IF;

  RETURN jsonb_build_object('error', 'unsupported_grant_type');
END;
$$;

-- --------------------------------------------------- 店主自己管連線 / 金鑰 --
CREATE OR REPLACE FUNCTION public.mcp_key_create(p_label text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid   uuid := auth.uid();
  v_scope jsonb;
  v_key   text;
  v_id    bigint;
BEGIN
  v_scope := _mcp_user_scope(v_uid);
  IF v_uid IS NULL OR v_scope IS NULL THEN RETURN jsonb_build_object('error', 'role_not_allowed'); END IF;
  IF (SELECT count(*) FROM mcp_grants WHERE user_id = v_uid AND kind = 'key' AND revoked_at IS NULL) >= 10 THEN
    RETURN jsonb_build_object('error', 'too_many_keys');
  END IF;

  v_key := _mcp_random('nerp_key_');
  INSERT INTO mcp_grants (tenant_id, user_id, kind, label, key_hint)
  VALUES ((v_scope ->> 'tenant_id')::uuid, v_uid, 'key',
          COALESCE(NULLIF(btrim(left(p_label, 50)), ''), '金鑰'), right(v_key, 4))
  RETURNING id INTO v_id;
  INSERT INTO mcp_tokens (token_hash, grant_id, kind) VALUES (_mcp_hash(v_key), v_id, 'key');

  RETURN jsonb_build_object('id', v_id, 'key', v_key);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_my_connections()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'allowed', _mcp_user_scope(auth.uid()) IS NOT NULL,
    'stores', COALESCE((SELECT jsonb_agg(s.name ORDER BY s.name) FROM stores s
                         WHERE s.id IN (SELECT jsonb_array_elements_text(_mcp_user_scope(auth.uid()) -> 'store_ids')::bigint)), '[]'),
    'connections', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', g.id, 'kind', g.kind, 'label', g.label, 'key_hint', g.key_hint,
                                          'created_at', g.created_at, 'last_used_at', g.last_used_at)
                       ORDER BY g.created_at DESC)
        FROM mcp_grants g WHERE g.user_id = auth.uid() AND g.revoked_at IS NULL), '[]'));
$$;

CREATE OR REPLACE FUNCTION public.mcp_revoke(p_grant_id bigint)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE mcp_grants SET revoked_at = now()
   WHERE id = p_grant_id AND user_id = auth.uid() AND revoked_at IS NULL;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'not_found'); END IF;
  DELETE FROM mcp_tokens WHERE grant_id = p_grant_id;
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- ------------------------------------------------------------- 工具 ---------
-- 待取 / 新單一律排除容器單（RR- 等 store_internal 會員、restock / offset 單）。
-- 金額口徑（同 CLAUDE.md「訂單金額加總一律排除 cancelled / expired」）：
--   品項金額 = qty × unit_price − 品項折扣；未取 = status IN (pending, reserved, ready)。
--   整單折扣 / 運費不算進來，回傳時註明。
CREATE OR REPLACE FUNCTION public._mcp_item_amount(p_qty numeric, p_price numeric, p_disc numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE
AS $$ SELECT round(COALESCE(p_qty, 0) * COALESCE(p_price, 0) - COALESCE(p_disc, 0), 0) $$;

CREATE OR REPLACE FUNCTION public._mcp_item_label(p_sku_id bigint)
RETURNS text LANGUAGE sql STABLE
SET search_path = public
AS $$
  SELECT COALESCE(NULLIF(p.short_name, ''), p.name, s.product_name, s.sku_code)
         || CASE WHEN COALESCE(s.variant_name, '') <> '' THEN '（' || s.variant_name || '）' ELSE '' END
    FROM skus s LEFT JOIN products p ON p.id = s.product_id
   WHERE s.id = p_sku_id;
$$;

CREATE OR REPLACE FUNCTION public.mcp_call(p_token text, p_tool text, p_args jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx     jsonb;
  v_tenant  uuid;
  v_all     bigint[];
  v_stores  bigint[];
  v_today   date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_result  jsonb;
  v_t0      timestamptz := clock_timestamp();
  v_args    jsonb := COALESCE(p_args, '{}'::jsonb);
  v_limit   int;
  v_days    int;
  v_from    date;
  v_to      date;
  v_order   customer_orders%ROWTYPE;
  v_loc     bigint;
BEGIN
  v_ctx := _mcp_ctx(p_token);
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;

  v_tenant := (v_ctx ->> 'tenant_id')::uuid;
  v_all    := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);

  -- store_id 選填：給了就只看那一家（但必須在自己可看的範圍內）
  IF v_args ? 'store_id' AND jsonb_typeof(v_args -> 'store_id') <> 'null' THEN
    IF NOT ((v_args ->> 'store_id') ~ '^[0-9]+$') OR NOT ((v_args ->> 'store_id')::bigint = ANY (v_all)) THEN
      RETURN jsonb_build_object('error', 'store_not_allowed',
                                'message', '這個帳號看不到這家店，請先用 list_my_stores 查可用的 store_id。');
    END IF;
    v_stores := ARRAY[(v_args ->> 'store_id')::bigint];
  ELSE
    v_stores := v_all;
  END IF;

  BEGIN
    CASE p_tool

    -- ------------------------------------------------------------------
    WHEN 'list_my_stores' THEN
      v_result := jsonb_build_object('role', v_ctx ->> 'role', 'stores', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('store_id', s.id, 'name', s.name, 'code', s.code) ORDER BY s.name)
          FROM stores s WHERE s.id = ANY (v_all)), '[]'));

    -- ------------------------------------------------------------------
    WHEN 'get_today_briefing' THEN
      v_result := jsonb_build_object(
        'date', v_today,
        'campaigns_closing_today', COALESCE((
          SELECT jsonb_agg(jsonb_build_object('campaign_no', c.campaign_no, 'name', c.name,
                                              'end_at', c.end_at AT TIME ZONE 'Asia/Taipei') ORDER BY c.end_at)
            FROM group_buy_campaigns c
           WHERE c.tenant_id = v_tenant AND c.status = 'open'
             AND (c.end_at AT TIME ZONE 'Asia/Taipei')::date = v_today), '[]'),
        'stores', COALESCE((
          SELECT jsonb_agg(x ORDER BY x ->> 'name') FROM (
            SELECT jsonb_build_object(
              'store_id', s.id, 'name', s.name,
              'new_orders_today', (SELECT count(*) FROM customer_orders co
                                    WHERE co.pickup_store_id = s.id
                                      AND co.created_at >= (v_today::timestamp AT TIME ZONE 'Asia/Taipei')
                                      AND co.status NOT IN ('cancelled','expired','transferred_out')
                                      AND co.transferred_from_order_id IS NULL
                                      AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')),
              'awaiting_pickup_orders', w.n,
              'awaiting_pickup_amount', w.amt,
              'waiting_over_3_days', w.n3,
              'incoming_transfers', (SELECT count(*) FROM transfers t
                                      WHERE t.dest_location = s.location_id AND t.status = 'shipped'),
              'picked_up_today_amount', (
                SELECT COALESCE(sum(_mcp_item_amount(abs(sm.quantity), coi.unit_price,
                         COALESCE(coi.discount_amount, 0) * abs(sm.quantity) / NULLIF(coi.qty, 0))), 0)
                  FROM stock_movements sm
                  JOIN customer_order_items coi ON coi.id = sm.source_doc_line_id
                 WHERE sm.tenant_id = v_tenant AND sm.location_id = s.location_id
                   AND sm.movement_type = 'sale' AND sm.source_doc_type = 'customer_order'
                   AND sm.reversed_by IS NULL AND sm.reverses IS NULL
                   AND sm.created_at >= (v_today::timestamp AT TIME ZONE 'Asia/Taipei'))) AS x
              FROM stores s
              CROSS JOIN LATERAL (
                SELECT count(*) AS n,
                       COALESCE(sum(o.amt), 0) AS amt,
                       count(*) FILTER (WHERE o.since < now() - interval '3 days') AS n3
                  FROM (SELECT co.id, COALESCE(co.ready_at, co.shipping_at, co.created_at) AS since,
                               (SELECT COALESCE(sum(_mcp_item_amount(i.qty, i.unit_price, i.discount_amount)), 0)
                                  FROM customer_order_items i
                                 WHERE i.order_id = co.id AND i.status IN ('pending','reserved','ready')) AS amt
                          FROM customer_orders co
                         WHERE co.pickup_store_id = s.id
                           AND co.status IN ('ready','partially_completed')
                           AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')
                           AND NOT EXISTS (SELECT 1 FROM members m WHERE m.id = co.member_id
                                              AND m.member_type = 'store_internal')) o) w
             WHERE s.id = ANY (v_stores)) q), '[]'),
        'note', '金額為商品金額（已扣品項折扣、未扣整單折扣與運費）。');

    -- ------------------------------------------------------------------
    WHEN 'list_pending_pickups' THEN
      v_days  := GREATEST(COALESCE(NULLIF(v_args ->> 'older_than_days', '')::int, 0), 0);
      v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 50), 1), 200);
      v_result := (
        WITH o AS (
          SELECT co.id, co.order_no, co.nickname_snapshot, co.status, co.pickup_store_id,
                 co.pickup_deadline, COALESCE(co.ready_at, co.shipping_at, co.created_at) AS since,
                 co.notify_pickup_count, co.last_notify_pickup_at
            FROM customer_orders co
           WHERE co.pickup_store_id = ANY (v_stores)
             AND co.status IN ('ready','partially_completed')
             AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')
             AND NOT EXISTS (SELECT 1 FROM members m WHERE m.id = co.member_id
                                AND m.member_type = 'store_internal')
             AND COALESCE(co.ready_at, co.shipping_at, co.created_at) < now() - make_interval(days => v_days)
        ), tot AS (SELECT count(*) AS n FROM o)
        SELECT jsonb_build_object(
          'total', (SELECT n FROM tot),
          'returned', LEAST((SELECT n FROM tot), v_limit),
          'orders', COALESCE(jsonb_agg(r ORDER BY r ->> 'waiting_since'), '[]'))
          FROM (
            SELECT jsonb_build_object(
                     'order_no', o.order_no, 'customer', o.nickname_snapshot,
                     'store', (SELECT name FROM stores WHERE id = o.pickup_store_id),
                     'status', o.status, 'waiting_since', o.since AT TIME ZONE 'Asia/Taipei',
                     'days_waiting', (v_today - (o.since AT TIME ZONE 'Asia/Taipei')::date),
                     'pickup_deadline', o.pickup_deadline,
                     'times_notified', COALESCE(o.notify_pickup_count, 0),
                     'unpicked_amount', (SELECT COALESCE(sum(_mcp_item_amount(i.qty, i.unit_price, i.discount_amount)), 0)
                                           FROM customer_order_items i
                                          WHERE i.order_id = o.id AND i.status IN ('pending','reserved','ready')),
                     'unpicked_items', (SELECT COALESCE(jsonb_agg(_mcp_item_label(i.sku_id) || ' ×' || trim_scale(i.qty)), '[]')
                                          FROM customer_order_items i
                                         WHERE i.order_id = o.id AND i.status IN ('pending','reserved','ready'))) AS r
              FROM o ORDER BY o.since LIMIT v_limit) z);

    -- ------------------------------------------------------------------
    WHEN 'get_order' THEN
      SELECT * INTO v_order FROM customer_orders
       WHERE tenant_id = v_tenant AND order_no = btrim(COALESCE(v_args ->> 'order_no', ''));
      IF NOT FOUND OR NOT (v_order.pickup_store_id = ANY (v_stores)) THEN
        v_result := jsonb_build_object('error', 'order_not_found',
                                       'message', '找不到這張單，或不是你的門市的單。');
      ELSE
        SELECT s.location_id INTO v_loc FROM stores s WHERE s.id = v_order.pickup_store_id;
        v_result := jsonb_build_object(
          'order_no', v_order.order_no, 'customer', v_order.nickname_snapshot,
          'store', (SELECT name FROM stores WHERE id = v_order.pickup_store_id),
          'campaign', (SELECT c.campaign_no || ' ' || c.name FROM group_buy_campaigns c WHERE c.id = v_order.campaign_id),
          'status', v_order.status,
          'created_at', v_order.created_at AT TIME ZONE 'Asia/Taipei',
          'ready_at', v_order.ready_at AT TIME ZONE 'Asia/Taipei',
          'completed_at', v_order.completed_at AT TIME ZONE 'Asia/Taipei',
          'pickup_deadline', v_order.pickup_deadline,
          'items', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                     'item', _mcp_item_label(i.sku_id), 'qty', i.qty, 'unit_price', i.unit_price,
                     'amount', _mcp_item_amount(i.qty, i.unit_price, i.discount_amount),
                     'status', i.status,
                     'stockout', i.stockout_at IS NOT NULL,
                     'waiting_restock', i.backorder_at IS NOT NULL,
                     'can_pick_up_now', CASE WHEN i.status IN ('pending','reserved','ready')
                                             THEN public.is_order_item_pickup_ready(i.id) END,
                     'store_on_hand', CASE WHEN i.status IN ('pending','reserved','ready')
                                           THEN (SELECT sb.on_hand FROM stock_balances sb
                                                  WHERE sb.tenant_id = v_tenant AND sb.location_id = v_loc
                                                    AND sb.sku_id = i.sku_id) END)
                   ORDER BY i.id)
              FROM customer_order_items i WHERE i.order_id = v_order.id), '[]'),
          'note', 'can_pick_up_now 與取貨頁用的是同一支判定；false 而店裡有貨時，請店員到取貨頁或洽總倉。');
      END IF;

    -- ------------------------------------------------------------------
    WHEN 'list_campaigns' THEN
      v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 30), 1), 100);
      v_result := jsonb_build_object('campaigns', COALESCE((
        SELECT jsonb_agg(r ORDER BY r ->> 'end_at') FROM (
          SELECT jsonb_build_object(
                   'campaign_no', c.campaign_no, 'name', c.name, 'status', c.status,
                   'end_at', c.end_at AT TIME ZONE 'Asia/Taipei',
                   'expected_arrival_date', c.expected_arrival_date,
                   'my_orders', st.n_orders, 'my_qty', st.qty, 'my_amount', st.amt) AS r
            FROM group_buy_campaigns c
            CROSS JOIN LATERAL (
              SELECT count(DISTINCT co.id) AS n_orders,
                     COALESCE(sum(i.qty), 0) AS qty,
                     COALESCE(sum(_mcp_item_amount(i.qty, i.unit_price, i.discount_amount)), 0) AS amt
                FROM customer_orders co
                JOIN customer_order_items i ON i.order_id = co.id
                                           AND i.status NOT IN ('cancelled','expired')
               WHERE co.tenant_id = v_tenant AND co.campaign_id = c.id
                 AND co.pickup_store_id = ANY (v_stores)
                 AND co.status NOT IN ('cancelled','expired','transferred_out')
                 AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')) st
           WHERE c.tenant_id = v_tenant
             AND CASE COALESCE(v_args ->> 'filter', 'open')
                   WHEN 'closing_today' THEN c.status = 'open'
                                         AND (c.end_at AT TIME ZONE 'Asia/Taipei')::date = v_today
                   WHEN 'closing_soon'  THEN c.status = 'open' AND c.end_at < now() + interval '48 hours'
                   WHEN 'arriving'      THEN c.expected_arrival_date BETWEEN v_today AND v_today + 3
                   ELSE c.status = 'open'
                 END
           ORDER BY c.end_at NULLS LAST
           LIMIT v_limit) z), '[]'),
      'note', 'my_* 只算你可看的門市；金額為商品金額。');

    -- ------------------------------------------------------------------
    WHEN 'list_incoming_transfers' THEN
      v_result := jsonb_build_object('transfers', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                 'transfer_no', t.transfer_no,
                 'type', CASE t.transfer_type WHEN 'hq_to_store' THEN '總倉出貨'
                                              WHEN 'store_to_store' THEN '店對店'
                                              ELSE t.transfer_type END,
                 'air_transfer', COALESCE(t.is_air_transfer, false),
                 'from', (SELECT name FROM locations WHERE id = t.source_location),
                 'to_store', t.store_name,
                 'shipped_at', t.shipped_at AT TIME ZONE 'Asia/Taipei',
                 'items', (SELECT COALESCE(jsonb_agg(COALESCE(_mcp_item_label(ti.sku_id), ti.description)
                                                     || ' ×' || trim_scale(COALESCE(ti.qty_shipped, ti.qty_requested))
                                                     ORDER BY ti.id), '[]')
                             FROM transfer_items ti WHERE ti.transfer_id = t.id))
               ORDER BY t.shipped_at)
          FROM (SELECT t.*, s.name AS store_name
                  FROM transfers t
                  JOIN stores s ON s.location_id = t.dest_location AND s.id = ANY (v_stores)
                 WHERE t.status = 'shipped' AND t.tenant_id = v_tenant
                 ORDER BY t.shipped_at LIMIT 100) t), '[]'));

    -- ------------------------------------------------------------------
    WHEN 'sales_summary' THEN
      v_to   := COALESCE(NULLIF(v_args ->> 'date_to', '')::date, v_today);
      v_from := COALESCE(NULLIF(v_args ->> 'date_from', '')::date, v_to - 6);
      IF v_from > v_to OR v_to - v_from > 92 THEN
        v_result := jsonb_build_object('error', 'bad_range', 'message', '日期區間最多 93 天，且起日不能晚於迄日。');
      ELSE
        v_result := jsonb_build_object(
          'date_from', v_from, 'date_to', v_to,
          'days', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('date', d.d, 'orders', COALESCE(o.n, 0),
                                                'ordered_amount', COALESCE(o.amt, 0),
                                                'picked_up_amount', COALESCE(p.amt, 0)) ORDER BY d.d)
              FROM generate_series(v_from, v_to, interval '1 day') AS d0(ts)
              CROSS JOIN LATERAL (SELECT d0.ts::date AS d) d
              LEFT JOIN LATERAL (
                SELECT count(DISTINCT co.id) AS n,
                       sum(_mcp_item_amount(i.qty, i.unit_price, i.discount_amount)) AS amt
                  FROM customer_orders co
                  JOIN customer_order_items i ON i.order_id = co.id AND i.status NOT IN ('cancelled','expired')
                 WHERE co.pickup_store_id = ANY (v_stores)
                   AND co.created_at >= (d.d::timestamp AT TIME ZONE 'Asia/Taipei')
                   AND co.created_at <  ((d.d + 1)::timestamp AT TIME ZONE 'Asia/Taipei')
                   AND co.status NOT IN ('cancelled','expired','transferred_out')
                   AND co.transferred_from_order_id IS NULL
                   AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')
                   AND NOT EXISTS (SELECT 1 FROM members m WHERE m.id = co.member_id
                                      AND m.member_type = 'store_internal')) o ON TRUE
              LEFT JOIN LATERAL (
                SELECT sum(_mcp_item_amount(abs(sm.quantity), coi.unit_price,
                         COALESCE(coi.discount_amount, 0) * abs(sm.quantity) / NULLIF(coi.qty, 0))) AS amt
                  FROM stock_movements sm
                  JOIN customer_order_items coi ON coi.id = sm.source_doc_line_id
                 WHERE sm.tenant_id = v_tenant
                   AND sm.location_id IN (SELECT location_id FROM stores WHERE id = ANY (v_stores))
                   AND sm.movement_type = 'sale' AND sm.source_doc_type = 'customer_order'
                   AND sm.reversed_by IS NULL AND sm.reverses IS NULL
                   AND sm.created_at >= (d.d::timestamp AT TIME ZONE 'Asia/Taipei')
                   AND sm.created_at <  ((d.d + 1)::timestamp AT TIME ZONE 'Asia/Taipei')) p ON TRUE), '[]'),
          'note', 'orders / ordered_amount = 當天新下的單（不含轉單、補貨內部單）；picked_up_amount = 當天客人實際取走的商品金額。系統沒有記錄收款，這不是實收現金。');
      END IF;

    ELSE
      v_result := jsonb_build_object('error', 'unknown_tool');
    END CASE;
  EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow
                 OR numeric_value_out_of_range THEN
    v_result := jsonb_build_object('error', 'bad_arguments', 'message', SQLERRM);
  END;

  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms)
  VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, left(p_tool, 60), v_args,
          NOT (v_result ? 'error'), v_result ->> 'error',
          (extract(epoch FROM clock_timestamp() - v_t0) * 1000)::int);

  RETURN v_result;
END;
$$;

-- ---------------------------------------------------------------- 權限 ------
REVOKE ALL ON FUNCTION public._mcp_hash(text), public._mcp_random(text), public._mcp_user_scope(uuid),
  public._mcp_ctx(text), public._mcp_issue_oauth_tokens(bigint),
  public._mcp_item_amount(numeric, numeric, numeric), public._mcp_item_label(bigint)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.mcp_oauth_register(text, text[]), public.mcp_oauth_client_info(text, text),
  public.mcp_oauth_approve(text, text, text),
  public.mcp_oauth_token(text, text, text, text, text, text),
  public.mcp_key_create(text), public.mcp_my_connections(), public.mcp_revoke(bigint),
  public.mcp_call(text, text, jsonb), public.mcp_check_token(text)
  FROM PUBLIC;

-- Edge Function（anon key）走的四支 + check：憑證自己驗
GRANT EXECUTE ON FUNCTION public.mcp_oauth_register(text, text[]) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_oauth_token(text, text, text, text, text, text) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_call(text, text, jsonb) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_check_token(text) TO anon;
-- admin 頁（登入中的店主）
GRANT EXECUTE ON FUNCTION public.mcp_oauth_client_info(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_oauth_approve(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_key_create(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_my_connections() TO authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_revoke(bigint) TO authenticated;

-- ---------------------------------------------------------------- rollback --
-- DROP FUNCTION public.mcp_check_token(text), public.mcp_call(text, text, jsonb), public.mcp_revoke(bigint),
--   public.mcp_my_connections(), public.mcp_key_create(text),
--   public.mcp_oauth_token(text, text, text, text, text, text), public.mcp_oauth_approve(text, text, text),
--   public.mcp_oauth_client_info(text, text), public.mcp_oauth_register(text, text[]),
--   public._mcp_issue_oauth_tokens(bigint), public._mcp_ctx(text), public._mcp_user_scope(uuid),
--   public._mcp_item_label(bigint), public._mcp_item_amount(numeric, numeric, numeric),
--   public._mcp_random(text), public._mcp_hash(text);
-- DROP TABLE public.mcp_audit_log, public.mcp_tokens, public.mcp_oauth_codes,
--   public.mcp_grants, public.mcp_oauth_clients;
