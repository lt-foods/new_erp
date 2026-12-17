-- MCP「團購 ERP 助理」：店長的助理多給客人手機後 6 碼（Alex 2026-12-17 決定）
--
-- 三峽店反映助理找人只有遮過的名字（例：湘娥***-三峽）認不出是誰。Alex 選「只有店長才給後 6 碼」：
--   - 憑證主人 app_metadata.role = 'store_manager' 時，find_members 每位會員、
--     find_customer_orders 的 members 多一欄 phone_last6（手機去掉非數字後的末 6 碼，沒手機 / 不足 6 碼 = NULL）。
--   - 其他角色（含總倉 / owner / admin）維持原樣：不給任何電話數字。
--   - 範圍不變：店長的 p_stores 本來就只有自己的店，find_members 只回跟本店有關的會員。
--   - 訂單暱稱（nickname_snapshot）、LINE 名稱的遮罩不動。
-- 傳法：mcp_call 依 _mcp_ctx 的 role 在 args 補 _phone6（放 || 右邊，呼叫端自己帶的同名參數會被蓋掉）；
--   _mcp_call_ext 對 anon / authenticated 沒有 EXECUTE（20261212000030），外部無法直接帶旗標呼叫。
--   mcp_audit_log 記的是原始 v_args，不含這個旗標。
--
-- 基底：mcp_call = 20261212000060_mcp_mask_customer.sql（之後沒有 migration 再改過）；
--       _mcp_call_ext = 20261216000200_mcp_arrival_margin_future.sql。兩支都只加上述幾行，其餘逐字照抄。
-- ⚠ 套用前先比對線上 pg_get_functiondef 與上面兩個基底一致（20261216000200 是以線上版為基底寫的）。
-- rollback：重跑 20261212000060 的 mcp_call、20261216000200 的 _mcp_call_ext，再 DROP FUNCTION public._mcp_phone6(text)。

CREATE OR REPLACE FUNCTION public._mcp_phone6(p text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
  SELECT CASE WHEN length(d) >= 6 THEN right(d, 6) END
    FROM (SELECT regexp_replace(COALESCE(p, ''), '[^0-9]', '', 'g') AS d) z
$$;
REVOKE ALL ON FUNCTION public._mcp_phone6(text) FROM PUBLIC, anon, authenticated;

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
              'aid_surplus_items', (SELECT count(*) FROM public._aid_surplus_candidates(s.id, v_today) k
                                     WHERE k.suggested_qty > 0),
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
        'note', '金額為商品金額（已扣品項折扣、未扣整單折扣與運費）。aid_surplus_items > 0 = 今天總倉多派、可以發到互助的品項數，用 list_aid_surplus 看明細。');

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
                     'order_no', o.order_no, 'customer', public._mcp_mask_name(o.nickname_snapshot),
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
          'order_no', v_order.order_no, 'customer', public._mcp_mask_name(v_order.nickname_snapshot),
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

    -- ------------------------------------------------------------------
    WHEN 'list_aid_surplus' THEN
      IF COALESCE(array_length(v_stores, 1), 0) > 3 THEN
        v_result := jsonb_build_object('error', 'too_many_stores', 'message', '這個帳號可看的店很多，一次全查會逾時。請帶 store_id 指定一家店（用 list_my_stores 查）。');
      ELSE
      v_from := COALESCE(NULLIF(v_args ->> 'date', '')::date, v_today);
      v_result := jsonb_build_object('date', v_from, 'stores', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                 'store_id', s.id, 'name', s.name,
                 'items', COALESCE((
                   SELECT jsonb_agg(jsonb_build_object(
                            'sku_id', k.sku_id, 'item', k.label, 'received_today', k.received_qty,
                            'on_hand', k.on_hand, 'committed', k.committed_qty,
                            'already_on_aid_board', k.listed_qty, 'can_post', k.suggested_qty)
                          ORDER BY k.suggested_qty DESC)
                     FROM public._aid_surplus_candidates(s.id, v_from) k WHERE k.suggested_qty > 0), '[]'))
               ORDER BY s.name)
          FROM stores s WHERE s.id = ANY (v_stores)), '[]'),
        'note', 'can_post = 今天從總倉收進來、扣掉已承諾給客人與已經掛在互助板上的量之後多出來的件數。要發到互助板，先把清單給店長看，店長同意後再呼叫 post_aid_surplus。');

      END IF;

    -- ------------------------------------------------------------------
    WHEN 'post_aid_surplus' THEN
      IF NOT (v_args ? 'store_id') OR jsonb_typeof(v_args -> 'items') IS DISTINCT FROM 'array' THEN
        v_result := jsonb_build_object('error', 'bad_arguments', 'message', '需要 store_id 與 items（[{sku_id, qty}]）。');
      ELSE
        v_result := public._aid_post_surplus((v_ctx ->> 'user_id')::uuid, v_stores[1], v_args -> 'items',
                                             COALESCE(NULLIF(v_args ->> 'expires_days', '')::int, 3), 'ai',
                                             NULLIF(v_args ->> 'date', '')::date);
      END IF;

    -- ------------------------------------------------------------------
    WHEN 'list_scheduled_campaigns' THEN
      v_from := NULLIF(v_args ->> 'date', '')::date;
      v_days := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'lookback_days', '')::int, 180), 7), 365);
      v_result := jsonb_build_object('campaigns', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                 'campaign_no', c.campaign_no, 'name', c.name,
                 'open_at', c.start_at AT TIME ZONE 'Asia/Taipei',
                 'close_at', c.end_at AT TIME ZONE 'Asia/Taipei',
                 'expected_arrival_date', c.expected_arrival_date,
                 'auto_open', COALESCE(c.auto_open, false),
                 'previous_runs', public._mcp_prev_runs(v_tenant, v_stores, c.id, c.start_at, v_days, 5))
               ORDER BY c.start_at, c.campaign_no)
          FROM group_buy_campaigns c
         WHERE c.tenant_id = v_tenant AND c.status = 'draft'
           AND (c.owner_store_id IS NULL OR c.owner_store_id = ANY (v_all))
           AND CASE WHEN v_from IS NOT NULL
                    THEN (c.start_at AT TIME ZONE 'Asia/Taipei')::date = v_from
                    ELSE c.start_at >= now() - interval '1 day' AND c.start_at < now() + interval '21 days' END
      ), '[]'),
      'note', '排定要開、還沒開的團（草稿）。previous_runs = 同一個商品在開團日前 lookback_days 天內開過的團，my_qty / my_orders 只算你可看的門市。');

    -- ------------------------------------------------------------------
    WHEN 'campaign_history' THEN
      v_days  := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'days', '')::int, 180), 7), 730);
      v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 20), 1), 50);
      IF length(trim(COALESCE(v_args ->> 'keyword', ''))) < 2 THEN
        v_result := jsonb_build_object('error', 'bad_arguments', 'message', '需要 keyword（商品或團名的關鍵字，至少 2 個字）。');
      ELSE
        v_result := jsonb_build_object('campaigns', COALESCE((
          SELECT jsonb_agg(z.r ORDER BY z.s DESC) FROM (
            SELECT c.start_at AS s, jsonb_build_object(
                     'campaign_no', c.campaign_no, 'name', c.name, 'status', c.status,
                     'open_at', c.start_at AT TIME ZONE 'Asia/Taipei',
                     'close_at', c.end_at AT TIME ZONE 'Asia/Taipei') || public._mcp_campaign_sales(v_tenant, v_stores, c.id) AS r
              FROM group_buy_campaigns c
             WHERE c.tenant_id = v_tenant AND c.status <> 'cancelled'
               AND (c.owner_store_id IS NULL OR c.owner_store_id = ANY (v_all))
               AND c.start_at >= now() - make_interval(days => v_days)
               AND c.name ILIKE '%' || replace(replace(trim(v_args ->> 'keyword'), '%', ''), '_', '\_') || '%'
             ORDER BY c.start_at DESC
             LIMIT v_limit) z), '[]'),
          'note', '依團名關鍵字找開團紀錄（含排定未開的草稿），my_qty / my_orders 只算你可看的門市。');
      END IF;

    ELSE
      -- 其他工具在 _mcp_call_ext（20261212000030）
      -- 店長（role = store_manager）才帶 _phone6；放在 || 右邊，呼叫端自己塞的同名參數會被蓋掉
      v_result := public._mcp_call_ext(v_tenant, v_all, v_stores, p_tool,
                    v_args || jsonb_build_object('_phone6', COALESCE(v_ctx ->> 'role', '') = 'store_manager'));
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

CREATE OR REPLACE FUNCTION public._mcp_call_ext(p_tenant uuid, p_all bigint[], p_stores bigint[], p_tool text, p_args jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_args   jsonb := COALESCE(p_args, '{}'::jsonb);
  v_today  date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_kw     text := NULLIF(btrim(COALESCE(p_args ->> 'keyword', '')), '');
  v_like   text;
  v_limit  int;
  v_days   int;
  v_from   date;
  v_to     date;
  v_camp   group_buy_campaigns%ROWTYPE;
  v_result jsonb;
  -- 只有 mcp_call 會帶（店長 = true），外面呼叫不到這支
  v_phone6 boolean := COALESCE((p_args ->> '_phone6')::boolean, false);
BEGIN
  IF v_kw IS NOT NULL THEN
    v_like := '%' || replace(replace(replace(v_kw, '\', ''), '%', ''), '_', '\_') || '%';
  END IF;

  CASE p_tool

  -- --------------------------------------------------------------------
  WHEN 'get_campaign' THEN
    SELECT * INTO v_camp FROM group_buy_campaigns
     WHERE tenant_id = p_tenant AND campaign_no = btrim(COALESCE(v_args ->> 'campaign_no', ''))
       AND (owner_store_id IS NULL OR owner_store_id = ANY (p_all));
    IF NOT FOUND THEN
      RETURN jsonb_build_object('error', 'campaign_not_found', 'message', '找不到這個團號（GRP-…）。');
    END IF;
    v_result := jsonb_build_object(
      'campaign_no', v_camp.campaign_no, 'name', v_camp.name, 'status', v_camp.status,
      'open_at', v_camp.start_at AT TIME ZONE 'Asia/Taipei',
      'close_at', v_camp.end_at AT TIME ZONE 'Asia/Taipei',
      'expected_arrival_date', v_camp.expected_arrival_date,
      'pickup_deadline', v_camp.pickup_deadline,
      'promo_label', v_camp.promo_label,
      'description', left(v_camp.description, 1500),
      'items', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                 'sku_id', ci.sku_id, 'item', _mcp_item_label(ci.sku_id),
                 'unit_price', ci.unit_price, 'original_price', k.original_price,
                 'cap_qty', ci.cap_qty, 'stockout', ci.stockout_at IS NOT NULL,
                 'is_gift', COALESCE(ci.is_gift, false),
                 'my_orders', s.n, 'my_qty', s.qty, 'my_picked_up', s.picked)
               ORDER BY ci.sort_order, ci.id)
          FROM campaign_items ci
          JOIN skus k ON k.id = ci.sku_id
          CROSS JOIN LATERAL (
            SELECT count(DISTINCT co.id) AS n, COALESCE(sum(i.qty), 0) AS qty,
                   COALESCE(sum(i.qty) FILTER (WHERE i.status = 'picked_up'), 0) AS picked
              FROM customer_order_items i
              JOIN customer_orders co ON co.id = i.order_id
             WHERE i.campaign_item_id = ci.id
               AND i.status NOT IN ('cancelled','expired')
               AND co.pickup_store_id = ANY (p_stores)
               AND co.status NOT IN ('cancelled','expired','transferred_out')
               AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')) s
         WHERE ci.campaign_id = v_camp.id), '[]'),
      'note', 'my_* 只算你可看的門市。');

  -- --------------------------------------------------------------------
  WHEN 'search_products' THEN
    IF v_kw IS NULL OR length(v_kw) < 2 THEN
      RETURN jsonb_build_object('error', 'bad_arguments', 'message', '需要 keyword（至少 2 個字）。');
    END IF;
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 20), 1), 50);
    v_result := jsonb_build_object('products', COALESCE((
      SELECT jsonb_agg(z.r) FROM (
        SELECT jsonb_build_object(
                 'sku_id', k.id, 'sku_code', k.sku_code, 'item', _mcp_item_label(k.id),
                 'original_price', k.original_price,
                 'retail_price', (SELECT p.price FROM prices p
                                   WHERE p.tenant_id = p_tenant AND p.sku_id = k.id AND p.scope = 'retail'
                                     AND p.scope_id IS NULL AND p.effective_from <= now()
                                     AND (p.effective_to IS NULL OR p.effective_to > now())
                                   ORDER BY p.effective_from DESC LIMIT 1),
                 'branch_price', (SELECT p.price FROM prices p
                                   WHERE p.tenant_id = p_tenant AND p.sku_id = k.id AND p.scope = 'branch'
                                     AND p.scope_id IS NULL AND p.effective_from <= now()
                                     AND (p.effective_to IS NULL OR p.effective_to > now())
                                   ORDER BY p.effective_from DESC LIMIT 1),
                 'last_campaign', (
                   SELECT jsonb_build_object('campaign_no', c.campaign_no, 'status', c.status,
                                             'open_at', c.start_at AT TIME ZONE 'Asia/Taipei',
                                             'unit_price', ci.unit_price)
                     FROM campaign_items ci JOIN group_buy_campaigns c ON c.id = ci.campaign_id
                    WHERE ci.tenant_id = p_tenant AND ci.sku_id = k.id AND c.status <> 'cancelled'
                    ORDER BY c.start_at DESC NULLS LAST LIMIT 1),
                 'my_on_hand', (SELECT COALESCE(sum(sb.on_hand), 0) FROM stock_balances sb
                                  JOIN stores s ON s.location_id = sb.location_id AND s.id = ANY (p_stores)
                                 WHERE sb.tenant_id = p_tenant AND sb.sku_id = k.id)) AS r
          FROM skus k
         WHERE k.tenant_id = p_tenant AND k.status = 'active' AND k.sku_code <> 'MISC-01'
           AND (k.product_name ILIKE v_like OR k.variant_name ILIKE v_like OR k.sku_code ILIKE v_like)
         ORDER BY k.updated_at DESC
         LIMIT v_limit) z), '[]'));

  -- --------------------------------------------------------------------
  WHEN 'get_stock' THEN
    IF COALESCE(array_length(p_stores, 1), 0) > 3 THEN
      RETURN jsonb_build_object('error', 'too_many_stores', 'message', '這個帳號可看的店很多，一次全查會逾時。請帶 store_id 指定一家店（用 list_my_stores 查）。');
    END IF;
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 50), 1), 200);
    v_result := jsonb_build_object('stores', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('store', st.name, 'items', st.items) ORDER BY st.name)
        FROM (
          SELECT s.name, (
            WITH sk AS MATERIALIZED (
              SELECT sb.sku_id, sb.on_hand
                FROM stock_balances sb JOIN skus k ON k.id = sb.sku_id
               WHERE sb.tenant_id = p_tenant AND sb.location_id = s.location_id
                 AND k.sku_code <> 'MISC-01'
                 AND (CASE WHEN v_kw IS NOT NULL
                           THEN k.product_name ILIKE v_like OR k.variant_name ILIKE v_like OR k.sku_code ILIKE v_like
                           ELSE sb.on_hand <> 0 END)
            ), c AS MATERIALIZED (
              -- 一家店只呼叫一次，傳整個 SKU 陣列
              SELECT * FROM public._sku_commitment(s.id, ARRAY(SELECT sku_id FROM sk))
            ), r AS (
              SELECT sk.sku_id, sk.on_hand,
                     COALESCE(c.promised, 0) + COALESCE(c.waiting, 0) AS committed,
                     sk.on_hand - COALESCE(c.promised, 0) - COALESCE(c.waiting, 0)
                       - GREATEST(COALESCE(c.pool_claimed, 0) - COALESCE(c.pool_arrived, 0), 0) AS free
                FROM sk LEFT JOIN c ON c.sku_id = sk.sku_id)
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'sku_id', r.sku_id, 'item', _mcp_item_label(r.sku_id),
                     'on_hand', r.on_hand, 'committed_to_customers', r.committed,
                     'free_to_allocate', r.free) ORDER BY r.free DESC), '[]')
              FROM (SELECT * FROM r
                     WHERE CASE COALESCE(v_args ->> 'only', '')
                             WHEN 'negative'  THEN r.on_hand < 0
                             WHEN 'free'      THEN r.free > 0
                             WHEN 'short'     THEN r.free < 0
                             ELSE TRUE END
                     ORDER BY r.free DESC LIMIT v_limit) r) AS items
            FROM stores s WHERE s.id = ANY (p_stores) AND s.location_id IS NOT NULL) st), '[]'),
      'note', 'committed_to_customers = 已答應客人還沒取的量；free_to_allocate = 在庫扣掉已答應與在途池子，能再配給客人或釋出到互助的量（同後台「配給客人」上限）。free 為負 = 帳上不夠給已答應的客人。');

  -- --------------------------------------------------------------------
  WHEN 'list_aid_board' THEN
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 50), 1), 200);
    v_result := jsonb_build_object('posts', COALESCE((
      SELECT jsonb_agg(z.r ORDER BY z.created_at DESC) FROM (
        SELECT b.created_at, jsonb_build_object(
                 'post_id', b.id,
                 'type', CASE b.post_type WHEN 'offer' THEN '釋出' WHEN 'request' THEN '求貨' ELSE b.post_type END,
                 'store', s.name, 'is_mine', b.offering_store_id = ANY (p_all),
                 'item', COALESCE(b.spot_title, _mcp_item_label(b.sku_id)),
                 'qty_remaining', b.qty_remaining, 'unit', b.spot_unit, 'price', b.spot_price,
                 'note', b.note, 'can_claim', b.post_type = 'offer' AND b.sku_id IS NOT NULL
                                              AND NOT (b.offering_store_id = ANY (p_all)),
                 'posted_at', b.created_at AT TIME ZONE 'Asia/Taipei',
                 'expires_at', b.expires_at AT TIME ZONE 'Asia/Taipei') AS r
          FROM mutual_aid_board b JOIN stores s ON s.id = b.offering_store_id
         WHERE b.tenant_id = p_tenant AND b.status = 'active' AND b.expires_at > now()
           AND (b.offering_store_id = ANY (p_all) OR COALESCE(b.spot_visible_to_other_stores, true))
           AND CASE COALESCE(v_args ->> 'scope', 'others')
                 WHEN 'mine' THEN b.offering_store_id = ANY (p_all)
                 WHEN 'all'  THEN TRUE
                 ELSE NOT (b.offering_store_id = ANY (p_all)) END
           AND CASE COALESCE(v_args ->> 'type', '')
                 WHEN 'offer' THEN b.post_type = 'offer' WHEN 'request' THEN b.post_type = 'request' ELSE TRUE END
           AND (v_kw IS NULL OR COALESCE(b.spot_title, '') ILIKE v_like
                OR COALESCE(_mcp_item_label(b.sku_id), '') ILIKE v_like)
         ORDER BY b.created_at DESC LIMIT v_limit) z), '[]'),
      'note', '認領要到後台「互助交流板」按認領，助理不能代認領。');

  -- --------------------------------------------------------------------
  WHEN 'list_restock_requests' THEN
    v_days  := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'days', '')::int, 30), 1), 180);
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 30), 1), 100);
    v_result := jsonb_build_object('requests', COALESCE((
      SELECT jsonb_agg(z.r ORDER BY z.at DESC) FROM (
        SELECT rr.requested_at AS at, jsonb_build_object(
                 'request_id', rr.id, 'store', s.name,
                 'status', CASE rr.status WHEN 'pending' THEN '待總倉審核' WHEN 'approved_transfer' THEN '已核准・待出貨'
                                          WHEN 'approved_pr' THEN '已核准・待採購' WHEN 'shipped' THEN '已出貨'
                                          WHEN 'received' THEN '已收貨' WHEN 'rejected' THEN '退回'
                                          WHEN 'cancelled' THEN '已取消' ELSE rr.status END,
                 'requested_at', rr.requested_at AT TIME ZONE 'Asia/Taipei',
                 'rejected_reason', rr.rejected_reason, 'stockout', rr.stockout_at IS NOT NULL,
                 'notes', rr.notes,
                 'lines', (SELECT COALESCE(jsonb_agg(_mcp_item_label(l.sku_id) || ' ×' || trim_scale(l.qty)
                                    || CASE WHEN l.stockout_at IS NOT NULL THEN '（斷貨）'
                                            WHEN l.cancelled_at IS NOT NULL THEN '（取消）' ELSE '' END
                                    ORDER BY l.id), '[]')
                             FROM restock_request_lines l WHERE l.request_id = rr.id)) AS r
          FROM restock_requests rr JOIN stores s ON s.id = rr.requesting_store_id
         WHERE rr.tenant_id = p_tenant AND rr.requesting_store_id = ANY (p_stores)
           AND rr.requested_at >= now() - make_interval(days => v_days)
           AND (COALESCE(v_args ->> 'status', '') = ''
                OR (v_args ->> 'status' = 'open' AND rr.status IN ('pending','approved_transfer','approved_pr','shipped'))
                OR rr.status = v_args ->> 'status')
         ORDER BY rr.requested_at DESC LIMIT v_limit) z), '[]'));

  -- --------------------------------------------------------------------
  WHEN 'find_members' THEN
    IF v_kw IS NULL OR length(v_kw) < 2 THEN
      RETURN jsonb_build_object('error', 'bad_arguments',
                                'message', '需要 keyword（會員名稱、LINE 名稱、會員編號或手機末 4 碼以上），至少 2 個字。');
    END IF;
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 20), 1), 50);
    v_result := (
      WITH hit AS MATERIALIZED (
        SELECT mb.id FROM members mb
         WHERE mb.tenant_id = p_tenant
           AND (mb.member_no = v_kw OR mb.name ILIKE v_like OR mb.line_display_name ILIKE v_like
                OR (v_kw ~ '^[0-9]{4,}$' AND mb.phone LIKE '%' || v_kw))
        UNION
        SELECT f.member_id FROM store_line_followers f
         WHERE f.tenant_id = p_tenant AND f.store_id = ANY (p_stores) AND f.member_id IS NOT NULL
           AND f.display_name ILIKE v_like),
      m AS MATERIALIZED (
        SELECT mb.id, mb.member_no, mb.name, mb.home_store_id, mb.phone,
               (SELECT f.display_name FROM store_line_followers f
                 WHERE f.tenant_id = p_tenant AND f.member_id = mb.id AND f.store_id = ANY (p_stores) AND f.followed
                 ORDER BY f.last_event_at DESC NULLS LAST LIMIT 1) AS line_name,
               EXISTS (SELECT 1 FROM store_line_followers f
                        WHERE f.tenant_id = p_tenant AND f.member_id = mb.id AND f.store_id = ANY (p_stores)
                          AND f.followed) AS follows,
               (SELECT max(co.created_at) FROM customer_orders co
                 WHERE co.member_id = mb.id AND co.pickup_store_id = ANY (p_stores)) AS last_order_at
          FROM hit JOIN members mb ON mb.id = hit.id
         WHERE COALESCE(mb.status, '') NOT IN ('merged','deleted')
           AND COALESCE(mb.member_type, '') <> 'store_internal')
      SELECT jsonb_build_object(
        'members', COALESCE(jsonb_agg(jsonb_build_object(
                      'member_no', m.member_no,
                      'phone_last6', CASE WHEN v_phone6 THEN public._mcp_phone6(m.phone) END,
                      'name', public._mcp_mask_name(m.name),
                      'line_name', public._mcp_mask_name(m.line_name),
                      'follows_store_line', m.follows,
                      'home_store', (SELECT s.name FROM stores s WHERE s.id = m.home_store_id),
                      'last_order_at', m.last_order_at AT TIME ZONE 'Asia/Taipei')
                    ORDER BY m.follows DESC, m.last_order_at DESC NULLS LAST), '[]'),
        'note', CASE WHEN v_phone6
                     THEN '名稱裡的數字已遮掉；phone_last6 是手機後 6 碼（只給店長認人用，不要轉貼給別人或寫進助理動態）。'
                     ELSE '名稱裡的數字已遮掉，不提供電話。' END
             || '要發 LINE：把 line_name 給店長確認是哪一位，'
             || '再用 member_no 呼叫 send_line_message；follows_store_line=false 的人收不到這家店的 LINE。')
        FROM (SELECT * FROM m
               WHERE m.home_store_id = ANY (p_stores) OR m.follows OR m.last_order_at IS NOT NULL
               ORDER BY m.follows DESC, m.last_order_at DESC NULLS LAST LIMIT v_limit) m);

  -- --------------------------------------------------------------------
  WHEN 'find_customer_orders' THEN
    IF v_kw IS NULL OR length(v_kw) < 1 THEN
      RETURN jsonb_build_object('error', 'bad_arguments', 'message', '需要 keyword（客人暱稱、LINE 名稱或會員編號）。');
    END IF;
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 30), 1), 100);
    v_result := (
      WITH m AS MATERIALIZED (
        SELECT co.id, co.order_no, co.nickname_snapshot, co.status, co.created_at, co.pickup_store_id,
               co.member_id, co.campaign_id
          FROM customer_orders co
          LEFT JOIN members mb ON mb.id = co.member_id
         WHERE co.tenant_id = p_tenant AND co.pickup_store_id = ANY (p_stores)
           AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')
           AND COALESCE(mb.member_type, '') <> 'store_internal'
           AND (co.nickname_snapshot ILIKE v_like OR mb.name ILIKE v_like
                OR mb.line_display_name ILIKE v_like OR mb.member_no = v_kw)
           AND CASE WHEN COALESCE((v_args ->> 'include_closed')::boolean, false) THEN TRUE
                    ELSE co.status NOT IN ('completed','cancelled','expired','transferred_out') END
         ORDER BY co.created_at DESC LIMIT v_limit)
      SELECT jsonb_build_object(
        'member_nos', (SELECT COALESCE(jsonb_agg(DISTINCT mb.member_no), '[]')
                         FROM m JOIN members mb ON mb.id = m.member_id),
        'members', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                              'member_no', x.member_no, 'line_name', x.line_name, 'orders', x.n,
                              'phone_last6', CASE WHEN v_phone6 THEN public._mcp_phone6(x.phone) END)
                              ORDER BY x.n DESC), '[]')
                      FROM (SELECT mb.member_no, mb.phone, count(*) AS n,
                                   public._mcp_mask_name((SELECT f.display_name FROM store_line_followers f
                                      WHERE f.tenant_id = p_tenant AND f.member_id = mb.id
                                        AND f.store_id = ANY (p_stores) AND f.followed
                                      ORDER BY f.last_event_at DESC NULLS LAST LIMIT 1)) AS line_name
                              FROM m JOIN members mb ON mb.id = m.member_id
                             GROUP BY mb.id, mb.member_no, mb.phone) x),
        'orders', COALESCE(jsonb_agg(jsonb_build_object(
                     'order_no', m.order_no, 'customer', public._mcp_mask_name(m.nickname_snapshot),
                     'member_no', (SELECT mb.member_no FROM members mb WHERE mb.id = m.member_id),
                     'store', (SELECT name FROM stores WHERE id = m.pickup_store_id),
                     'campaign', (SELECT c.name FROM group_buy_campaigns c WHERE c.id = m.campaign_id),
                     'status', m.status, 'created_at', m.created_at AT TIME ZONE 'Asia/Taipei',
                     'unpicked_amount', (SELECT COALESCE(sum(_mcp_item_amount(i.qty, i.unit_price, i.discount_amount)), 0)
                                           FROM customer_order_items i
                                          WHERE i.order_id = m.id AND i.status IN ('pending','reserved','ready')),
                     'unpicked_items', (SELECT COALESCE(jsonb_agg(_mcp_item_label(i.sku_id) || ' ×' || trim_scale(i.qty)), '[]')
                                          FROM customer_order_items i
                                         WHERE i.order_id = m.id AND i.status IN ('pending','reserved','ready')))
                   ORDER BY m.created_at DESC), '[]'),
        'note', '預設只列還沒結的單；include_closed=true 連已完成 / 取消一起列。客人暱稱裡的數字已遮掉；不提供電話、姓名、地址等個資'
                || CASE WHEN v_phone6 THEN '（店長例外：members 帶手機後 6 碼 phone_last6，只給店長認人用）。' ELSE '。' END
                || '暱稱只是下單時填的字，同一個暱稱可能是好幾位不同的會員（看 members）；'
                || '要發 LINE 前，先把 members 的 line_name 給店長看，確認是哪一位再用 member_no 發。')
        FROM m);

  -- --------------------------------------------------------------------
  WHEN 'top_items' THEN
    v_to   := COALESCE(NULLIF(v_args ->> 'date_to', '')::date, v_today);
    v_from := COALESCE(NULLIF(v_args ->> 'date_from', '')::date, v_to - 29);
    IF v_from > v_to OR v_to - v_from > 92 THEN
      RETURN jsonb_build_object('error', 'bad_arguments', 'message', '日期區間最多 93 天。');
    END IF;
    v_limit := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'limit', '')::int, 20), 1), 100);
    v_result := jsonb_build_object('date_from', v_from, 'date_to', v_to, 'items', COALESCE((
      SELECT jsonb_agg(z.r ORDER BY z.qty DESC) FROM (
        SELECT sum(i.qty) AS qty, jsonb_build_object(
                 'sku_id', i.sku_id, 'item', _mcp_item_label(i.sku_id),
                 'qty', sum(i.qty), 'orders', count(DISTINCT co.id),
                 'amount', sum(_mcp_item_amount(i.qty, i.unit_price, i.discount_amount)),
                 'picked_up_qty', COALESCE(sum(i.qty) FILTER (WHERE i.status = 'picked_up'), 0)) AS r
          FROM customer_orders co
          JOIN customer_order_items i ON i.order_id = co.id AND i.status NOT IN ('cancelled','expired')
          LEFT JOIN members mb ON mb.id = co.member_id
         WHERE co.tenant_id = p_tenant AND co.pickup_store_id = ANY (p_stores)
           AND co.created_at >= (v_from::timestamp AT TIME ZONE 'Asia/Taipei')
           AND co.created_at <  ((v_to + 1)::timestamp AT TIME ZONE 'Asia/Taipei')
           AND co.status NOT IN ('cancelled','expired','transferred_out')
           AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')
           AND COALESCE(mb.member_type, '') <> 'store_internal'
         GROUP BY i.sku_id
         ORDER BY sum(i.qty) DESC LIMIT v_limit) z), '[]'),
      'note', '依下單日統計（台北時間），不含內部補貨單。金額為商品金額。');

  -- --------------------------------------------------------------------
  WHEN 'list_stockouts' THEN
    v_days := LEAST(GREATEST(COALESCE(NULLIF(v_args ->> 'days', '')::int, 7), 1), 60);
    v_result := jsonb_build_object('stockouts', COALESCE((
      SELECT jsonb_agg(z.r ORDER BY z.at DESC) FROM (
        SELECT max(i.stockout_at) AS at, jsonb_build_object(
                 'item', _mcp_item_label(i.sku_id),
                 'campaign', c.campaign_no || ' ' || c.name,
                 'stockout_at', max(i.stockout_at) AT TIME ZONE 'Asia/Taipei',
                 'affected_orders', count(DISTINCT co.id), 'qty', sum(i.qty),
                 'order_nos', (array_agg(DISTINCT co.order_no))[1:20]) AS r
          FROM customer_order_items i
          JOIN customer_orders co ON co.id = i.order_id
          LEFT JOIN group_buy_campaigns c ON c.id = co.campaign_id
         WHERE i.tenant_id = p_tenant AND i.stockout_at >= now() - make_interval(days => v_days)
           AND co.pickup_store_id = ANY (p_stores)
           AND COALESCE(co.order_kind, '') NOT IN ('restock','offset')
         GROUP BY i.sku_id, c.campaign_no, c.name) z), '[]'),
      'note', '斷貨的品項已自動取消、不會跟客人收錢。');

  -- --------------------------------------------------------------------
  WHEN 'arrival_margin' THEN
    -- 到貨毛利（20261216000100 起；000200 加未來日期）：
    --   received  已收貨：這段期間本店收進來的調撥品項（實收量），售價用零售價
    --   in_transit 在途：已出貨、本店還沒收的調撥單（出貨量），區間含今天或以後才算，售價用零售價
    --   expected  預計到貨：預計到貨日落在區間內（且 >= 今天）的開團，本店還沒出貨的訂單（pending / confirmed）品項，售價用訂單單價
    -- 成本一律用分店價；價格取目前生效的那一筆。
    v_to   := COALESCE(NULLIF(v_args ->> 'date_to', '')::date, NULLIF(v_args ->> 'date', '')::date, v_today);
    v_from := COALESCE(NULLIF(v_args ->> 'date_from', '')::date, NULLIF(v_args ->> 'date', '')::date, v_to);
    IF v_from > v_to OR v_to - v_from > 30 THEN
      RETURN jsonb_build_object('error', 'bad_arguments', 'message', '日期區間最多 31 天，且 date_from 不能晚於 date_to。');
    END IF;
    WITH src AS (
      -- 已收貨
      SELECT 'received'::text AS kind, ti.sku_id, ti.qty_received AS qty, NULL::numeric AS sell, t.transfer_no AS ref
        FROM transfers t
        JOIN stores s ON s.location_id = t.dest_location AND s.id = ANY (p_stores)
        JOIN transfer_items ti ON ti.transfer_id = t.id
       WHERE t.tenant_id = p_tenant AND t.status IN ('received', 'closed')
         AND t.received_at >= (v_from::timestamp AT TIME ZONE 'Asia/Taipei')
         AND t.received_at <  ((v_to + 1)::timestamp AT TIME ZONE 'Asia/Taipei')
         AND ti.sku_id IS NOT NULL AND COALESCE(ti.qty_received, 0) > 0
      UNION ALL
      -- 在途（已出貨、還沒收）
      SELECT 'in_transit', ti.sku_id, COALESCE(ti.qty_shipped, ti.qty_requested), NULL, t.transfer_no
        FROM transfers t
        JOIN stores s ON s.location_id = t.dest_location AND s.id = ANY (p_stores)
        JOIN transfer_items ti ON ti.transfer_id = t.id
       WHERE t.tenant_id = p_tenant AND t.status = 'shipped' AND v_to >= v_today
         AND ti.sku_id IS NOT NULL AND COALESCE(ti.qty_shipped, ti.qty_requested, 0) > 0
      UNION ALL
      -- 預計到貨的開團（本店還沒出貨的訂單）
      SELECT 'expected', coi.sku_id, coi.qty, coi.unit_price,
             c.campaign_no || CASE WHEN c.expected_arrival_date IS NOT NULL
                                   THEN '（預計 ' || to_char(c.expected_arrival_date, 'MM/DD') || '）'
                                   ELSE '（已結單）' END
        FROM group_buy_campaigns c
        JOIN customer_orders co ON co.campaign_id = c.id AND co.tenant_id = p_tenant
                               AND co.pickup_store_id = ANY (p_stores) AND co.status IN ('pending', 'confirmed')
        JOIN customer_order_items coi ON coi.order_id = co.id AND coi.status IN ('pending', 'reserved', 'ready')
       WHERE c.tenant_id = p_tenant AND c.status <> 'cancelled'
         AND (c.expected_arrival_date BETWEEN GREATEST(v_from, v_today) AND v_to
              -- 開團幾乎都沒填預計到貨日：問到今天以後時，最近 7 天結單、本店還沒出貨的也算（沒有確切日期）
              OR (v_to > v_today AND c.expected_arrival_date IS NULL AND c.status IN ('locked', 'closed')
                  AND c.end_at >= now() - interval '7 days'))
         AND coi.sku_id IS NOT NULL AND coi.qty > 0
    ), priced AS (
      SELECT x.kind, x.sku_id, x.qty, x.ref,
             COALESCE(x.sell, rp.price) AS sell, bp.price AS branch_price
        FROM src x
        LEFT JOIN LATERAL (SELECT p.price FROM prices p
                            WHERE p.tenant_id = p_tenant AND p.sku_id = x.sku_id AND p.scope = 'retail' AND p.scope_id IS NULL
                              AND p.effective_from <= now() AND (p.effective_to IS NULL OR p.effective_to > now())
                            ORDER BY p.effective_from DESC LIMIT 1) rp ON TRUE
        LEFT JOIN LATERAL (SELECT p.price FROM prices p
                            WHERE p.tenant_id = p_tenant AND p.sku_id = x.sku_id AND p.scope = 'branch' AND p.scope_id IS NULL
                              AND p.effective_from <= now() AND (p.effective_to IS NULL OR p.effective_to > now())
                            ORDER BY p.effective_from DESC LIMIT 1) bp ON TRUE
    ), agg AS (
      SELECT kind, sku_id, sum(qty) AS qty, min(branch_price) AS branch_price,
             round(sum(qty * sell) / NULLIF(sum(qty) FILTER (WHERE sell IS NOT NULL), 0), 2) AS sell,
             sum(qty * sell) AS sell_total, bool_or(sell IS NULL) AS no_sell,
             string_agg(DISTINCT ref, '、') AS refs
        FROM priced GROUP BY kind, sku_id
    ), sec AS (
      SELECT kind,
             jsonb_build_object(
               'items', count(*), 'qty', COALESCE(sum(qty), 0),
               'branch_total', COALESCE(sum(qty * branch_price) FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell), 0),
               'sell_total',   COALESCE(sum(sell_total)        FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell), 0),
               'margin_total', COALESCE(sum(sell_total - qty * branch_price) FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell), 0),
               'margin_rate_pct', round(100 * sum(sell_total - qty * branch_price) FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell)
                                   / NULLIF(sum(sell_total) FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell), 0), 1),
               'unpriced_items', count(*) FILTER (WHERE branch_price IS NULL OR no_sell),
               'items_detail', COALESCE(jsonb_agg(jsonb_build_object(
                         'item', _mcp_item_label(sku_id), 'qty', trim_scale(qty),
                         'branch_price', branch_price, 'sell_price', sell,
                         'unit_margin', sell - branch_price,
                         'margin', sell_total - qty * branch_price,
                         'refs', refs)
                       ORDER BY sell_total - qty * branch_price DESC NULLS LAST)
                       FILTER (WHERE sku_id IS NOT NULL), '[]')) AS j,
             COALESCE(sum(sell_total - qty * branch_price) FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell), 0) AS m,
             COALESCE(sum(sell_total) FILTER (WHERE branch_price IS NOT NULL AND NOT no_sell), 0) AS st
        FROM agg GROUP BY kind
    )
    SELECT jsonb_build_object(
             'date_from', v_from, 'date_to', v_to, 'today', v_today,
             'received',   COALESCE((SELECT j FROM sec WHERE kind = 'received'),   '{"items":0}'::jsonb),
             'in_transit', COALESCE((SELECT j FROM sec WHERE kind = 'in_transit'), '{"items":0}'::jsonb),
             'expected',   COALESCE((SELECT j FROM sec WHERE kind = 'expected'),   '{"items":0}'::jsonb),
             'total', jsonb_build_object(
               'margin_total', COALESCE((SELECT sum(m) FROM sec), 0),
               'sell_total', COALESCE((SELECT sum(st) FROM sec), 0),
               'margin_rate_pct', round(100 * (SELECT sum(m) FROM sec) / NULLIF((SELECT sum(st) FROM sec), 0), 1)),
             'note', 'received = 已收貨（依收貨時間、實收量，售價用零售價）；in_transit = 已出貨還沒收（不分日期，區間含今天以後才列）；'
                     || 'expected = 本店還沒出貨的開團訂單：預計到貨日在區間內的團，加上（問到今天以後時）最近 7 天結單的團，後者沒有確切日期（售價用訂單單價）。成本都用分店價，價格是目前生效的價。'
                     || '毛利是帳面估算；沒設價的品項不算進合計（unpriced_items）。')
      INTO v_result;

  ELSE
    RETURN jsonb_build_object('error', 'unknown_tool');
  END CASE;

  RETURN v_result;
END;
$function$;
