-- 網站推播給店員：助理在公屏「指定留言」給某家店／某位助理時，推一則手機通知給收件人。
--
-- 店員在後台（AI 助理連接 / AI 辦公室）按「開啟手機通知」→ 瀏覽器訂閱 → rpc_staff_push_subscribe 存起來。
-- mcp 函式在 post_team_message 成功、而且有指定對象時，用 service key 呼叫 _mcp_push_targets(訊息 id)
-- 拿收件人的訂閱，再用 VAPID（跟會員推播同一組）送出；推不到（404 / 410）就把那筆訂閱刪掉。
--
-- 收件人：
--   to_agent（to_grant_id）→ 那個助理的帳號
--   to_store（store_id > 0）→ 只管那一家店的帳號
--   總倉（store_id = 0）    → 管多家店的帳號（總倉／管理員）
-- 發訊息的人自己不推。只對「有訂閱的人」算權限範圍，所以不會掃全部帳號。
--
-- 只推指定留言；給大家的公告、系統操作都不推。
-- 新表、新函式，沒有改任何既有函式。
-- 回退：DROP FUNCTION public._mcp_push_targets(bigint), public.rpc_staff_push_subscribe(text, text, text, text),
--       public.rpc_staff_push_unsubscribe(text), public.rpc_staff_push_status(text); DROP TABLE public.staff_push_subscriptions;

CREATE TABLE IF NOT EXISTS public.staff_push_subscriptions (
  id          bigserial PRIMARY KEY,
  tenant_id   uuid NOT NULL,
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  endpoint    text NOT NULL UNIQUE,
  p256dh      text NOT NULL,
  auth        text NOT NULL,
  user_agent  text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  last_ok_at  timestamptz
);
CREATE INDEX IF NOT EXISTS staff_push_subscriptions_user_idx ON public.staff_push_subscriptions (tenant_id, user_id);
-- 只走下面的函式，不開直接讀寫
ALTER TABLE public.staff_push_subscriptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.staff_push_subscriptions FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.rpc_staff_push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope jsonb := public._mcp_user_scope(auth.uid());
BEGIN
  IF v_scope IS NULL THEN RETURN jsonb_build_object('error', 'not_allowed'); END IF;
  IF p_endpoint IS NULL OR p_endpoint !~ '^https://' OR length(p_endpoint) > 1000
     OR COALESCE(p_p256dh, '') = '' OR COALESCE(p_auth, '') = '' THEN
    RETURN jsonb_build_object('error', 'bad_arguments');
  END IF;
  INSERT INTO staff_push_subscriptions (tenant_id, user_id, endpoint, p256dh, auth, user_agent)
  VALUES ((v_scope ->> 'tenant_id')::uuid, auth.uid(), p_endpoint, p_p256dh, p_auth, left(p_user_agent, 300))
  ON CONFLICT (endpoint) DO UPDATE
    SET tenant_id = EXCLUDED.tenant_id, user_id = EXCLUDED.user_id, p256dh = EXCLUDED.p256dh,
        auth = EXCLUDED.auth, user_agent = EXCLUDED.user_agent, created_at = now();
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_staff_push_unsubscribe(p_endpoint text)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$
  WITH d AS (DELETE FROM staff_push_subscriptions WHERE endpoint = p_endpoint AND user_id = auth.uid() RETURNING 1)
  SELECT jsonb_build_object('ok', true, 'removed', (SELECT count(*) FROM d));
$$;

-- 這台裝置的訂閱還在不在（被推播服務刪掉的話會不見）
CREATE OR REPLACE FUNCTION public.rpc_staff_push_status(p_endpoint text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'subscribed', EXISTS (SELECT 1 FROM staff_push_subscriptions WHERE endpoint = p_endpoint AND user_id = auth.uid()),
    'devices', (SELECT count(*) FROM staff_push_subscriptions WHERE user_id = auth.uid()));
$$;

REVOKE ALL ON FUNCTION public.rpc_staff_push_subscribe(text, text, text, text),
                       public.rpc_staff_push_unsubscribe(text),
                       public.rpc_staff_push_status(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_staff_push_subscribe(text, text, text, text),
                          public.rpc_staff_push_unsubscribe(text),
                          public.rpc_staff_push_status(text) TO authenticated;

-- 給 mcp 函式（service key）用：某則指定留言要推給誰、推什麼
CREATE OR REPLACE FUNCTION public._mcp_push_targets(p_msg_id bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_a      mcp_audit_log%ROWTYPE;
  v_from   mcp_grants%ROWTYPE;
  v_to_g   bigint;
  v_to_s   bigint;
  v_to_u   uuid;
  v_fst    bigint[];
  v_who    text;
  v_subs   jsonb;
BEGIN
  SELECT * INTO v_a FROM mcp_audit_log WHERE id = p_msg_id AND tool = 'post_team_message' AND ok;
  IF NOT FOUND OR NOT (v_a.args ? 'to_label') THEN RETURN jsonb_build_object('subs', '[]'::jsonb); END IF;
  SELECT * INTO v_from FROM mcp_grants WHERE id = v_a.grant_id;
  v_to_g := (v_a.args ->> 'to_grant_id')::bigint;
  v_to_s := (v_a.args ->> 'to_store_id')::bigint;
  IF v_to_g IS NOT NULL THEN
    SELECT user_id INTO v_to_u FROM mcp_grants WHERE id = v_to_g AND tenant_id = v_from.tenant_id;
  END IF;

  v_fst := ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(v_from.user_id) -> 'store_ids')::bigint);
  v_who := COALESCE(v_from.agent_name, v_from.label, '助理') ||
           CASE WHEN cardinality(v_fst) = 1 THEN '（' || COALESCE((SELECT s.name FROM stores s WHERE s.id = v_fst[1]), '') || '）'
                ELSE '（總倉）' END;

  WITH u AS (
    SELECT DISTINCT p.user_id,
           ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(p.user_id) -> 'store_ids')::bigint) AS st
      FROM staff_push_subscriptions p
     WHERE p.tenant_id = v_from.tenant_id AND p.user_id <> v_from.user_id
  ), r AS (
    SELECT u.user_id FROM u
     WHERE (v_to_u IS NOT NULL AND u.user_id = v_to_u)
        OR (v_to_g IS NULL AND v_to_s > 0 AND cardinality(u.st) = 1 AND u.st[1] = v_to_s)
        OR (v_to_g IS NULL AND v_to_s = 0 AND cardinality(u.st) > 1)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', p.id, 'endpoint', p.endpoint, 'p256dh', p.p256dh, 'auth', p.auth)), '[]'::jsonb)
    INTO v_subs
    FROM staff_push_subscriptions p JOIN r ON r.user_id = p.user_id
   WHERE p.tenant_id = v_from.tenant_id;

  RETURN jsonb_build_object(
    'title', '💬 ' || v_who || ' 留言給' || (v_a.args ->> 'to_label'),
    'body',  v_a.args ->> 'text',
    'tag',   'team-msg-' || p_msg_id,
    'path',  'ai-office/',
    'subs',  v_subs);
END;
$$;
REVOKE ALL ON FUNCTION public._mcp_push_targets(bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._mcp_push_targets(bigint) TO service_role;
