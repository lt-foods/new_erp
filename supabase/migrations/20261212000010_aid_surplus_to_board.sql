-- ============================================================================
-- 20261212000010_aid_surplus_to_board.sql
-- 每天總倉多派的貨 → 店長確認後發到互助交流板（後台按鈕 + AI 助理工具）
--
-- 「多派」的算法（Alex 2026-12-12：庫存扣掉已承諾）：
--   可發量 = LEAST(
--              這一天從總倉（hq_to_store）收進來的量,
--              on_hand − promised − waiting − 在途池子量   ← 同 _sku_free_qty_with_pool（配給客人那一套）
--                      − 本店這個 SKU 已經掛在互助板上還沒被認領完的量 )
--   取 LEAST 是為了只發「這一批」多出來的，不把店裡本來就有的現貨一起掛上去。
--   _sku_commitment 一家店只呼叫一次（傳整個 SKU 陣列），不要包 per-row LATERAL。
--
-- 一律要店長確認：系統只列清單，按下「發到互助」（後台）或在 AI 助理裡說好（post_aid_surplus）
-- 才會真的建貼文。建貼文走既有的 rpc_post_manual_spot，有綁 SKU → 別店可以認領。
-- 發文前再算一次可發量，超過就跳過（另一台剛發過、或貨剛被配掉）。
--
-- 改動：
--   新增 _aid_surplus_candidates / _aid_post_surplus / rpc_aid_surplus_candidates / rpc_aid_post_surplus
--   mcp_call：基底 20261212000000（同日第一版），加 list_aid_surplus / post_aid_surplus 兩支工具、
--             今日總覽加 aid_surplus_items。rollback：重跑 20261212000000 的 mcp_call 定義。
-- ============================================================================

CREATE OR REPLACE FUNCTION public._aid_surplus_candidates(p_store_id bigint, p_date date)
RETURNS TABLE (sku_id bigint, label text, received_qty numeric, on_hand numeric,
               committed_qty numeric, listed_qty numeric, suggested_qty numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  WITH st AS (
    SELECT s.tenant_id, s.location_id FROM stores s WHERE s.id = p_store_id
  ), recv AS (
    SELECT ti.sku_id, sum(ti.qty_received) AS qty
      FROM st
      JOIN transfers t ON t.tenant_id = st.tenant_id AND t.dest_location = st.location_id
      JOIN transfer_items ti ON ti.transfer_id = t.id
      JOIN skus k ON k.id = ti.sku_id
     WHERE t.transfer_type = 'hq_to_store' AND t.status IN ('received','closed')
       AND t.received_at >= (p_date::timestamp AT TIME ZONE 'Asia/Taipei')
       AND t.received_at <  ((p_date + 1)::timestamp AT TIME ZONE 'Asia/Taipei')
       AND COALESCE(ti.qty_received, 0) > 0
       AND k.sku_code <> 'MISC-01'
     GROUP BY ti.sku_id
  ), c AS MATERIALIZED (
    -- 一家店只算一次，傳整個 SKU 陣列
    SELECT * FROM public._sku_commitment(p_store_id, ARRAY(SELECT r.sku_id FROM recv r))
  )
  SELECT r.sku_id,
         public._mcp_item_label(r.sku_id),
         r.qty,
         COALESCE(sb.on_hand, 0),
         COALESCE(c.promised, 0) + COALESCE(c.waiting, 0)
           + GREATEST(COALESCE(c.pool_claimed, 0) - COALESCE(c.pool_arrived, 0), 0),
         COALESCE(l.qty, 0),
         GREATEST(LEAST(
           r.qty,
           COALESCE(sb.on_hand, 0) - COALESCE(c.promised, 0) - COALESCE(c.waiting, 0)
             - (COALESCE(c.pool_claimed, 0) - COALESCE(c.pool_arrived, 0))
             - COALESCE(l.qty, 0)), 0)
    FROM recv r
    CROSS JOIN st
    LEFT JOIN c ON c.sku_id = r.sku_id
    LEFT JOIN stock_balances sb ON sb.tenant_id = st.tenant_id AND sb.location_id = st.location_id
                               AND sb.sku_id = r.sku_id
    LEFT JOIN LATERAL (
      SELECT sum(b.qty_remaining) AS qty FROM mutual_aid_board b
       WHERE b.offering_store_id = p_store_id AND b.sku_id = r.sku_id
         AND b.post_type = 'offer' AND b.status = 'active' AND b.expires_at > now()) l ON TRUE;
$$;

-- 實際發文。p_user = 按下確認的人（後台＝auth.uid()；AI 助理＝連線的主人）。
CREATE OR REPLACE FUNCTION public._aid_post_surplus(p_user uuid, p_store_id bigint, p_items jsonb,
                                                    p_expires_days int, p_via text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope   jsonb := public._mcp_user_scope(p_user);
  v_today   date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_days    int := LEAST(GREATEST(COALESCE(p_expires_days, 3), 1), 14);
  v_it      jsonb;
  v_sku     bigint;
  v_qty     numeric;
  v_cap     numeric;
  v_label   text;
  v_id      bigint;
  v_posted  jsonb := '[]';
  v_skipped jsonb := '[]';
BEGIN
  IF v_scope IS NULL THEN RETURN jsonb_build_object('error', 'role_not_allowed'); END IF;
  IF p_store_id IS NULL OR NOT (p_store_id IN (SELECT jsonb_array_elements_text(v_scope -> 'store_ids')::bigint)) THEN
    RETURN jsonb_build_object('error', 'store_not_allowed');
  END IF;
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) = 0
     OR jsonb_array_length(p_items) > 100 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', 'items 要 1～100 筆');
  END IF;

  FOR v_it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_sku := NULLIF(v_it ->> 'sku_id', '')::bigint;
    v_qty := NULLIF(v_it ->> 'qty', '')::numeric;
    SELECT k.suggested_qty, k.label INTO v_cap, v_label
      FROM public._aid_surplus_candidates(p_store_id, v_today) k WHERE k.sku_id = v_sku;
    IF v_qty IS NULL OR v_qty <= 0 THEN
      v_skipped := v_skipped || jsonb_build_object('sku_id', v_sku, 'reason', '數量要大於 0');
    ELSIF COALESCE(v_cap, 0) <= 0 THEN
      v_skipped := v_skipped || jsonb_build_object('sku_id', v_sku, 'item', v_label, 'reason', '今天沒有多出來的量了');
    ELSIF v_qty > v_cap THEN
      v_skipped := v_skipped || jsonb_build_object('sku_id', v_sku, 'item', v_label,
                     'reason', '超過可發量 ' || trim_scale(v_cap));
    ELSE
      v_id := public.rpc_post_manual_spot(
        p_offering_store_id => p_store_id, p_sku_id => v_sku, p_spot_title => v_label,
        p_qty_available => v_qty, p_expires_at => now() + make_interval(days => v_days),
        p_note => '總倉多派 ' || to_char(v_today, 'MM/DD') || CASE WHEN p_via = 'ai' THEN '（AI 助理代發，店長確認）' ELSE '' END,
        p_operator => p_user);
      v_posted := v_posted || jsonb_build_object('board_id', v_id, 'sku_id', v_sku, 'item', v_label, 'qty', v_qty);
    END IF;
  END LOOP;

  RETURN jsonb_build_object('posted', v_posted, 'skipped', v_skipped,
                            'expires_at', (now() + make_interval(days => v_days)) AT TIME ZONE 'Asia/Taipei');
END;
$$;

-- 後台用（登入中的店長 / 總部）
CREATE OR REPLACE FUNCTION public.rpc_aid_surplus_candidates(p_store_id bigint, p_date date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope jsonb := public._mcp_user_scope(auth.uid());
BEGIN
  IF v_scope IS NULL THEN RETURN jsonb_build_object('error', 'role_not_allowed'); END IF;
  IF NOT (p_store_id IN (SELECT jsonb_array_elements_text(v_scope -> 'store_ids')::bigint)) THEN
    RETURN jsonb_build_object('error', 'store_not_allowed');
  END IF;
  RETURN jsonb_build_object('items', COALESCE((
    SELECT jsonb_agg(to_jsonb(k) ORDER BY k.suggested_qty DESC, k.label)
      FROM public._aid_surplus_candidates(p_store_id, COALESCE(p_date, (now() AT TIME ZONE 'Asia/Taipei')::date)) k
     WHERE k.suggested_qty > 0), '[]'));
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_aid_post_surplus(p_store_id bigint, p_items jsonb, p_expires_days int DEFAULT 3)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$ SELECT public._aid_post_surplus(auth.uid(), p_store_id, p_items, p_expires_days, 'admin') $$;

-- mcp_call：基底 20261212000000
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

    -- ------------------------------------------------------------------
    WHEN 'list_aid_surplus' THEN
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

    -- ------------------------------------------------------------------
    WHEN 'post_aid_surplus' THEN
      IF NOT (v_args ? 'store_id') OR jsonb_typeof(v_args -> 'items') IS DISTINCT FROM 'array' THEN
        v_result := jsonb_build_object('error', 'bad_arguments', 'message', '需要 store_id 與 items（[{sku_id, qty}]）。');
      ELSE
        v_result := public._aid_post_surplus((v_ctx ->> 'user_id')::uuid, v_stores[1], v_args -> 'items',
                                             COALESCE(NULLIF(v_args ->> 'expires_days', '')::int, 3), 'ai');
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


REVOKE ALL ON FUNCTION public._aid_surplus_candidates(bigint, date),
  public._aid_post_surplus(uuid, bigint, jsonb, int, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.rpc_aid_surplus_candidates(bigint, date),
  public.rpc_aid_post_surplus(bigint, jsonb, int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_aid_surplus_candidates(bigint, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_aid_post_surplus(bigint, jsonb, int) TO authenticated;

-- rollback：
-- DROP FUNCTION public.rpc_aid_post_surplus(bigint, jsonb, int), public.rpc_aid_surplus_candidates(bigint, date),
--   public._aid_post_surplus(uuid, bigint, jsonb, int, text), public._aid_surplus_candidates(bigint, date);
-- 並重跑 20261212000000 的 mcp_call（之後才能 DROP，否則 mcp_call 引用不到）。
