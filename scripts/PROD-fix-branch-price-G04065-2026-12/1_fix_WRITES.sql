-- ⛔ 這支會寫入（只動一個商品的分店價）
-- G04065-01 分店價 35 → 38，從 2026-12-17 00:00 起算（12/17 17:50 派出去的 128 個也算 38）
-- 做兩件事：舊的 35 結束在 12/17 00:00，新增一筆 38。成本價、庫存、派貨單都不動。
-- 只要現況跟 12/18 查到的不一樣，就整筆停下來、什麼都不改。
DO $fix$
DECLARE
  c_sku_code CONSTANT text        := 'G04065-01';
  c_old      CONSTANT numeric     := 35;
  c_new      CONSTANT numeric     := 38;
  c_from     CONSTANT timestamptz := '2026-12-17 00:00:00+08';
  c_docs     CONSTANT int         := 15;
  c_qty      CONSTANT numeric     := 128;
  c_operator CONSTANT uuid        := NULL;  -- ← 紀錄版不放帳號代碼；執行前填總部帳號，空著會直接停
  c_reason   CONSTANT text        := 'G04065-01 分店價 35 改 38，回推到 12/17 派貨前（2026-12-18 小瀾確認）';
  v_sku    bigint;
  v_tenant uuid;
  v_n      int;
BEGIN
  SET LOCAL lock_timeout = '5s';
  -- 改的這一瞬間不讓別人同時寫價目表（查詢不受影響）
  LOCK TABLE public.prices IN SHARE ROW EXCLUSIVE MODE;

  v_n := (SELECT count(*) FROM public.skus WHERE sku_code = c_sku_code);
  IF v_n <> 1 THEN
    RAISE EXCEPTION '【停】品號 % 找到 % 筆（應該 1 筆）。什麼都沒改。', c_sku_code, v_n;
  END IF;
  v_sku    := (SELECT id FROM public.skus WHERE sku_code = c_sku_code);
  v_tenant := (SELECT tenant_id FROM public.skus WHERE id = v_sku);

  IF NOT EXISTS (SELECT 1 FROM auth.users u
                  WHERE u.id = c_operator
                    AND (u.raw_app_meta_data ->> 'tenant_id') = v_tenant::text
                    AND COALESCE(u.raw_app_meta_data ->> 'role', '') IN ('', 'owner', 'admin', 'hq_manager', 'hq_accountant')) THEN
    RAISE EXCEPTION '【停】操作人帳號不是總部帳號。什麼都沒改。';
  END IF;

  -- 分店價紀錄要剛好一筆：35、目前使用中、比 12/17 早
  v_n := (SELECT count(*) FROM public.prices
           WHERE tenant_id = v_tenant AND sku_id = v_sku AND scope = 'branch' AND scope_id IS NULL);
  IF v_n <> 1 OR NOT EXISTS (
       SELECT 1 FROM public.prices
        WHERE tenant_id = v_tenant AND sku_id = v_sku AND scope = 'branch' AND scope_id IS NULL
          AND price = c_old AND effective_to IS NULL AND effective_from < c_from) THEN
    RAISE EXCEPTION '【停】分店價紀錄跟查到的不一樣（現在有 % 筆），可能已經有人改過。什麼都沒改，請截圖給我。', v_n;
  END IF;

  -- 派貨要剛好是查到的那批：15 張、128 個、都在 12/17 之後
  v_n := (SELECT count(DISTINCT t.id)
            FROM public.transfer_items ti JOIN public.transfers t ON t.id = ti.transfer_id
           WHERE ti.sku_id = v_sku AND t.transfer_type = 'hq_to_store' AND t.status <> 'cancelled');
  IF v_n <> c_docs
     OR (SELECT COALESCE(sum(ti.qty_shipped), 0)
           FROM public.transfer_items ti JOIN public.transfers t ON t.id = ti.transfer_id
          WHERE ti.sku_id = v_sku AND t.transfer_type = 'hq_to_store' AND t.status <> 'cancelled') <> c_qty
     OR EXISTS (SELECT 1
                  FROM public.transfer_items ti JOIN public.transfers t ON t.id = ti.transfer_id
                 WHERE ti.sku_id = v_sku AND t.transfer_type = 'hq_to_store' AND t.status <> 'cancelled'
                   AND (t.shipped_at IS NULL OR t.shipped_at < c_from)) THEN
    RAISE EXCEPTION '【停】派貨紀錄跟查到的不一樣（現在 % 張）。什麼都沒改，請截圖給我。', v_n;
  END IF;

  -- 12 月月結只要有一張不是草稿就停（送出／確認過的不能偷偷改）
  v_n := (SELECT count(*) FROM public.store_monthly_settlements
           WHERE tenant_id = v_tenant AND settlement_month = DATE '2026-12-01' AND status <> 'draft');
  IF v_n > 0 THEN
    RAISE EXCEPTION '【停】12 月月結已經有 % 張不是草稿。什麼都沒改，請截圖給我。', v_n;
  END IF;

  -- 草稿或待審的請購單如果寫別的分店價，之後審過會把 38 蓋掉
  -- （草稿請購單的審核欄預設就寫「已核准」，所以要看單子狀態，不能只看審核欄）
  v_n := (SELECT count(*)
            FROM public.purchase_request_items pri
            JOIN public.purchase_requests pr ON pr.id = pri.pr_id
           WHERE pri.sku_id = v_sku AND pr.status <> 'cancelled'
             AND (pr.status = 'draft' OR pr.review_status = 'pending_review')
             AND pri.franchise_price > 0 AND pri.franchise_price <> c_new);
  IF v_n > 0 THEN
    RAISE EXCEPTION '【停】有 % 筆草稿或待審的請購單寫著別的分店價，要先改成 38。什麼都沒改。', v_n;
  END IF;

  PERFORM public.rpc_upsert_price(v_tenant, v_sku, 'branch', NULL, c_new, c_from, c_reason, c_operator);

  -- 改完自己核對，不對就整筆退回
  IF EXISTS (SELECT 1
               FROM public.transfer_items ti JOIN public.transfers t ON t.id = ti.transfer_id
              WHERE ti.sku_id = v_sku AND t.transfer_type = 'hq_to_store' AND t.status <> 'cancelled'
                AND public._branch_price_at(v_tenant, v_sku, t.shipped_at) IS DISTINCT FROM c_new)
     OR (SELECT count(*) FROM public.prices
          WHERE tenant_id = v_tenant AND sku_id = v_sku AND scope = 'branch' AND scope_id IS NULL
            AND effective_to IS NULL AND price = c_new) <> 1 THEN
    RAISE EXCEPTION '【停】改完核對不對，已全部退回。';
  END IF;
END;
$fix$;

-- 結果（跑成功才看得到）
SELECT * FROM (
  SELECT 1 AS "順序", '分店價紀錄' AS "項目", p.price AS "分店價",
         to_char(p.effective_from AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI') AS "從",
         COALESCE(to_char(p.effective_to AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI'), '目前使用中') AS "到",
         NULL::numeric AS "數量", NULL::numeric AS "分店價合計"
    FROM public.prices p JOIN public.skus s ON s.id = p.sku_id AND s.tenant_id = p.tenant_id
   WHERE s.sku_code = 'G04065-01' AND p.scope = 'branch' AND p.scope_id IS NULL
  UNION ALL
  SELECT 2, '12/17 起派給店的（照現在價目即時算，不是已存的月結）', NULL, NULL, NULL,
         sum(ti.qty_shipped)::numeric,
         sum(ti.qty_shipped * public._branch_price_at(s.tenant_id, s.id, t.shipped_at))::numeric
    FROM public.skus s
    JOIN public.transfer_items ti ON ti.sku_id = s.id
    JOIN public.transfers t ON t.id = ti.transfer_id
   WHERE s.sku_code = 'G04065-01' AND t.transfer_type = 'hq_to_store' AND t.status <> 'cancelled'
  UNION ALL
  -- 月結明細會把價錢存下來，改價不會自己更新
  SELECT 3,
         CASE WHEN count(i.id) = 0 THEN '12 月月結：沒有存著舊價的明細，不用重算'
              ELSE '⚠ 12 月月結草稿還存著舊價：到月結頁選 2026-12 重新產生，產生前不要送店家核對、不要按確認（右邊是舊價的數量）' END,
         NULL, NULL, NULL, COALESCE(sum(i.qty_received), 0)::numeric, NULL
    FROM public.store_monthly_settlements m
    JOIN public.store_monthly_settlement_items i ON i.settlement_id = m.id
    JOIN public.skus s ON s.id = i.sku_id
   WHERE s.sku_code = 'G04065-01' AND m.settlement_month = DATE '2026-12-01'
     AND i.unit_branch_price IS DISTINCT FROM 38
) x
ORDER BY "順序", "從";
