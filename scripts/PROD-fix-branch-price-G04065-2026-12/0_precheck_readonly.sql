-- 只看不改：整支只有查詢，不會寫入、不會改任何資料
-- 商品 G04065-01（台灣竹莢魚蝴蝶切）改分店價之前的現況
WITH s AS (
  SELECT id, tenant_id FROM skus WHERE sku_code = 'G04065-01'
)
SELECT * FROM (
  SELECT 1 AS "順序", '商品頁價目' AS "項目",
         CASE p.scope WHEN 'cost' THEN '成本價' ELSE '分店價' END AS "單號或名稱",
         CASE WHEN p.effective_to IS NULL THEN '目前使用中' ELSE '以前的' END AS "狀態",
         NULL::numeric AS "數量",
         p.price::numeric AS "成本或進貨單價",
         NULL::numeric AS "請購單上的分店價",
         to_char(p.effective_from AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI') AS "時間"
    FROM prices p
    JOIN s ON s.id = p.sku_id
   WHERE p.scope IN ('cost', 'branch') AND p.scope_id IS NULL

  UNION ALL
  SELECT 2, '總倉庫存', l.name, '右邊是平均成本',
         b.on_hand::numeric, b.avg_cost::numeric, NULL,
         to_char(b.last_movement_at AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI')
    FROM stock_balances b
    JOIN s ON s.id = b.sku_id AND s.tenant_id = b.tenant_id
    JOIN locations l ON l.id = b.location_id
   WHERE l.type = 'central_warehouse'

  UNION ALL
  SELECT 3, '派給店的', COUNT(DISTINCT t.id)::text || ' 張派貨單',
         CASE WHEN COUNT(t.id) = 0 THEN '還沒派' ELSE '已經派過' END,
         COALESCE(SUM(ti.qty_shipped), 0)::numeric, MAX(sm.unit_cost)::numeric, NULL,
         to_char(MIN(t.shipped_at) AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI')
    FROM s
    LEFT JOIN (transfer_items ti
               JOIN transfers t ON t.id = ti.transfer_id
                               AND t.transfer_type = 'hq_to_store'
                               AND t.status <> 'cancelled')
           ON ti.sku_id = s.id
    LEFT JOIN stock_movements sm ON sm.id = ti.out_movement_id

  UNION ALL
  SELECT 4, '採購單', po.po_no,
         CASE po.status
           WHEN 'draft' THEN '草稿'
           WHEN 'sent' THEN '已發給廠商'
           WHEN 'partially_received' THEN '收了一部分'
           WHEN 'fully_received' THEN '收齊了'
           WHEN 'closed' THEN '已結案'
           WHEN 'cancelled' THEN '已取消'
           ELSE po.status
         END || '，已收 ' || COALESCE(poi.qty_received, 0)::float8::text,
         poi.qty_ordered::numeric, poi.unit_cost::numeric, NULL,
         to_char(po.created_at AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI')
    FROM purchase_order_items poi
    JOIN s ON s.id = poi.sku_id
    JOIN purchase_orders po ON po.id = poi.po_id

  UNION ALL
  SELECT 5, '請購單', pr.pr_no,
         CASE
           WHEN pr.status = 'cancelled' THEN '已取消'
           WHEN pr.review_status = 'pending_review' THEN '等審核'
           WHEN pr.review_status = 'approved' THEN '已審過'
           WHEN pr.status = 'draft' THEN '草稿'
           ELSE COALESCE(pr.review_status, pr.status)
         END || CASE WHEN pri.po_item_id IS NULL THEN '，還沒轉採購單' ELSE '，已轉採購單' END,
         pri.qty_requested::numeric, pri.unit_cost::numeric, pri.franchise_price::numeric,
         to_char(pr.created_at AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI')
    FROM purchase_request_items pri
    JOIN s ON s.id = pri.sku_id
    JOIN purchase_requests pr ON pr.id = pri.pr_id
) x
ORDER BY "順序", "時間";
