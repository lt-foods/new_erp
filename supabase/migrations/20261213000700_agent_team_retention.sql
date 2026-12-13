-- 公屏保留期：留言（post_team_message）放 7 天、系統操作（其餘 mcp_audit_log）放 3 天，超過的每天刪掉。
-- 公屏 / 後台 AI 辦公室的顯示範圍跟著改成 7 天 / 3 天（原本只看 24 小時）。
--
-- 檢查過：mcp_audit_log 上所有判斷（每小時留言上限、mcp_team_unseen、建議）都只看 24 小時內，
-- 3 天後刪掉不影響任何功能；動作收據在另一張表 mcp_action_receipts，不受影響。
--
-- 基底：_mcp_team_feed / rpc_mcp_office ← 20261213000600_agent_team_msg_only.sql
-- 回退：SELECT cron.unschedule('mcp-audit-purge'); DROP FUNCTION public._mcp_audit_purge();
--       重跑 20261213000600 的兩支函式。（刪掉的紀錄救不回來。）

CREATE OR REPLACE FUNCTION public._mcp_audit_purge()
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_n integer;
BEGIN
  DELETE FROM mcp_audit_log
   WHERE created_at < now() - CASE WHEN tool = 'post_team_message' THEN interval '7 days' ELSE interval '3 days' END;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$;
REVOKE ALL ON FUNCTION public._mcp_audit_purge() FROM PUBLIC, anon, authenticated;

-- 每天台北 04:13（UTC 20:13）
SELECT cron.schedule('mcp-audit-purge', '13 20 * * *', 'SELECT public._mcp_audit_purge()');

CREATE OR REPLACE FUNCTION public._mcp_team_feed(p_grant_id bigint, p_since_id bigint, p_limit int)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me     mcp_grants%ROWTYPE;
  v_scope  jsonb;
  v_mine   bigint[];
  v_single bigint;   -- 只管一家店的助理：那家店；總倉助理：0
  v_items  jsonb;
  v_last   bigint;
BEGIN
  SELECT * INTO v_me FROM mcp_grants WHERE id = p_grant_id;
  v_scope  := public._mcp_user_scope(v_me.user_id);
  v_mine   := ARRAY(SELECT jsonb_array_elements_text(v_scope -> 'store_ids')::bigint);
  v_single := CASE WHEN cardinality(v_mine) = 1 THEN v_mine[1] ELSE 0 END;

  WITH g AS (
    SELECT g.id, g.agent_name, g.label,
           ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(g.user_id) -> 'store_ids')::bigint) AS st
      FROM mcp_grants g
     WHERE g.tenant_id = v_me.tenant_id AND g.revoked_at IS NULL
       AND g.last_used_at > now() - interval '2 days'
  ), allg AS (
    SELECT g.*, g.st && v_mine AS peer,
           CASE WHEN cardinality(g.st) = 1 THEN (SELECT s.name FROM stores s WHERE s.id = g.st[1]) ELSE '總倉' END AS store
      FROM g
  ), e AS (
    SELECT a.id, a.grant_id, a.tool, a.ok, a.created_at,
           CASE WHEN a.tool IN ('find_members', 'find_customer_orders')
                THEN COALESCE(a.args, '{}'::jsonb) || '{"keyword":"某位客人"}'::jsonb
                ELSE a.args END AS args,
           COALESCE(a.tool = 'post_team_message' AND a.grant_id <> p_grant_id AND (
              (a.args ->> 'to_grant_id')::bigint = p_grant_id
              OR (a.args ->> 'to_store_id')::bigint = v_single), false) AS for_you
      FROM mcp_audit_log a
     WHERE a.grant_id IN (SELECT id FROM allg)
       AND a.created_at > now() - interval '7 days'   -- 留言放 7 天（20261213000700）
       AND a.tool = 'post_team_message'   -- 20261213000600：助理之間只看留言
       AND a.error IS DISTINCT FROM 'bad_arguments'
       AND (p_since_id IS NULL OR a.id > p_since_id)
       AND (a.grant_id IN (SELECT id FROM allg WHERE peer)
            OR (a.tool = 'post_team_message' AND (
                  (a.args ->> 'to_grant_id')::bigint = p_grant_id
                  OR (a.args ->> 'to_store_id')::bigint = v_single)))
     ORDER BY a.id DESC
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 30), 100))
  )
  SELECT jsonb_agg(jsonb_build_object(
           'id', e.id,
           'at', to_char(e.created_at AT TIME ZONE 'Asia/Taipei', 'MM-DD HH24:MI'),
           'agent', COALESCE(p.agent_name, p.label),
           'store', p.store,
           'is_me', e.grant_id = p_grant_id,
           'for_you', e.for_you,
           'tool', e.tool,
           'kind', 'message',
           'tag', CASE WHEN e.args ? 'to_label' THEN '留言' ELSE '公告' END,
           'text', public._mcp_office_text(e.tool, e.args, e.ok))
           ORDER BY e.id),
         max(e.id)
    INTO v_items, v_last
    FROM e JOIN allg p ON p.id = e.grant_id;

  RETURN jsonb_build_object(
    'items', COALESCE(v_items, '[]'::jsonb),
    'last_id', COALESCE(v_last, p_since_id),
    'note', '公屏：跟你同一家店（總倉帳號看全部）的助理 7 天內的留言（tag：公告 = 給大家、留言 = 指定給某人），is_me = 你自己。' ||
            'for_you = 指定留給你（或你這家店）的話，一定要先告訴店長。' ||
            '別的助理的系統操作不會出現在這裡；做完重要的事要自己用 post_team_message 說一聲。下次帶 since_id = last_id 只拿新的。');
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_mcp_office(p_since_id bigint DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me     jsonb := public._mcp_user_scope(auth.uid());
  v_tenant uuid;
  v_mine   bigint[];
  v_ids    bigint[];
  v_agents jsonb;
  v_events jsonb;
  v_all    boolean;   -- 管理員層級看全部（含系統操作），其他人只看留言
BEGIN
  IF v_me IS NULL THEN RETURN jsonb_build_object('allowed', false); END IF;
  v_tenant := (v_me ->> 'tenant_id')::uuid;
  v_all    := COALESCE(v_me ->> 'role', '') IN ('owner', 'admin', '');
  v_mine   := ARRAY(SELECT jsonb_array_elements_text(v_me -> 'store_ids')::bigint);

  WITH g AS (
    SELECT g.*, public._mcp_user_scope(g.user_id) AS sc
      FROM mcp_grants g
     WHERE g.tenant_id = v_tenant AND g.revoked_at IS NULL
       AND g.last_used_at > now() - interval '30 days'
  ), v AS (
    SELECT g.*, ARRAY(SELECT jsonb_array_elements_text(g.sc -> 'store_ids')::bigint) AS st
      FROM g WHERE g.sc IS NOT NULL
  )
  SELECT array_agg(v.id),
         jsonb_agg(jsonb_build_object(
           'grant_id', v.id,
           'label', v.label,
           'client', v.client_name,
           'agent_name', v.agent_name,
           'look', COALESCE(v.agent_look, '{}'::jsonb),
           'role', v.sc ->> 'role',
           -- 總倉帳號 / 管全部店的帳號在倉庫，分店帳號在商店
           'zone', CASE WHEN cardinality(v.st) = 1 THEN 'store' ELSE 'warehouse' END,
           'store', CASE WHEN cardinality(v.st) = 1 THEN (SELECT s.name FROM stores s WHERE s.id = v.st[1])
                         ELSE '總倉' END,
           'staff', COALESCE((SELECT COALESCE(u.raw_user_meta_data ->> 'display_name', u.raw_user_meta_data ->> 'name')
                                FROM auth.users u WHERE u.id = v.user_id), NULL),
           'last_used_at', v.last_used_at)
           ORDER BY v.last_used_at DESC)
    INTO v_ids, v_agents
    FROM v
   WHERE v.st && v_mine;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', e.id, 'grant_id', e.grant_id, 'tool', e.tool, 'ok', e.ok,
           'kind', CASE WHEN e.tool = 'post_team_message' THEN 'message' ELSE 'action' END,
           'tag', CASE WHEN e.tool <> 'post_team_message' THEN '系統'
                       WHEN e.args ? 'to_label' THEN '留言' ELSE '公告' END,
           'at', e.created_at, 'text', public._mcp_office_text(e.tool, e.args, e.ok))
           ORDER BY e.id), '[]')
    INTO v_events
    FROM (SELECT a.* FROM mcp_audit_log a
           WHERE a.grant_id = ANY (COALESCE(v_ids, '{}'))
             -- 留言 7 天、系統操作 3 天（20261213000700，超過的每天清掉）
             AND a.created_at > now() - CASE WHEN a.tool = 'post_team_message' THEN interval '7 days' ELSE interval '3 days' END
             AND a.tool <> 'list_team_activity'
             AND (v_all OR a.tool = 'post_team_message')
             AND (p_since_id IS NULL OR a.id > p_since_id)
           ORDER BY a.id DESC LIMIT 150) e;

  RETURN jsonb_build_object('allowed', true, 'see_all', v_all, 'agents', COALESCE(v_agents, '[]'::jsonb), 'events', v_events);
END;
$$;


SELECT public._mcp_audit_purge();
