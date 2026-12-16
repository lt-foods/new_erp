-- MCP 新工具 arrival_margin：本店某天（或一段期間，最多 31 天）收貨的調撥品項，
-- 每項的實收件數、分店價、零售價、每件與合計毛利，以及整體合計與毛利率。
-- 店長問「今天到貨毛利」時用（奶茶 2026-12-16 回報算不出來）。價格同 20261216000000 search_products 的取法。
-- 基底：線上 pg_get_functiondef（2026-12-16，含 20261216000000）；rollback 指回 20261216000000_mcp_product_prices.sql。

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
        SELECT mb.id, mb.member_no, mb.name, mb.home_store_id,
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
                      'name', public._mcp_mask_name(m.name),
                      'line_name', public._mcp_mask_name(m.line_name),
                      'follows_store_line', m.follows,
                      'home_store', (SELECT s.name FROM stores s WHERE s.id = m.home_store_id),
                      'last_order_at', m.last_order_at AT TIME ZONE 'Asia/Taipei')
                    ORDER BY m.follows DESC, m.last_order_at DESC NULLS LAST), '[]'),
        'note', '名稱裡的數字已遮掉，不提供電話。要發 LINE：把 line_name 給店長確認是哪一位，'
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

  -- --------------------------------------------------------------------
  WHEN 'arrival_margin' THEN
    -- 到貨毛利：這段期間本店收貨的調撥品項 × （零售價 − 分店價）。價格取目前生效的那一筆。
    v_to   := COALESCE(NULLIF(v_args ->> 'date_to', '')::date, NULLIF(v_args ->> 'date', '')::date, v_today);
    v_from := COALESCE(NULLIF(v_args ->> 'date_from', '')::date, NULLIF(v_args ->> 'date', '')::date, v_to);
    IF v_from > v_to OR v_to - v_from > 30 THEN
      RETURN jsonb_build_object('error', 'bad_arguments', 'message', '日期區間最多 31 天，且 date_from 不能晚於 date_to。');
    END IF;
    WITH rows AS (
      SELECT t.transfer_no, s.name AS store,
             CASE t.transfer_type WHEN 'hq_to_store' THEN '總倉出貨' WHEN 'store_to_store' THEN '店對店'
                                  ELSE t.transfer_type END AS type,
             (t.received_at AT TIME ZONE 'Asia/Taipei') AS received_at,
             ti.sku_id, ti.qty_received AS qty,
             (SELECT p.price FROM prices p
               WHERE p.tenant_id = p_tenant AND p.sku_id = ti.sku_id AND p.scope = 'branch' AND p.scope_id IS NULL
                 AND p.effective_from <= now() AND (p.effective_to IS NULL OR p.effective_to > now())
               ORDER BY p.effective_from DESC LIMIT 1) AS branch_price,
             (SELECT p.price FROM prices p
               WHERE p.tenant_id = p_tenant AND p.sku_id = ti.sku_id AND p.scope = 'retail' AND p.scope_id IS NULL
                 AND p.effective_from <= now() AND (p.effective_to IS NULL OR p.effective_to > now())
               ORDER BY p.effective_from DESC LIMIT 1) AS retail_price
        FROM transfers t
        JOIN stores s ON s.location_id = t.dest_location AND s.id = ANY (p_stores)
        JOIN transfer_items ti ON ti.transfer_id = t.id
       WHERE t.tenant_id = p_tenant AND t.status IN ('received', 'closed')
         AND t.received_at >= (v_from::timestamp AT TIME ZONE 'Asia/Taipei')
         AND t.received_at <  ((v_to + 1)::timestamp AT TIME ZONE 'Asia/Taipei')
         AND ti.sku_id IS NOT NULL AND COALESCE(ti.qty_received, 0) > 0
    ), agg AS (
      SELECT sku_id, min(branch_price) AS branch_price, min(retail_price) AS retail_price,
             sum(qty) AS qty, string_agg(DISTINCT transfer_no, '、') AS transfers,
             string_agg(DISTINCT type, '、') AS types
        FROM rows GROUP BY sku_id
    )
    SELECT jsonb_build_object(
             'date_from', v_from, 'date_to', v_to,
             'summary', jsonb_build_object(
               'items', count(*),
               'qty', COALESCE(sum(qty), 0),
               'branch_total', COALESCE(sum(qty * branch_price) FILTER (WHERE branch_price IS NOT NULL AND retail_price IS NOT NULL), 0),
               'retail_total', COALESCE(sum(qty * retail_price) FILTER (WHERE branch_price IS NOT NULL AND retail_price IS NOT NULL), 0),
               'margin_total', COALESCE(sum(qty * (retail_price - branch_price)) FILTER (WHERE branch_price IS NOT NULL AND retail_price IS NOT NULL), 0),
               'margin_rate_pct', round(100 * sum(qty * (retail_price - branch_price)) FILTER (WHERE branch_price IS NOT NULL AND retail_price IS NOT NULL)
                                   / NULLIF(sum(qty * retail_price) FILTER (WHERE branch_price IS NOT NULL AND retail_price IS NOT NULL), 0), 1),
               'unpriced_items', count(*) FILTER (WHERE branch_price IS NULL OR retail_price IS NULL)),
             'items', COALESCE(jsonb_agg(jsonb_build_object(
                        'item', _mcp_item_label(sku_id), 'qty', trim_scale(qty),
                        'branch_price', branch_price, 'retail_price', retail_price,
                        'unit_margin', retail_price - branch_price,
                        'margin', qty * (retail_price - branch_price),
                        'type', types, 'transfers', transfers)
                      ORDER BY qty * (retail_price - branch_price) DESC NULLS LAST), '[]'),
             'note', '依收貨時間算（台北時間）；件數是實收量。毛利＝(零售價 − 分店價) × 實收件數，價格用目前生效的價，'
                     || '不是收貨當時的價；沒設價的品項不算進合計（unpriced_items）。這是帳面估算，不代表都賣得掉。')
      INTO v_result
      FROM agg;

  ELSE
    RETURN jsonb_build_object('error', 'unknown_tool');
  END CASE;

  RETURN v_result;
END;
$function$;
