-- MCP：發 LINE 前看得到「實際會收到的 LINE 名字」
--
-- 2026-12-12 平鎮：店長要發給「珊瑪616533」，AI 用 find_customer_orders 搜 616533，
-- 而暱稱「珊瑪616533-平鎮」掛在 7 個不同會員的訂單上（店員代下單沿用同一個暱稱），
-- AI 挑了其中一個（LINE 名「小CHU」）發了兩次「晚安」，本人當然沒收到。
-- 暱稱是下單時填的字，不代表是哪一個人；能代表收件人的只有該店官方帳號好友的 LINE 名字。
--
-- 改動：
--   * find_customer_orders：每張單帶 member_no；另回 members[]（member_no + 該店 LINE 名，
--     數字遮掉），一個暱稱對到多人時看得出來。
--   * mcp_line_targets：每個收件人帶 line_name（該店官方帳號好友的 LINE 名，數字遮掉），
--     預覽時給店長核對。
--
-- 基底：_mcp_call_ext / mcp_line_targets 皆為 20261212000060_mcp_mask_customer（最新版）。
-- rollback：重跑 20261212000060 的這兩支函式。

CREATE OR REPLACE FUNCTION public._mcp_call_ext(p_tenant uuid, p_all bigint[], p_stores bigint[],
                                               p_tool text, p_args jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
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
                              'member_no', x.member_no, 'line_name', x.line_name, 'orders', x.n)
                              ORDER BY x.n DESC), '[]')
                      FROM (SELECT mb.member_no, count(*) AS n,
                                   public._mcp_mask_name((SELECT f.display_name FROM store_line_followers f
                                      WHERE f.tenant_id = p_tenant AND f.member_id = mb.id
                                        AND f.store_id = ANY (p_stores) AND f.followed
                                      ORDER BY f.last_event_at DESC NULLS LAST LIMIT 1)) AS line_name
                              FROM m JOIN members mb ON mb.id = m.member_id
                             GROUP BY mb.id, mb.member_no) x),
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
        'note', '預設只列還沒結的單；include_closed=true 連已完成 / 取消一起列。客人暱稱裡的數字已遮掉；不提供電話、姓名、地址等個資。'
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

  ELSE
    RETURN jsonb_build_object('error', 'unknown_tool');
  END CASE;

  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_line_targets(p_token text, p_store_id bigint, p_kind text,
                                                   p_order_nos text[] DEFAULT NULL,
                                                   p_member_nos text[] DEFAULT NULL,
                                                   p_message text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx     jsonb := public._mcp_ctx(p_token);
  v_tenant  uuid;
  v_all     bigint[];
  v_store   bigint := p_store_id;
  v_sname   text;
  v_msg     text := NULLIF(btrim(COALESCE(p_message, '')), '');
  v_targets jsonb := '[]';
  v_skipped jsonb := '[]';
  v_seen    bigint[] := '{}';
  r         record;
  v_line    text;
  v_lname   text;
  v_items   text;
  v_text    text;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_tenant := (v_ctx ->> 'tenant_id')::uuid;
  v_all    := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);

  IF v_store IS NULL THEN
    IF cardinality(v_all) = 1 THEN v_store := v_all[1];
    ELSE RETURN jsonb_build_object('error', 'store_required',
                                   'message', '要帶 store_id：用哪一家店的 LINE 官方帳號發（list_my_stores 查）。');
    END IF;
  END IF;
  IF NOT (v_store = ANY (v_all)) THEN
    RETURN jsonb_build_object('error', 'store_not_allowed', 'message', '只能用自己門市的 LINE 官方帳號發。');
  END IF;
  SELECT name INTO v_sname FROM stores WHERE id = v_store;

  IF p_kind NOT IN ('pickup','message') THEN
    RETURN jsonb_build_object('error', 'bad_arguments');
  END IF;
  IF COALESCE(cardinality(p_order_nos), 0) + COALESCE(cardinality(p_member_nos), 0) = 0
     OR COALESCE(cardinality(p_order_nos), 0) + COALESCE(cardinality(p_member_nos), 0) > 30 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '收件對象要 1～30 個（訂單號或會員編號）。');
  END IF;
  IF p_kind = 'pickup' AND COALESCE(cardinality(p_member_nos), 0) > 0 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '到貨通知只收訂單號；要發其他訊息用 send_line_message。');
  END IF;
  IF p_kind = 'message' AND v_msg IS NULL THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '需要 message（要發的內容）。');
  END IF;
  IF v_msg IS NOT NULL AND length(v_msg) > 2000 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', 'message 最多 2000 字。');
  END IF;

  FOR r IN
    -- 訂單號
    SELECT 'order' AS src, q.no, co.id AS order_id, co.status, co.pickup_store_id, co.last_notify_pickup_at,
           co.nickname_snapshot AS nick, m.id AS member_id, NULL::text AS member_name, m.status AS m_status,
           m.no_notify_pickup, m.member_type
      FROM (SELECT DISTINCT btrim(x) AS no FROM unnest(COALESCE(p_order_nos, '{}')) x) q
      LEFT JOIN customer_orders co ON co.tenant_id = v_tenant AND co.order_no = q.no
      LEFT JOIN members m ON m.id = co.member_id
    UNION ALL
    -- 會員編號
    SELECT 'member', q.no, NULL, NULL, NULL, NULL,
           (SELECT co2.nickname_snapshot FROM customer_orders co2
             WHERE co2.member_id = m.id AND co2.pickup_store_id = v_store
             ORDER BY co2.created_at DESC LIMIT 1),
           m.id, NULL::text, m.status, m.no_notify_pickup, m.member_type
      FROM (SELECT DISTINCT btrim(x) AS no FROM unnest(COALESCE(p_member_nos, '{}')) x) q
      LEFT JOIN members m ON m.tenant_id = v_tenant AND m.member_no = q.no
  LOOP
    IF r.member_id IS NULL OR (r.src = 'order' AND r.pickup_store_id IS DISTINCT FROM v_store) THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '找不到，或不是這家店的單');
      CONTINUE;
    ELSIF COALESCE(r.member_type, '') = 'store_internal' THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '內部單 / 內部帳號');
      CONTINUE;
    ELSIF COALESCE(r.m_status, '') IN ('merged','deleted') THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '會員已停用 / 合併');
      CONTINUE;
    END IF;

    IF p_kind = 'pickup' THEN
      IF r.status NOT IN ('ready','partially_completed') THEN
        v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '還沒到貨（狀態 ' || r.status || '）');
        CONTINUE;
      ELSIF COALESCE(r.no_notify_pickup, false) THEN
        v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '客人設了「不通知」');
        CONTINUE;
      ELSIF r.last_notify_pickup_at > now() - interval '12 hours' THEN
        v_skipped := v_skipped || jsonb_build_object('target', r.no,
                       'reason', '12 小時內已通知過（' || to_char(r.last_notify_pickup_at AT TIME ZONE 'Asia/Taipei', 'MM/DD HH24:MI') || '）');
        CONTINUE;
      END IF;
    ELSIF r.member_id = ANY (v_seen) THEN
      CONTINUE;  -- 任意訊息：同一位客人只發一次
    END IF;

    v_line := NULL; v_lname := NULL;
    SELECT f.line_user_id, f.display_name INTO v_line, v_lname FROM store_line_followers f
     WHERE f.tenant_id = v_tenant AND f.store_id = v_store AND f.member_id = r.member_id AND f.followed;
    IF v_line IS NULL THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '客人沒有加「' || v_sname || '」的 LINE 官方帳號好友');
      CONTINUE;
    END IF;

    v_items := NULL;
    IF r.order_id IS NOT NULL THEN
      SELECT string_agg(_mcp_item_label(i.sku_id) || ' ×' || trim_scale(i.qty), '、' ORDER BY i.id) INTO v_items
        FROM customer_order_items i
       WHERE i.order_id = r.order_id AND i.status IN ('pending','reserved','ready');
    END IF;

    v_text := CASE
      WHEN v_msg IS NOT NULL THEN
        replace(replace(replace(v_msg, '{name}', COALESCE(public._mcp_mask_name(r.nick), '')),
                        '{items}', COALESCE(v_items, '')), '{store}', COALESCE(v_sname, ''))
      ELSE '您好，您訂的 ' || COALESCE(v_items, '商品') || ' 已經到' || COALESCE(v_sname, '店') || '了，可以來取貨囉，謝謝您！'
    END;

    v_seen := v_seen || r.member_id;
    v_targets := v_targets || jsonb_build_object(
      'target', r.no, 'order_id', r.order_id, 'member_id', r.member_id,
      'customer', public._mcp_mask_name(r.nick),
      'line_name', public._mcp_mask_name(v_lname), 'text', v_text);
  END LOOP;

  RETURN jsonb_build_object('tenant_id', v_tenant, 'store_id', v_store, 'store', v_sname,
                            'targets', v_targets, 'skipped', v_skipped);
END;
$$;
