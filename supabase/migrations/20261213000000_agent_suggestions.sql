-- 系統主動找事、推給店長確認（Alex 2026-12-13：agent native 的第 3 步「讓系統主動找事情、推給店長確認」）
--
-- 以前：店長開口問，AI 才去查、去做。現在：系統每 30 分鐘自己掃一次，把「該做的事」做成一張張建議，
-- 店長在後台首頁或 AI 助理裡按「好」才執行，按「略過」就收掉。系統不會自己動手。
--
-- 兩種建議（之後要加新種類：_gen_agent_suggestions 加一段偵測 + _agent_suggestion_decide 加一段執行）：
--   aid_surplus     今天總倉多派、可以發到互助板的貨（_aid_surplus_candidates）。
--                   按「好」= 呼叫 _aid_post_surplus，跟後台「發到互助」、AI 的 post_aid_surplus 是同一支。
--   pickup_reminder 貨到超過 3 天還沒取、3 天內沒提醒過、客人有加這家店官方帳號好友的單（最多列 30 張）。
--                   LINE 發送在 Edge Function（DB 發不了），所以「好」= 交給 AI 用 notify_pickup 發
--                   （預覽 → 店長同意 → 發）；後台按「去通知」到取貨頁。
--
-- 一店一天一種一張（dedupe_key = 種類:日期）；每次重掃會更新還沒處理的那張，偵測不到了就標 expired。
-- 決定一律走 _agent_suggestion_decide（後台 rpc_decide_agent_suggestion、AI 的 decide_suggestion 共用），
-- 鎖列 + 只處理 pending → 重按、兩邊同時按都只會做一次。
-- 看得到 / 能決定的範圍：_mcp_user_scope（跟 AI 助理、發互助同一套：店長以上、自己的店）。
--
-- 排程：pg_cron 'agent-suggestions'，台北 08:00–21:30 每 30 分鐘。
-- 基底：_mcp_office_text 20261212000090（加 3 支新工具的白話句）。
-- rollback：SELECT cron.unschedule('agent-suggestions');
--   DROP FUNCTION public.mcp_decide_suggestion(text, bigint, boolean, boolean),
--     public.mcp_list_suggestions(text, bigint), public.rpc_decide_agent_suggestion(bigint, boolean, boolean),
--     public.rpc_list_agent_suggestions(bigint), public._agent_suggestion_decide(uuid, bigint, boolean, boolean, text),
--     public._agent_suggestions_for(uuid, bigint), public._gen_agent_suggestions();
--   DROP TABLE public.agent_suggestions; 重跑 20261212000090 的 _mcp_office_text。

CREATE TABLE IF NOT EXISTS public.agent_suggestions (
  id          bigserial PRIMARY KEY,
  tenant_id   uuid   NOT NULL,
  store_id    bigint NOT NULL,
  kind        text   NOT NULL CHECK (kind IN ('aid_surplus', 'pickup_reminder')),
  dedupe_key  text   NOT NULL,
  title       text   NOT NULL,
  detail      jsonb  NOT NULL DEFAULT '{}'::jsonb,
  status      text   NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'dismissed', 'expired')),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  decided_at  timestamptz,
  decided_by  uuid,
  decided_via text CHECK (decided_via IN ('admin', 'ai')),
  result      jsonb,
  UNIQUE (tenant_id, store_id, kind, dedupe_key)
);
CREATE INDEX IF NOT EXISTS idx_agent_suggestions_pending ON public.agent_suggestions (store_id) WHERE status = 'pending';
ALTER TABLE public.agent_suggestions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.agent_suggestions FROM anon, authenticated;

-- ------------------------------------------------------------------ 偵測 --
CREATE OR REPLACE FUNCTION public._gen_agent_suggestions()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_s     record;
  v_items jsonb;
  v_n     int;
  v_orders jsonb;
  v_new   int := 0;
  v_upd   int := 0;
  v_exp   int := 0;
BEGIN
  -- 過了當天還沒處理的一律收掉（建議只對「今天」有意義）
  UPDATE agent_suggestions SET status = 'expired', updated_at = now()
   WHERE status = 'pending' AND split_part(dedupe_key, ':', 2)::date < v_today;
  GET DIAGNOSTICS v_exp = ROW_COUNT;

  FOR v_s IN SELECT s.id, s.tenant_id, s.name FROM stores s WHERE s.is_active AND s.deleted_at IS NULL LOOP
    -- 1. 今天總倉多派、可以發互助的貨
    SELECT jsonb_agg(jsonb_build_object('sku_id', k.sku_id, 'item', k.label, 'qty', k.suggested_qty)
                     ORDER BY k.suggested_qty DESC, k.label), count(*)
      INTO v_items, v_n
      FROM public._aid_surplus_candidates(v_s.id, v_today) k WHERE k.suggested_qty > 0;
    IF v_n > 0 THEN
      INSERT INTO agent_suggestions (tenant_id, store_id, kind, dedupe_key, title, detail)
      VALUES (v_s.tenant_id, v_s.id, 'aid_surplus', 'aid_surplus:' || v_today,
              '今天總倉多派了 ' || v_n || ' 項，可以發到互助板讓別家店認領',
              jsonb_build_object('date', v_today, 'items', v_items))
      ON CONFLICT (tenant_id, store_id, kind, dedupe_key) DO UPDATE
        SET title = EXCLUDED.title, detail = EXCLUDED.detail, updated_at = now()
        WHERE agent_suggestions.status = 'pending' AND agent_suggestions.detail IS DISTINCT FROM EXCLUDED.detail;
      IF FOUND THEN v_new := v_new + 1; END IF;
    ELSE
      UPDATE agent_suggestions SET status = 'expired', updated_at = now()
       WHERE store_id = v_s.id AND kind = 'aid_surplus' AND dedupe_key = 'aid_surplus:' || v_today AND status = 'pending';
      GET DIAGNOSTICS v_n = ROW_COUNT; v_exp := v_exp + v_n;
    END IF;

    -- 2. 貨到超過 3 天還沒取、3 天內沒提醒過、發得到 LINE 的單（30 天內到的，太舊的另外處理）
    WITH o AS (
      SELECT co.order_no, COALESCE(co.ready_at, co.shipping_at, co.created_at) AS since
        FROM customer_orders co
       WHERE co.pickup_store_id = v_s.id AND co.tenant_id = v_s.tenant_id
         AND co.status IN ('ready', 'partially_completed')
         AND COALESCE(co.order_kind, '') NOT IN ('restock', 'offset')
         AND COALESCE(co.ready_at, co.shipping_at, co.created_at) < now() - interval '3 days'
         AND COALESCE(co.ready_at, co.shipping_at, co.created_at) > now() - interval '30 days'
         AND (co.last_notify_pickup_at IS NULL OR co.last_notify_pickup_at < now() - interval '3 days')
         AND NOT EXISTS (SELECT 1 FROM members m WHERE m.id = co.member_id
                            AND (m.member_type = 'store_internal' OR COALESCE(m.no_notify_pickup, false)))
         AND EXISTS (SELECT 1 FROM store_line_followers f
                      WHERE f.store_id = v_s.id AND f.member_id = co.member_id AND f.followed)
    )
    SELECT count(*), (SELECT jsonb_agg(order_no ORDER BY since, order_no)
                        FROM (SELECT order_no, since FROM o ORDER BY since, order_no LIMIT 30) x)
      INTO v_n, v_orders FROM o;
    IF v_n > 0 THEN
      INSERT INTO agent_suggestions (tenant_id, store_id, kind, dedupe_key, title, detail)
      VALUES (v_s.tenant_id, v_s.id, 'pickup_reminder', 'pickup_reminder:' || v_today,
              v_n || ' 張單貨到超過 3 天還沒取，要不要用 LINE 提醒客人',
              jsonb_build_object('date', v_today, 'total', v_n, 'order_nos', v_orders))
      ON CONFLICT (tenant_id, store_id, kind, dedupe_key) DO UPDATE
        SET title = EXCLUDED.title, detail = EXCLUDED.detail, updated_at = now()
        WHERE agent_suggestions.status = 'pending' AND agent_suggestions.detail IS DISTINCT FROM EXCLUDED.detail;
      IF FOUND THEN v_upd := v_upd + 1; END IF;
    ELSE
      UPDATE agent_suggestions SET status = 'expired', updated_at = now()
       WHERE store_id = v_s.id AND kind = 'pickup_reminder' AND dedupe_key = 'pickup_reminder:' || v_today
         AND status = 'pending';
      GET DIAGNOSTICS v_n = ROW_COUNT; v_exp := v_exp + v_n;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('aid_upserted', v_new, 'pickup_upserted', v_upd, 'expired', v_exp);
END;
$$;

-- ---------------------------------------------------------------- 列出 --
CREATE OR REPLACE FUNCTION public._agent_suggestions_for(p_user uuid, p_store_id bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope  jsonb := public._mcp_user_scope(p_user);
  v_stores bigint[];
BEGIN
  IF v_scope IS NULL THEN RETURN jsonb_build_object('error', 'role_not_allowed'); END IF;
  v_stores := ARRAY(SELECT jsonb_array_elements_text(v_scope -> 'store_ids')::bigint);
  IF p_store_id IS NOT NULL THEN
    IF NOT (p_store_id = ANY (v_stores)) THEN RETURN jsonb_build_object('error', 'store_not_allowed'); END IF;
    v_stores := ARRAY[p_store_id];
  END IF;
  RETURN jsonb_build_object('suggestions', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
             'id', a.id, 'kind', a.kind, 'store_id', a.store_id, 'store', s.name, 'title', a.title,
             'detail', a.detail, 'created_at', a.created_at AT TIME ZONE 'Asia/Taipei',
             'updated_at', a.updated_at AT TIME ZONE 'Asia/Taipei')
           ORDER BY a.kind, s.name)
      FROM agent_suggestions a JOIN stores s ON s.id = a.store_id
     WHERE a.status = 'pending' AND a.store_id = ANY (v_stores)
       AND a.tenant_id = (v_scope ->> 'tenant_id')::uuid), '[]'::jsonb));
END;
$$;

-- ---------------------------------------------------------------- 決定 --
-- p_accept=false：略過。p_accept=true：
--   aid_surplus：p_confirm=false 預覽（真的跑一次再回滾，結果跟真的發一樣）；true 真的發。
--   pickup_reminder：回 handoff（交給 notify_pickup），標成已接受。
CREATE OR REPLACE FUNCTION public._agent_suggestion_decide(p_user uuid, p_id bigint, p_accept boolean,
                                                           p_confirm boolean, p_via text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope jsonb := public._mcp_user_scope(p_user);
  v_row   agent_suggestions%ROWTYPE;
  v_res   jsonb;
BEGIN
  IF v_scope IS NULL THEN RETURN jsonb_build_object('error', 'role_not_allowed'); END IF;
  SELECT * INTO v_row FROM agent_suggestions WHERE id = p_id FOR UPDATE;
  IF NOT FOUND OR v_row.tenant_id <> (v_scope ->> 'tenant_id')::uuid
     OR NOT (v_row.store_id IN (SELECT jsonb_array_elements_text(v_scope -> 'store_ids')::bigint)) THEN
    RETURN jsonb_build_object('error', 'not_found', 'message', '找不到這則建議（或不是你的店）。');
  END IF;
  -- 已經處理過：回當時的結果，不重做（重按、後台與 AI 同時按都安全）
  IF v_row.status <> 'pending' THEN
    RETURN jsonb_build_object('already', v_row.status, 'result', v_row.result,
                              'message', CASE v_row.status
                                           WHEN 'accepted' THEN '這則已經處理過了，沒有重做。'
                                           WHEN 'dismissed' THEN '這則已經略過了。'
                                           ELSE '這則建議已經過期（今天的狀況變了），請重新查。' END);
  END IF;

  IF NOT p_accept THEN
    UPDATE agent_suggestions SET status = 'dismissed', decided_at = now(), decided_by = p_user,
                                 decided_via = p_via, updated_at = now()
     WHERE id = p_id;
    RETURN jsonb_build_object('dismissed', true);
  END IF;

  IF v_row.kind = 'aid_surplus' THEN
    IF NOT p_confirm THEN
      BEGIN
        v_res := public._aid_post_surplus(p_user, v_row.store_id, v_row.detail -> 'items', 3, p_via,
                                          (v_row.detail ->> 'date')::date);
        RAISE EXCEPTION USING ERRCODE = 'MCPPV';
      EXCEPTION WHEN SQLSTATE 'MCPPV' THEN NULL;
      END;
      IF v_res ? 'error' THEN RETURN v_res; END IF;
      RETURN jsonb_build_object('preview', true,
        'will_post', COALESCE((SELECT jsonb_agg(x - 'board_id') FROM jsonb_array_elements(v_res -> 'posted') x), '[]'),
        'skipped', v_res -> 'skipped',
        'note', '還沒發。給店長看 will_post，店長同意後同一個 id 加 confirm: true。');
    END IF;
    v_res := public._aid_post_surplus(p_user, v_row.store_id, v_row.detail -> 'items', 3, p_via,
                                      (v_row.detail ->> 'date')::date);
    IF v_res ? 'error' THEN RETURN v_res; END IF; -- 沒發成：建議留著
  ELSE
    v_res := jsonb_build_object('handoff', 'notify_pickup', 'store_id', v_row.store_id,
                                'order_nos', v_row.detail -> 'order_nos',
                                'message', '用 notify_pickup 帶這些訂單號發（先預覽給店長看 LINE 名字，店長同意再 confirm）。');
  END IF;

  UPDATE agent_suggestions SET status = 'accepted', decided_at = now(), decided_by = p_user,
                               decided_via = p_via, result = v_res, updated_at = now()
   WHERE id = p_id;
  RETURN v_res;
END;
$$;

-- --------------------------------------------------------- 後台入口 --
CREATE OR REPLACE FUNCTION public.rpc_list_agent_suggestions(p_store_id bigint DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$ SELECT public._agent_suggestions_for(auth.uid(), p_store_id) $$;

CREATE OR REPLACE FUNCTION public.rpc_decide_agent_suggestion(p_id bigint, p_accept boolean, p_confirm boolean DEFAULT true)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$ SELECT public._agent_suggestion_decide(auth.uid(), p_id, p_accept, p_confirm, 'admin') $$;

-- ------------------------------------------------------------ AI 入口 --
CREATE OR REPLACE FUNCTION public.mcp_list_suggestions(p_token text, p_store_id bigint DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx jsonb := public._mcp_ctx(p_token);
  v_res jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_res := public._agent_suggestions_for((v_ctx ->> 'user_id')::uuid, p_store_id);
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms)
  VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, 'list_suggestions',
          jsonb_build_object('store_id', p_store_id), NOT (v_res ? 'error'), v_res ->> 'error', 0);
  RETURN v_res;
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_decide_suggestion(p_token text, p_id bigint, p_accept boolean, p_confirm boolean)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx jsonb := public._mcp_ctx(p_token);
  v_res jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_res := public._agent_suggestion_decide((v_ctx ->> 'user_id')::uuid, p_id, p_accept, p_confirm, 'ai');
  IF NOT (v_res ? 'preview') THEN -- 預覽不記（跟其他寫入工具一致）
    INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms)
    VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, 'decide_suggestion',
            jsonb_build_object('id', p_id, 'accept', p_accept), NOT (v_res ? 'error'), v_res ->> 'error', 0);
  END IF;
  RETURN v_res;
END;
$$;

REVOKE ALL ON FUNCTION public._gen_agent_suggestions(), public._agent_suggestions_for(uuid, bigint),
  public._agent_suggestion_decide(uuid, bigint, boolean, boolean, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.rpc_list_agent_suggestions(bigint), public.rpc_decide_agent_suggestion(bigint, boolean, boolean),
  public.mcp_list_suggestions(text, bigint), public.mcp_decide_suggestion(text, bigint, boolean, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_list_agent_suggestions(bigint), public.rpc_decide_agent_suggestion(bigint, boolean, boolean)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_list_suggestions(text, bigint), public.mcp_decide_suggestion(text, bigint, boolean, boolean)
  TO anon;

-- ---------------------------------------------------- AI 辦公室的白話句 --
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
      ELSE p_tool
    END)
$$;

-- ------------------------------------------------------------------ 排程 --
DO $$
BEGIN
  PERFORM cron.unschedule('agent-suggestions') WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'agent-suggestions');
END $$;
-- UTC 0–13 點 = 台北 08:00–21:30
SELECT cron.schedule('agent-suggestions', '*/30 0-13 * * *', $cron$ SELECT public._gen_agent_suggestions(); $cron$);
