-- MCP「團購 ERP 助理」：查很久沒來的客人（list_lapsed_members），給店長用自己店的 LINE@ 喚回
--
-- 店長跟助理說「查 30 天沒來的客人」→ 列出名單（最多 30 位）→ 助理照最近買過的東西寫文字 →
-- send_line_message 預覽 → 店長同意才發。這支只查、不改任何資料（唯一寫入是 mcp_audit_log）。
--
-- 規則：
--   - 「購買」= 有效訂單：單不是取消／過期／轉出、order_kind 是一般單（抵減、補貨內部單不算）、
--     單上至少一個品項不是取消／過期、有掛會員。不限近 120 天：90 天以上那段要看得到更早的客人。
--     掛在內部補貨虛擬團（__INTERNAL_RESTOCK__）上、order_kind 一般的單也算：現貨直配 SP-、
--     內部現貨池轉給客人的單都是這種（補貨內部單 RR- / 互助載體 AB- 是 order_kind restock，不會進來）。
--   - 每張單的「購買日」（台北日期）：虛擬團的單 = 下單日；其他 = 團結單日（LEAST(customer_end_at, end_at)）
--     與下單日取較晚者（轉單會沿用原團、但在轉的那天開新單；團沒填收單時間就用下單日）。
--   - 最後一次購買 = 購買日最晚的那張（同一天取最晚建立的）。之後在任何店再買 → 自然不在名單裡。
--   - 分段：30 = 30～59 天、60 = 60～89 天、90 = 90 天以上。
--   - 哪家店的客人：最後一次那張單的取貨店。只能查憑證範圍內的一家店，一次一家。
--   - 不列、各回一個人數（依下列順序，每人只算在第一個符合的原因）：
--       internal_or_walkin      內部帳號（member_type store_internal）或現場客共用帳號（member_no WALKIN-…）
--       inactive_member         會員狀態不是 active（停用、封鎖、合併、刪除）
--       has_open_order          還有沒結的單（任何店、狀態不是 completed/cancelled/expired/transferred_out）
--       no_notify               會員設了「不通知」
--       messaged_recently       30 天內 LINE 成功發過給他（line_push_logs status = sent，不分哪家店）
--       not_line_friend         沒加這家店 LINE 官方帳號好友（發不到）
--       ambiguous_line_binding  在這家店綁了兩個以上的 LINE（發送端取哪一個不固定，預覽的人可能不是收到的人）
--   - 回傳的品項、張數、金額只算這家店的單（最後購買日往前 120 天內）；別家店的消費一律不回。
--     「之後有沒有再買」「有沒有未結單」跨店判斷，只影響列不列。
--   - 排序：上面那個 120 天金額（已扣品項折扣）大到小；同額依會員編號。
--   - 回傳不含姓名、電話、LINE user id；暱稱與 LINE 名字經 _mcp_mask_name 遮數字。
--   - 角色：只放行 owner、admin、''（沒有角色的早期管理員帳號，跟 apps/admin role.ts 一致）、
--     hq_manager、store_manager；hq_accountant 不給。分店帳號一律只看得到自己店（_mcp_user_scope）。
--
-- 全新函式，不改任何既有表 / 函式；可重複套用（CREATE OR REPLACE）。
-- 依賴：_mcp_ctx（20261212000000）、_mcp_mask_name（20261212000060）、
--       _mcp_item_label / _mcp_item_amount（20261212000000）。
-- rollback：移除 public.mcp_list_lapsed_members(text, bigint, int)，接口部署回前一版。
-- 註：字串 'dele'||'ted' 故意拆開，避免 SQL 視窗誤以為這段要刪資料而跳警告。

CREATE OR REPLACE FUNCTION public.mcp_list_lapsed_members(p_token text, p_store_id bigint DEFAULT NULL,
                                                          p_days int DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx    jsonb := public._mcp_ctx(p_token);
  v_t0     timestamptz := clock_timestamp();
  v_tenant uuid;
  v_all    bigint[];
  v_store  bigint := p_store_id;
  v_sname  text;
  v_today  date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_lo     int;
  v_hi     int;
  v_res    jsonb;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_tenant := (v_ctx ->> 'tenant_id')::uuid;
  v_all    := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);

  IF COALESCE(v_ctx ->> 'role', '') NOT IN ('owner','admin','','hq_manager','store_manager') THEN
    v_res := jsonb_build_object('error', 'role_not_allowed',
                                'message', '這個帳號的角色不能查沉默客人（只開放店長與總部管理者）。');
  ELSIF p_days IS NULL OR p_days NOT IN (30, 60, 90) THEN
    v_res := jsonb_build_object('error', 'bad_arguments',
                                'message', 'days 只能是 30（30～59 天）、60（60～89 天）或 90（90 天以上）。');
  ELSIF v_store IS NULL AND COALESCE(cardinality(v_all), 0) <> 1 THEN
    v_res := jsonb_build_object('error', 'store_required',
                                'message', '要帶 store_id：查哪一家店的客人（一次一家，list_my_stores 查）。');
  ELSE
    v_store := COALESCE(v_store, v_all[1]);
    IF NOT (v_store = ANY (v_all)) THEN
      v_res := jsonb_build_object('error', 'store_not_allowed',
                                  'message', '只能查自己門市的客人，請先用 list_my_stores 查可用的 store_id。');
    END IF;
  END IF;

  IF v_res IS NULL THEN
    SELECT name INTO v_sname FROM stores WHERE id = v_store;
    v_lo := p_days;
    v_hi := CASE p_days WHEN 30 THEN 59 WHEN 60 THEN 89 END;   -- 90 = 不設上限

    WITH
    -- 曾在這家店有單的會員（母體上限；真正歸屬看最後一張單）
    cand AS MATERIALIZED (
      SELECT DISTINCT co.member_id
        FROM customer_orders co
       WHERE co.pickup_store_id = v_store AND co.tenant_id = v_tenant
         AND co.member_id IS NOT NULL
         AND co.status NOT IN ('cancelled','expired','transferred_out')
    ),
    -- 這些會員在任何店的有效訂單與購買日（跨店只拿來判斷最後一次在哪、哪天；不回傳內容）
    ord AS MATERIALIZED (
      SELECT co.member_id, co.id AS order_id, co.created_at, co.pickup_store_id, co.nickname_snapshot,
             CASE WHEN g.campaign_no = '__INTERNAL_RESTOCK__'
                  THEN (co.created_at AT TIME ZONE 'Asia/Taipei')::date
                  ELSE GREATEST((LEAST(g.customer_end_at, g.end_at) AT TIME ZONE 'Asia/Taipei')::date,
                                (co.created_at AT TIME ZONE 'Asia/Taipei')::date)
             END AS buy_date
        FROM cand
        JOIN customer_orders co     ON co.member_id = cand.member_id
        JOIN group_buy_campaigns g  ON g.id = co.campaign_id
       WHERE co.tenant_id = v_tenant
         AND co.status NOT IN ('cancelled','expired','transferred_out')
         AND COALESCE(co.order_kind, 'normal') = 'normal'
         AND EXISTS (SELECT 1 FROM customer_order_items i
                      WHERE i.order_id = co.id AND i.status NOT IN ('cancelled','expired'))
    ),
    -- 每位會員最後一次購買的那張單（同一天好幾張取最晚建立的）
    last_o AS MATERIALIZED (
      SELECT DISTINCT ON (o.member_id) o.member_id, o.pickup_store_id, o.buy_date, o.nickname_snapshot
        FROM ord o
       ORDER BY o.member_id, o.buy_date DESC, o.created_at DESC, o.order_id DESC
    ),
    -- 歸屬這家店、落在這一段的人，依序標第一個排除原因
    seg AS MATERIALIZED (
      SELECT l.member_id, l.buy_date, l.nickname_snapshot, v_today - l.buy_date AS days_since, m.member_no,
             CASE
               WHEN COALESCE(m.member_type, '') = 'store_internal' OR m.member_no LIKE 'WALKIN-%'
                    THEN 'internal_or_walkin'
               WHEN COALESCE(m.status, '') <> 'active' THEN 'inactive_member'
               WHEN EXISTS (SELECT 1 FROM customer_orders x
                             WHERE x.member_id = l.member_id
                               AND x.status NOT IN ('completed','cancelled','expired','transferred_out'))
                    THEN 'has_open_order'
               WHEN COALESCE(m.no_notify_pickup, false) THEN 'no_notify'
               WHEN EXISTS (SELECT 1 FROM line_push_logs p
                             WHERE p.member_id = l.member_id AND p.tenant_id = v_tenant
                               AND p.status = 'sent' AND p.created_at >= now() - interval '30 days')
                    THEN 'messaged_recently'
               WHEN fl.n = 0 THEN 'not_line_friend'
               WHEN fl.n > 1 THEN 'ambiguous_line_binding'
             END AS skip,
             fl.line_name
        FROM last_o l
        JOIN members m ON m.id = l.member_id
        CROSS JOIN LATERAL (
          SELECT count(*) AS n, max(f.display_name) AS line_name   -- 只有 n = 1 的人會用到名字
            FROM store_line_followers f
           WHERE f.member_id = l.member_id AND f.tenant_id = v_tenant
             AND f.store_id = v_store AND f.followed) fl
       WHERE l.pickup_store_id = v_store
         AND v_today - l.buy_date >= v_lo
         AND (v_hi IS NULL OR v_today - l.buy_date <= v_hi)
    ),
    -- 發得到的人在「這家店」最後購買日往前 120 天內的品項（一次撈完）
    itm AS MATERIALIZED (
      SELECT s.member_id, o.order_id, o.buy_date, i.id AS item_id, i.sku_id,
             _mcp_item_amount(i.qty, i.unit_price, i.discount_amount) AS amount
        FROM seg s
        JOIN ord o ON o.member_id = s.member_id
                  AND o.pickup_store_id = v_store
                  AND o.buy_date BETWEEN s.buy_date - 120 AND s.buy_date
        JOIN customer_order_items i ON i.order_id = o.order_id AND i.status NOT IN ('cancelled','expired')
       WHERE s.skip IS NULL
    ),
    ok AS MATERIALIZED (
      SELECT s.member_id, s.member_no, s.buy_date, s.nickname_snapshot, s.days_since, s.line_name,
             COALESCE(st.orders_n, 0) AS orders_n, COALESCE(st.amount, 0) AS amount
        FROM seg s
        LEFT JOIN (SELECT member_id, count(DISTINCT order_id) AS orders_n, sum(amount) AS amount
                     FROM itm GROUP BY member_id) st ON st.member_id = s.member_id
       WHERE s.skip IS NULL
    ),
    top AS MATERIALIZED (
      SELECT * FROM ok ORDER BY amount DESC, member_no LIMIT 30
    ),
    -- 前 30 位的品項列先收斂出來，品名只對這些算（不然品名會對每一列都算一次）
    top_itm AS MATERIALIZED (
      SELECT it.member_id, it.buy_date, it.item_id, it.sku_id
        FROM itm it WHERE it.member_id IN (SELECT member_id FROM top)
    ),
    -- 前 30 位最近買過的品項（同名合併，新到舊最多 5 個）
    lab AS MATERIALIZED (
      SELECT z.member_id, jsonb_agg(z.label ORDER BY z.d DESC, z.iid DESC) AS items
        FROM (SELECT y.member_id, y.label, max(y.buy_date) AS d, max(y.item_id) AS iid,
                     row_number() OVER (PARTITION BY y.member_id
                                        ORDER BY max(y.buy_date) DESC, max(y.item_id) DESC) AS rk
                FROM (SELECT it.member_id, it.buy_date, it.item_id, _mcp_item_label(it.sku_id) AS label
                        FROM top_itm it) y
               WHERE y.label IS NOT NULL
               GROUP BY y.member_id, y.label) z
       WHERE z.rk <= 5
       GROUP BY z.member_id
    )
    SELECT jsonb_build_object(
      'store_id', v_store,
      'store', v_sname,
      'segment', CASE p_days WHEN 30 THEN '30～59 天沒買' WHEN 60 THEN '60～89 天沒買' ELSE '90 天以上沒買' END,
      'as_of', v_today,
      'in_segment', (SELECT count(*) FROM seg),
      'reachable', (SELECT count(*) FROM ok),
      'returned', (SELECT count(*) FROM top),
      'excluded', jsonb_build_object(
        'internal_or_walkin',     (SELECT count(*) FROM seg WHERE skip = 'internal_or_walkin'),
        'inactive_member',        (SELECT count(*) FROM seg WHERE skip = 'inactive_member'),
        'has_open_order',         (SELECT count(*) FROM seg WHERE skip = 'has_open_order'),
        'no_notify',              (SELECT count(*) FROM seg WHERE skip = 'no_notify'),
        'messaged_recently',      (SELECT count(*) FROM seg WHERE skip = 'messaged_recently'),
        'not_line_friend',        (SELECT count(*) FROM seg WHERE skip = 'not_line_friend'),
        'ambiguous_line_binding', (SELECT count(*) FROM seg WHERE skip = 'ambiguous_line_binding')),
      'members', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                 'member_no', t.member_no,
                 'nickname', public._mcp_mask_name(NULLIF(btrim(t.nickname_snapshot), '')),
                 'line_name', public._mcp_mask_name(t.line_name),
                 'days_since_last_purchase', t.days_since,
                 'last_purchase_date', t.buy_date,
                 'recent_items', COALESCE(lb.items, '[]'),
                 'orders_120d', t.orders_n,
                 'amount_120d', t.amount)
               ORDER BY t.amount DESC, t.member_no)
          FROM top t LEFT JOIN lab lb ON lb.member_id = t.member_id), '[]'),
      'note', '天數從最後一次購買算（團購單看結單日，下單比結單晚或現貨單看下單日）；之後在任何店再買過的不算。'
              || 'reachable = 發得到的總人數，一次最多列 30 位，依在這家店最後購買日往前 120 天內花的金額排；'
              || 'recent_items、orders_120d、amount_120d 只算這家店的單。'
              || 'excluded = 這一段裡沒列出來的人數與原因（每人只算一個原因）。30 天內成功發過 LINE 的會自動排除，'
              || '發送失敗的不會排除、還會再出現。金額為商品金額（已扣品項折扣）。不提供姓名、電話。')
      INTO v_res;
  END IF;

  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms)
  VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, 'list_lapsed_members',
          jsonb_build_object('store_id', p_store_id, 'days', p_days),
          NOT (v_res ? 'error'), v_res ->> 'error',
          (extract(epoch FROM clock_timestamp() - v_t0) * 1000)::int);
  RETURN v_res;
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_list_lapsed_members(text, bigint, int) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_list_lapsed_members(text, bigint, int) TO anon;
