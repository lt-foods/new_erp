-- MCP 辦公室：把連上 ERP 的 AI 助理畫成 3D 小辦公室（後台 /ai-office）
--
-- 2026-12-12 Alex：做一個 AI 辦公室的畫面，左邊商店、右邊倉庫，每個連上 MCP 的人依身分在不同區域工作，
-- 做過的事從頭上冒對話框；從 Muse 連上來的要用 Muse 設定的名字與人物外型。
--
-- 1. mcp_grants 加 agent_name / agent_look / client_name / agent_updated_at
--    * agent_name / agent_look：助理自己呼叫 set_agent_profile 帶上來（Muse 的角色名與外型）。
--    * client_name：MCP initialize 的 clientInfo.name（客戶端程式名稱，例如 Claude / Muse）。
-- 2. mcp_set_agent_profile(token, name, look)：給 Edge Function 的 set_agent_profile 工具用，寫稽核。
-- 3. mcp_note_client(token, client)：initialize 時記客戶端名稱（不寫稽核）。
-- 4. rpc_mcp_office(p_since_id)：後台畫面讀角色與最近動作。
--    看得到的範圍：跟自己有交集門市的連線（總部帳號看全部）。動作只給「做了什麼」的白話句子，
--    數字一律遮掉（關鍵字可能是手機末碼），不回 args 原文。
--
-- rollback：
--   DROP FUNCTION public.rpc_mcp_office(bigint), public.mcp_set_agent_profile(text, text, jsonb),
--     public.mcp_note_client(text, jsonb), public._mcp_office_text(text, jsonb, boolean);
--   ALTER TABLE mcp_grants DROP COLUMN agent_name, DROP COLUMN agent_look, DROP COLUMN client_name,
--     DROP COLUMN agent_updated_at;

ALTER TABLE public.mcp_grants
  ADD COLUMN IF NOT EXISTS agent_name       text,
  ADD COLUMN IF NOT EXISTS agent_look       jsonb,
  ADD COLUMN IF NOT EXISTS client_name      text,
  ADD COLUMN IF NOT EXISTS agent_updated_at timestamptz;

-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mcp_set_agent_profile(p_token text, p_name text, p_look jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx  jsonb := public._mcp_ctx(p_token);
  v_name text  := NULLIF(left(btrim(COALESCE(p_name, '')), 20), '');
  v_look jsonb := '{}'::jsonb;
  k      text;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  IF v_name IS NULL THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '需要 name（你的角色名稱）。');
  END IF;

  -- 只收認得的欄位、每個值截短，避免有人塞一大包進來
  IF jsonb_typeof(p_look) = 'object' THEN
    FOREACH k IN ARRAY ARRAY['shape','body_color','outfit_color','hat','hat_color','accessory',
                             'accessory_color','emoji','description'] LOOP
      IF jsonb_typeof(p_look -> k) = 'string' THEN
        v_look := v_look || jsonb_build_object(k, left(p_look ->> k, CASE WHEN k = 'description' THEN 120 ELSE 24 END));
      END IF;
    END LOOP;
  END IF;

  UPDATE mcp_grants
     SET agent_name = v_name, agent_look = v_look, agent_updated_at = now()
   WHERE id = (v_ctx ->> 'grant_id')::bigint;

  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok)
  VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, 'set_agent_profile',
          jsonb_build_object('name', v_name) || v_look, true);

  RETURN jsonb_build_object('ok', true, 'name', v_name, 'look', v_look,
                            'note', '已更新，後台「AI 辦公室」會用這個名字和外型畫你。');
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_note_client(p_token text, p_client jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx  jsonb := public._mcp_ctx(p_token);
  v_name text  := NULLIF(left(btrim(COALESCE(p_client ->> 'name', '')), 40), '');
BEGIN
  IF v_ctx IS NULL OR v_name IS NULL THEN RETURN; END IF;
  UPDATE mcp_grants SET client_name = v_name
   WHERE id = (v_ctx ->> 'grant_id')::bigint AND client_name IS DISTINCT FROM v_name;
END;
$$;

-- ---------------------------------------------------------------------------
-- 稽核紀錄 → 頭上對話框的一句話。數字遮掉（關鍵字可能是手機末碼）。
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
      ELSE p_tool
    END)
$$;

-- ---------------------------------------------------------------------------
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
           'at', e.created_at, 'text', public._mcp_office_text(e.tool, e.args, e.ok))
           ORDER BY e.id), '[]')
    INTO v_events
    FROM (SELECT a.* FROM mcp_audit_log a
           WHERE a.grant_id = ANY (COALESCE(v_ids, '{}'))
             AND a.created_at > now() - interval '24 hours'
             AND (p_since_id IS NULL OR a.id > p_since_id)
           ORDER BY a.id DESC LIMIT 60) e;

  RETURN jsonb_build_object('allowed', true, 'agents', COALESCE(v_agents, '[]'::jsonb), 'events', v_events);
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_set_agent_profile(text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_note_client(text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.rpc_mcp_office(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_set_agent_profile(text, text, jsonb) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_note_client(text, jsonb) TO anon;
GRANT EXECUTE ON FUNCTION public.rpc_mcp_office(bigint) TO authenticated;
