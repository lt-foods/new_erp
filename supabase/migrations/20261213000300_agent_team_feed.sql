-- 20261213000300_agent_team_feed.sql
-- AI 辦公室的「公屏」：每位助理做了什麼、說了什麼，其他助理都看得到。
--
-- MCP 不用換協定：助理（Muse / Claude）都是「它來問、我們回」，伺服器沒辦法在對話中途把訊息推給它。
-- 所以「收到」= 助理每次對話開始（以及做事之前）呼叫 list_team_activity，拿到上次之後別人做了什麼。
--
-- 1. _mcp_team_feed(grant, since_id, limit)：同租戶、跟我有共同門市的其他助理（總倉帳號看全部），24 小時內。
--    客人關鍵字一律換成「某位客人」（find_members / find_customer_orders 的 keyword），數字照 _mcp_mask_name 遮。
-- 2. mcp_team_feed(token, since_id)：給 MCP 的 list_team_activity；記稽核，但公屏自己不列「看公屏」這種動作。
-- 3. mcp_post_team_message(token, text)：助理在公屏上留話（≤ 200 字、每小時 20 則），存在 mcp_audit_log
--    （tool = 'post_team_message'），辦公室對話框與公屏都會出現。
-- 4. _mcp_office_text：基底 20261213000000，加 post_team_message / list_team_activity 兩句。
-- 5. rpc_mcp_office：基底 20261212000090，事件多回 store 與 kind（action / message），公屏才畫得出誰在哪家店說話；
--    不列 list_team_activity。
--
-- Rollback：DROP FUNCTION public.mcp_post_team_message(text, text), public.mcp_team_feed(text, bigint),
--   public._mcp_team_feed(bigint, bigint, int)；重跑 20261213000000 的 _mcp_office_text、20261212000090 的 rpc_mcp_office。

-- ------------------------------------------------------------ 白話句 --
CREATE OR REPLACE FUNCTION public._mcp_office_text(p_tool text, p_args jsonb, p_ok boolean)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
  SELECT CASE WHEN p_ok IS FALSE THEN '😵 ' ELSE '' END || public._mcp_mask_name(
    CASE p_tool
      WHEN 'list_my_stores'           THEN '看一下我管哪幾家店'
      WHEN 'get_today_briefing'       THEN '看今日總覽 ☀️'
      WHEN 'list_pending_pickups'     THEN '盤點誰還沒來取貨'
      WHEN 'get_order'                THEN '查訂單 ' || COALESCE(p_args ->> 'order_no', '')
      WHEN 'list_campaigns'           THEN '翻團購列表'
      WHEN 'list_scheduled_campaigns' THEN '看排定要開的團 📅'
      WHEN 'campaign_history'         THEN '查「' || COALESCE(p_args ->> 'keyword', '') || '」最近開過沒'
      WHEN 'list_incoming_transfers'  THEN '看總倉送來的貨到哪了 🚚'
      WHEN 'sales_summary'            THEN '算業績 💰'
      WHEN 'list_aid_surplus'         THEN '找總倉多派的貨'
      WHEN 'get_campaign'             THEN '看團的明細 ' || COALESCE(p_args ->> 'campaign_no', '')
      WHEN 'search_products'          THEN '找商品「' || COALESCE(p_args ->> 'keyword', '') || '」'
      WHEN 'get_stock'                THEN '清點庫存 📦'
      WHEN 'list_aid_board'           THEN '逛互助交流板'
      WHEN 'list_restock_requests'    THEN '追補貨申請'
      WHEN 'find_members'             THEN '找會員「' || COALESCE(p_args ->> 'keyword', '') || '」'
      WHEN 'find_customer_orders'     THEN '找客人的單「' || COALESCE(p_args ->> 'keyword', '') || '」'
      WHEN 'top_items'                THEN '排熱銷榜 🏆'
      WHEN 'list_stockouts'           THEN '看最近斷貨的商品'
      WHEN 'post_aid_surplus'         THEN '把多派的貨發到互助板 🤝'
      WHEN 'notify_pickup'            THEN '發到貨通知給 ' || COALESCE(p_args ->> 'sent', '0') || ' 位客人 📣'
      WHEN 'send_line_message'        THEN '用 LINE 傳訊息給 ' || COALESCE(p_args ->> 'sent', '0') || ' 位客人 💬'
      WHEN 'set_agent_profile'        THEN '我是「' || COALESCE(p_args ->> 'name', '') || '」，來上班了！'
      WHEN 'list_suggestions'         THEN '看系統有什麼事要店長確認 📋'
      WHEN 'decide_suggestion'        THEN CASE WHEN p_args ->> 'accept' = 'true' THEN '店長說好，照建議去做 ✅'
                                                ELSE '店長說先不用，略過這則建議' END
      WHEN 'get_guide'                THEN '翻操作手冊 📖'
      WHEN 'list_team_activity'       THEN '看一下公屏 📢'
      WHEN 'post_team_message'        THEN COALESCE(p_args ->> 'text', '')
      ELSE p_tool
    END)
$$;

-- ------------------------------------------------------------ 公屏 --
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
  v_ctx jsonb := public._mcp_ctx(p_token);
  v_res jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_res := public._mcp_team_feed((v_ctx ->> 'grant_id')::bigint, p_since_id, 40);
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, ms)
  VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, 'list_team_activity',
          jsonb_build_object('since_id', p_since_id), true, 0);
  RETURN v_res;
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_post_team_message(p_token text, p_text text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx   jsonb := public._mcp_ctx(p_token);
  v_grant bigint;
  v_text  text := btrim(regexp_replace(COALESCE(p_text, ''), '\s+', ' ', 'g'));
  v_id    bigint;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;
  IF v_text = '' OR length(v_text) > 200 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', 'text 要 1～200 字。');
  END IF;
  IF (SELECT count(*) FROM mcp_audit_log
       WHERE grant_id = v_grant AND tool = 'post_team_message' AND created_at > now() - interval '1 hour') >= 20 THEN
    RETURN jsonb_build_object('error', 'rate_limited', 'message', '一小時最多留 20 則，等一下再說。');
  END IF;
  v_text := public._mcp_mask_name(v_text);  -- 數字（電話、會員號）一律遮掉
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, ms)
  VALUES (v_grant, (v_ctx ->> 'user_id')::uuid, 'post_team_message', jsonb_build_object('text', v_text), true, 0)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'text', v_text,
                            'note', '已貼到公屏，同店（與總倉）的助理和後台 AI 辦公室都看得到。');
END;
$$;

-- --------------------------------------------- 後台 AI 辦公室（基底 20261212000090）--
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
BEGIN
  IF v_me IS NULL THEN RETURN jsonb_build_object('allowed', false); END IF;
  v_tenant := (v_me ->> 'tenant_id')::uuid;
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
           'at', e.created_at, 'text', public._mcp_office_text(e.tool, e.args, e.ok))
           ORDER BY e.id), '[]')
    INTO v_events
    FROM (SELECT a.* FROM mcp_audit_log a
           WHERE a.grant_id = ANY (COALESCE(v_ids, '{}'))
             AND a.created_at > now() - interval '24 hours'
             AND a.tool <> 'list_team_activity'
             AND (p_since_id IS NULL OR a.id > p_since_id)
           ORDER BY a.id DESC LIMIT 60) e;

  RETURN jsonb_build_object('allowed', true, 'agents', COALESCE(v_agents, '[]'::jsonb), 'events', v_events);
END;
$$;

REVOKE ALL ON FUNCTION public._mcp_team_feed(bigint, bigint, int) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_team_feed(text, bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_post_team_message(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_team_feed(text, bigint), public.mcp_post_team_message(text, text) TO anon;
REVOKE ALL ON FUNCTION public.rpc_mcp_office(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_mcp_office(bigint) TO authenticated;
