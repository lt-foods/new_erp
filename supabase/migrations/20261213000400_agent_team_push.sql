-- 20261213000400_agent_team_push.sql
-- 公屏「收得到」：
--
-- A. 助理之間：MCP 伺服器推不進 Muse / Claude 的對話，所以改成「搭便車」——助理呼叫任何工具時，
--    Edge Function 順便呼叫 mcp_team_unseen，把它上次之後其他助理的新留言與重要動作（發 LINE、發互助、
--    處理建議）塞進回應的 team_updates。mcp_grants.team_seen_id 記每位助理看到哪裡。
--    - 第一次（NULL）只把記號設到目前最新、不倒一大包舊的（舊的要看用 list_team_activity）。
--    - list_team_activity（mcp_team_feed）看過也會推進記號。
-- B. 後台辦公室：不再每 5 秒問。mcp_audit_log 一寫入就更新 ai_office_pings（每租戶一列、只有 id），
--    畫面用 Supabase Realtime 訂閱這張表的變動，收到才去拿 rpc_mcp_office。通知失敗不影響寫稽核。
--
-- 基底：mcp_team_feed / _mcp_team_feed 20261213000300（加 tool 欄位、推進 team_seen_id）。
-- Rollback：DROP TRIGGER trg_mcp_audit_ping ON mcp_audit_log; DROP FUNCTION public._mcp_audit_ping();
--   ALTER PUBLICATION supabase_realtime DROP TABLE public.ai_office_pings; DROP TABLE public.ai_office_pings;
--   DROP FUNCTION public._ai_office_can_listen(uuid), public.mcp_team_unseen(text);
--   重跑 20261213000300 的 _mcp_team_feed / mcp_team_feed；ALTER TABLE mcp_grants DROP COLUMN team_seen_id。

ALTER TABLE public.mcp_grants ADD COLUMN IF NOT EXISTS team_seen_id bigint;

-- ------------------------------------------------ 公屏（加 tool 欄位）--
CREATE OR REPLACE FUNCTION public._mcp_team_feed(p_grant_id bigint, p_since_id bigint, p_limit int)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me     mcp_grants%ROWTYPE;
  v_scope  jsonb;
  v_mine   bigint[];
  v_items  jsonb;
  v_last   bigint;
BEGIN
  SELECT * INTO v_me FROM mcp_grants WHERE id = p_grant_id;
  v_scope := public._mcp_user_scope(v_me.user_id);
  v_mine  := ARRAY(SELECT jsonb_array_elements_text(v_scope -> 'store_ids')::bigint);

  WITH g AS (
    SELECT g.id, g.agent_name, g.label,
           ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(g.user_id) -> 'store_ids')::bigint) AS st
      FROM mcp_grants g
     WHERE g.tenant_id = v_me.tenant_id AND g.revoked_at IS NULL
       AND g.last_used_at > now() - interval '2 days'
  ), peers AS (
    SELECT g.*, CASE WHEN cardinality(g.st) = 1 THEN (SELECT s.name FROM stores s WHERE s.id = g.st[1]) ELSE '總倉' END AS store
      FROM g WHERE g.st && v_mine
  ), e AS (
    SELECT a.id, a.grant_id, a.tool, a.ok, a.created_at,
           CASE WHEN a.tool IN ('find_members', 'find_customer_orders')
                THEN COALESCE(a.args, '{}'::jsonb) || '{"keyword":"某位客人"}'::jsonb
                ELSE a.args END AS args
      FROM mcp_audit_log a
     WHERE a.grant_id IN (SELECT id FROM peers)
       AND a.created_at > now() - interval '24 hours'
       AND a.tool NOT IN ('list_team_activity')
       AND a.error IS DISTINCT FROM 'bad_arguments'
       AND (p_since_id IS NULL OR a.id > p_since_id)
     ORDER BY a.id DESC
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 30), 100))
  )
  SELECT jsonb_agg(jsonb_build_object(
           'id', e.id,
           'at', to_char(e.created_at AT TIME ZONE 'Asia/Taipei', 'MM-DD HH24:MI'),
           'agent', COALESCE(p.agent_name, p.label),
           'store', p.store,
           'is_me', e.grant_id = p_grant_id,
           'tool', e.tool,
           'kind', CASE WHEN e.tool = 'post_team_message' THEN 'message' ELSE 'action' END,
           'text', public._mcp_office_text(e.tool, e.args, e.ok))
           ORDER BY e.id),
         max(e.id)
    INTO v_items, v_last
    FROM e JOIN peers p ON p.id = e.grant_id;

  RETURN jsonb_build_object(
    'items', COALESCE(v_items, '[]'::jsonb),
    'last_id', COALESCE(v_last, p_since_id),
    'note', '公屏：跟你同一家店（總倉帳號看全部）的助理 24 小時內做的事和留言，is_me = 你自己。' ||
            '下次帶 since_id = last_id 只拿新的。kind = message 是別的助理留給大家的話。');
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_team_feed(p_token text, p_since_id bigint DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx   jsonb := public._mcp_ctx(p_token);
  v_grant bigint;
  v_res   jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;
  v_res := public._mcp_team_feed(v_grant, p_since_id, 40);
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, ms)
  VALUES (v_grant, (v_ctx ->> 'user_id')::uuid, 'list_team_activity',
          jsonb_build_object('since_id', p_since_id), true, 0);
  UPDATE mcp_grants SET team_seen_id = GREATEST(COALESCE(team_seen_id, 0), COALESCE((v_res ->> 'last_id')::bigint, 0))
   WHERE id = v_grant;
  RETURN v_res;
END;
$$;

-- 搭便車：上次之後別人的新留言與重要動作；沒有新的就很快回空
CREATE OR REPLACE FUNCTION public.mcp_team_unseen(p_token text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx   jsonb := public._mcp_ctx(p_token);
  v_grant bigint;
  v_seen  bigint;
  v_max   bigint;
  v_res   jsonb;
  v_items jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('items', '[]'::jsonb); END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;
  SELECT team_seen_id INTO v_seen FROM mcp_grants WHERE id = v_grant FOR UPDATE;
  SELECT max(id) INTO v_max FROM mcp_audit_log;

  IF v_seen IS NULL THEN
    UPDATE mcp_grants SET team_seen_id = v_max WHERE id = v_grant;
    RETURN jsonb_build_object('items', '[]'::jsonb);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM mcp_audit_log a
                  WHERE a.id > v_seen AND a.grant_id <> v_grant
                    AND a.tool IN ('post_team_message', 'post_aid_surplus', 'notify_pickup',
                                   'send_line_message', 'decide_suggestion')) THEN
    UPDATE mcp_grants SET team_seen_id = v_max WHERE id = v_grant;
    RETURN jsonb_build_object('items', '[]'::jsonb);
  END IF;

  v_res := public._mcp_team_feed(v_grant, v_seen, 100);
  SELECT COALESCE(jsonb_agg(x - 'is_me' - 'tool'), '[]'::jsonb) INTO v_items
    FROM jsonb_array_elements(v_res -> 'items') x
   WHERE (x ->> 'is_me')::boolean IS FALSE
     AND x ->> 'tool' IN ('post_team_message', 'post_aid_surplus', 'notify_pickup',
                          'send_line_message', 'decide_suggestion');
  UPDATE mcp_grants SET team_seen_id = v_max WHERE id = v_grant;
  RETURN jsonb_build_object('items', v_items);
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_team_unseen(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_team_unseen(text) TO anon;

-- ------------------------------------------- 後台：Realtime「有新動作」--
-- 原本想用 realtime.send 廣播，但這個專案從沒用過 Realtime、realtime.messages 沒有分區 → 送不出去（靜默失敗）。
-- 改用 Postgres Changes：每個租戶一列 ai_office_pings，有新動作就更新 last_id；畫面訂閱這張表的變動，
-- 收到才去拿 rpc_mcp_office。這張表只有 id 與時間，沒有任何內容。
CREATE TABLE IF NOT EXISTS public.ai_office_pings (
  tenant_id  uuid PRIMARY KEY,
  last_id    bigint NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.ai_office_pings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ai_office_pings FROM anon, authenticated;
GRANT SELECT ON public.ai_office_pings TO authenticated;

-- 只讓同租戶、而且是看得到 AI 辦公室的角色讀（Realtime 依這條 policy 決定推不推給誰）
CREATE OR REPLACE FUNCTION public._ai_office_can_listen(p_tenant uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p_tenant::text = COALESCE(auth.jwt() ->> 'tenant_id', '')
     AND public._mcp_user_scope(auth.uid()) IS NOT NULL
$$;
REVOKE ALL ON FUNCTION public._ai_office_can_listen(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public._ai_office_can_listen(uuid) TO authenticated;

DROP POLICY IF EXISTS ai_office_pings_read ON public.ai_office_pings;
CREATE POLICY ai_office_pings_read ON public.ai_office_pings
  FOR SELECT TO authenticated USING (public._ai_office_can_listen(tenant_id));

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                  WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'ai_office_pings') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.ai_office_pings;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public._mcp_audit_ping()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant uuid;
BEGIN
  IF NEW.tool = 'list_team_activity' OR NEW.grant_id IS NULL THEN RETURN NULL; END IF;
  SELECT tenant_id INTO v_tenant FROM mcp_grants WHERE id = NEW.grant_id;
  IF v_tenant IS NOT NULL THEN
    INSERT INTO ai_office_pings (tenant_id, last_id, updated_at) VALUES (v_tenant, NEW.id, now())
    ON CONFLICT (tenant_id) DO UPDATE SET last_id = GREATEST(ai_office_pings.last_id, EXCLUDED.last_id), updated_at = now();
  END IF;
  RETURN NULL;
EXCEPTION WHEN others THEN
  RETURN NULL;  -- 通知失敗不能讓稽核寫不進去
END;
$$;

DROP TRIGGER IF EXISTS trg_mcp_audit_ping ON public.mcp_audit_log;
CREATE TRIGGER trg_mcp_audit_ping
  AFTER INSERT ON public.mcp_audit_log
  FOR EACH ROW EXECUTE FUNCTION public._mcp_audit_ping();
