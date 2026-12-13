-- 20261213000500_agent_team_direct_msg.sql
-- 公屏「指定留言」：post_team_message 可以指定給某家店（to_store）或某位助理（to_agent），
-- 被指定的助理下次被叫醒時一定會收到，而且要先告訴店長。
--
-- 1. mcp_post_team_message(token, text, to_store, to_agent)：基底 20261213000300（舊的兩參數版 DROP）。
--    to_agent 用助理名字（set_agent_profile 的 name）找；to_store 用店名（「松山」「松山店」都可），「總倉」= 總倉的助理。
--    找不到就回錯誤並列出可以選的名字。args 存 to_grant_id / to_store_id（0 = 總倉）/ to_label。
-- 2. _mcp_team_feed：基底 20261213000400。指定給我的留言就算對方不是同店也看得到，並標 for_you = true。
--    「給我」= to_grant_id 是我，或 to_store_id 是我那家店（只管一家店的助理），或 to_store_id = 0 且我是總倉助理。
-- 3. mcp_team_unseen：基底 20261213000400。for_you 的留言一律帶回（另外列在 for_you），並註明「一定要先告訴店長」。
-- 4. _mcp_office_text：基底 20261213000300，指定留言顯示「→ 對象：內容」。
--
-- Rollback：DROP FUNCTION public.mcp_post_team_message(text, text, text, text)；重跑 20261213000300 的
--   mcp_post_team_message（兩參數版）與 _mcp_office_text、20261213000400 的 _mcp_team_feed / mcp_team_unseen。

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
      WHEN 'post_team_message'        THEN CASE WHEN COALESCE(p_args ->> 'to_label', '') <> ''
                                                THEN '→ ' || (p_args ->> 'to_label') || '：' ELSE '' END
                                           || COALESCE(p_args ->> 'text', '')
      ELSE p_tool
    END)
$$;

-- ------------------------------------------------------------ 留言 --
DROP FUNCTION IF EXISTS public.mcp_post_team_message(text, text);

CREATE OR REPLACE FUNCTION public.mcp_post_team_message(p_token text, p_text text,
                                                        p_to_store text DEFAULT NULL, p_to_agent text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx      jsonb := public._mcp_ctx(p_token);
  v_grant    bigint;
  v_tenant   uuid;
  v_text     text := btrim(regexp_replace(COALESCE(p_text, ''), '\s+', ' ', 'g'));
  v_to_store text := NULLIF(btrim(COALESCE(p_to_store, '')), '');
  v_to_agent text := NULLIF(btrim(COALESCE(p_to_agent, '')), '');
  v_to_gid   bigint;
  v_to_sid   bigint;
  v_label    text;
  v_n        int;
  v_args     jsonb;
  v_id       bigint;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_grant  := (v_ctx ->> 'grant_id')::bigint;
  v_tenant := (v_ctx ->> 'tenant_id')::uuid;
  IF v_text = '' OR length(v_text) > 200 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', 'text 要 1～200 字。');
  END IF;
  IF v_to_store IS NOT NULL AND v_to_agent IS NOT NULL THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', 'to_store 和 to_agent 只能擇一。');
  END IF;
  IF (SELECT count(*) FROM mcp_audit_log
       WHERE grant_id = v_grant AND tool = 'post_team_message' AND created_at > now() - interval '1 hour') >= 20 THEN
    RETURN jsonb_build_object('error', 'rate_limited', 'message', '一小時最多留 20 則，等一下再說。');
  END IF;

  IF v_to_agent IS NOT NULL THEN
    SELECT count(*), min(g.id) INTO v_n, v_to_gid
      FROM mcp_grants g
     WHERE g.tenant_id = v_tenant AND g.revoked_at IS NULL AND g.id <> v_grant
       AND lower(btrim(g.agent_name)) = lower(v_to_agent);
    IF v_n <> 1 THEN
      RETURN jsonb_build_object('error', CASE WHEN v_n = 0 THEN 'not_found' ELSE 'ambiguous' END,
        'message', CASE WHEN v_n = 0 THEN '找不到叫「' || v_to_agent || '」的助理。'
                        ELSE '有好幾位助理叫「' || v_to_agent || '」，改用 to_store 指定店。' END,
        'agents', (SELECT COALESCE(jsonb_agg(DISTINCT g.agent_name), '[]'::jsonb) FROM mcp_grants g
                    WHERE g.tenant_id = v_tenant AND g.revoked_at IS NULL AND g.agent_name IS NOT NULL
                      AND g.id <> v_grant AND g.last_used_at > now() - interval '30 days'));
    END IF;
    SELECT agent_name INTO v_label FROM mcp_grants WHERE id = v_to_gid;
  ELSIF v_to_store IS NOT NULL THEN
    IF v_to_store IN ('總倉', '總部', '倉庫') THEN
      v_to_sid := 0; v_label := '總倉';
    ELSE
      SELECT count(*), min(s.id) INTO v_n, v_to_sid
        FROM stores s
       WHERE s.tenant_id = v_tenant AND s.is_active
         AND (s.name = v_to_store OR s.name = v_to_store || '店' OR regexp_replace(s.name, '店$', '') = v_to_store
              OR s.code = v_to_store);
      IF v_n <> 1 THEN
        RETURN jsonb_build_object('error', 'not_found', 'message', '找不到「' || v_to_store || '」這家店，或有好幾家同名。',
          'stores', (SELECT COALESCE(jsonb_agg(s.name ORDER BY s.name), '[]'::jsonb) FROM stores s
                      WHERE s.tenant_id = v_tenant AND s.is_active));
      END IF;
      SELECT name INTO v_label FROM stores WHERE id = v_to_sid;
    END IF;
  END IF;

  v_text := public._mcp_mask_name(v_text);  -- 數字（電話、會員號）一律遮掉
  v_args := jsonb_build_object('text', v_text);
  IF v_label IS NOT NULL THEN
    v_args := v_args || jsonb_build_object('to_label', v_label, 'to_grant_id', v_to_gid, 'to_store_id', v_to_sid);
  END IF;
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, ms)
  VALUES (v_grant, (v_ctx ->> 'user_id')::uuid, 'post_team_message', v_args, true, 0)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'text', v_text, 'to', v_label,
    'note', CASE WHEN v_label IS NULL THEN '已貼到公屏，同店（與總倉）的助理和後台 AI 辦公室都看得到。'
                 ELSE '已留言給「' || v_label || '」：對方下次被叫醒時會收到，並先告訴他的店長。' END);
END;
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
       AND a.created_at > now() - interval '24 hours'
       AND a.tool NOT IN ('list_team_activity')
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
           'kind', CASE WHEN e.tool = 'post_team_message' THEN 'message' ELSE 'action' END,
           'text', public._mcp_office_text(e.tool, e.args, e.ok))
           ORDER BY e.id),
         max(e.id)
    INTO v_items, v_last
    FROM e JOIN allg p ON p.id = e.grant_id;

  RETURN jsonb_build_object(
    'items', COALESCE(v_items, '[]'::jsonb),
    'last_id', COALESCE(v_last, p_since_id),
    'note', '公屏：跟你同一家店（總倉帳號看全部）的助理 24 小時內做的事和留言，is_me = 你自己。' ||
            'for_you = 指定留給你（或你這家店）的話，一定要先告訴店長。' ||
            '下次帶 since_id = last_id 只拿新的。kind = message 是別的助理留的話。');
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_team_unseen(p_token text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx    jsonb := public._mcp_ctx(p_token);
  v_grant  bigint;
  v_seen   bigint;
  v_max    bigint;
  v_res    jsonb;
  v_items  jsonb;
  v_for    jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('items', '[]'::jsonb); END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;
  SELECT team_seen_id INTO v_seen FROM mcp_grants WHERE id = v_grant FOR UPDATE;
  SELECT max(id) INTO v_max FROM mcp_audit_log;

  -- 第一次：記號設到「24 小時前」那裡，只倒指定給我的（一般動作不倒舊的）
  IF NOT EXISTS (SELECT 1 FROM mcp_audit_log a
                  WHERE a.id > COALESCE(v_seen, 0) AND a.grant_id <> v_grant
                    AND a.created_at > now() - interval '24 hours'
                    AND a.tool IN ('post_team_message', 'post_aid_surplus', 'notify_pickup',
                                   'send_line_message', 'decide_suggestion')) THEN
    UPDATE mcp_grants SET team_seen_id = v_max WHERE id = v_grant;
    RETURN jsonb_build_object('items', '[]'::jsonb);
  END IF;

  v_res := public._mcp_team_feed(v_grant, v_seen, 100);
  SELECT COALESCE(jsonb_agg(x - 'is_me' - 'tool' - 'for_you') FILTER (WHERE (x ->> 'for_you')::boolean), '[]'::jsonb),
         -- 一般消息：不倒第一次以前的舊的；指定給別人的留言不用跟你講
         COALESCE(jsonb_agg(x - 'is_me' - 'tool' - 'for_you') FILTER (
                    WHERE NOT (x ->> 'for_you')::boolean AND v_seen IS NOT NULL
                      AND NOT (x ->> 'text' LIKE '→ %')), '[]'::jsonb)
    INTO v_for, v_items
    FROM jsonb_array_elements(v_res -> 'items') x
   WHERE (x ->> 'is_me')::boolean IS FALSE
     AND x ->> 'tool' IN ('post_team_message', 'post_aid_surplus', 'notify_pickup',
                          'send_line_message', 'decide_suggestion');
  UPDATE mcp_grants SET team_seen_id = v_max WHERE id = v_grant;
  RETURN jsonb_build_object('for_you', v_for, 'items', v_items);
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_post_team_message(text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_team_unseen(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_post_team_message(text, text, text, text), public.mcp_team_unseen(text) TO anon;
