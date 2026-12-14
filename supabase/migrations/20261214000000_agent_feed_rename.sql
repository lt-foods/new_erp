-- 「公屏」改名「助理動態」（對齊業界的 Activity Feed 說法）：只改助理讀得到的文字，邏輯與權限不動。
-- 三支函式以「線上 pg_get_functiondef 2026-12-14」為基底（＝ repo 最新版）：
--   _mcp_office_text       基底 20261213000500，rollback 指回該檔
--   mcp_post_team_message  基底 20261213000500，rollback 指回該檔
--   _mcp_team_feed         基底 20261213000700，rollback 指回該檔
-- CREATE OR REPLACE 保留既有 GRANT / REVOKE。

CREATE OR REPLACE FUNCTION public._mcp_office_text(p_tool text, p_args jsonb, p_ok boolean)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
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
      WHEN 'list_team_activity'       THEN '看一下助理動態 📢'
      WHEN 'post_team_message'        THEN CASE WHEN COALESCE(p_args ->> 'to_label', '') <> ''
                                                THEN '→ ' || (p_args ->> 'to_label') || '：' ELSE '' END
                                           || COALESCE(p_args ->> 'text', '')
      ELSE p_tool
    END)
$function$
;

CREATE OR REPLACE FUNCTION public._mcp_team_feed(p_grant_id bigint, p_since_id bigint, p_limit integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    'note', '助理動態：跟你同一家店（總倉帳號看全部）的助理 7 天內的留言（tag：公告 = 給大家、留言 = 指定給某人），is_me = 你自己。' ||
            'for_you = 指定留給你（或你這家店）的話，一定要先告訴店長。' ||
            '別的助理的系統操作不會出現在這裡；做完重要的事要自己用 post_team_message 說一聲。下次帶 since_id = last_id 只拿新的。');
END;
$function$
;

CREATE OR REPLACE FUNCTION public.mcp_post_team_message(p_token text, p_text text, p_to_store text DEFAULT NULL::text, p_to_agent text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    'note', CASE WHEN v_label IS NULL THEN '已貼到助理動態，同店（與總倉）的助理和後台 AI 辦公室都看得到。'
                 ELSE '已留言給「' || v_label || '」：對方下次被叫醒時會收到，並先告訴他的店長。' END);
END;
$function$

;
