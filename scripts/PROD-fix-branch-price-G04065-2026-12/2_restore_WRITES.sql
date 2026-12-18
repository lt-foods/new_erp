-- ⛔ 這支會寫入。只有「改錯了要退回 35」才貼，平常不用。
-- 刪掉第 1 支新增的那筆 38，把原本的 35 恢復成目前使用中。
-- 第 1 支之後有人再改過分店價、或 12 月月結不是草稿，就停下來什麼都不改。
DO $restore$
DECLARE
  c_sku_code CONSTANT text        := 'G04065-01';
  c_from     CONSTANT timestamptz := '2026-12-17 00:00:00+08';
  c_reason   CONSTANT text        := 'G04065-01 分店價 35 改 38，回推到 12/17 派貨前（2026-12-18 小瀾確認）';
  v_sku    bigint;
  v_tenant uuid;
  v_new_id bigint;
  v_old_id bigint;
  v_n      int;
BEGIN
  SET LOCAL lock_timeout = '5s';
  LOCK TABLE public.prices IN SHARE ROW EXCLUSIVE MODE;

  v_sku    := (SELECT id FROM public.skus WHERE sku_code = c_sku_code);
  v_tenant := (SELECT tenant_id FROM public.skus WHERE id = v_sku);

  v_n := (SELECT count(*) FROM public.prices
           WHERE tenant_id = v_tenant AND sku_id = v_sku AND scope = 'branch' AND scope_id IS NULL);
  v_new_id := (SELECT id FROM public.prices
                WHERE tenant_id = v_tenant AND sku_id = v_sku AND scope = 'branch' AND scope_id IS NULL
                  AND price = 38 AND effective_from = c_from AND effective_to IS NULL AND reason = c_reason);
  v_old_id := (SELECT id FROM public.prices
                WHERE tenant_id = v_tenant AND sku_id = v_sku AND scope = 'branch' AND scope_id IS NULL
                  AND price = 35 AND effective_to = c_from);
  IF v_n <> 2 OR v_new_id IS NULL OR v_old_id IS NULL THEN
    RAISE EXCEPTION '【停】分店價紀錄不是「剛改完」的樣子（現在 % 筆），不自動還原。請截圖給我。', v_n;
  END IF;

  v_n := (SELECT count(*) FROM public.store_monthly_settlements
           WHERE tenant_id = v_tenant AND settlement_month = DATE '2026-12-01' AND status <> 'draft');
  IF v_n > 0 THEN
    RAISE EXCEPTION '【停】12 月月結已經有 % 張不是草稿，不自動還原。', v_n;
  END IF;

  DELETE FROM public.prices WHERE id = v_new_id;
  UPDATE public.prices SET effective_to = NULL WHERE id = v_old_id;
END;
$restore$;

SELECT * FROM (
  SELECT 1 AS "順序", '分店價紀錄' AS "項目", p.price AS "分店價",
         to_char(p.effective_from AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI') AS "從",
         COALESCE(to_char(p.effective_to AT TIME ZONE 'Asia/Taipei', 'YYYY-MM-DD HH24:MI'), '目前使用中') AS "到",
         NULL::numeric AS "數量"
    FROM public.prices p JOIN public.skus s ON s.id = p.sku_id AND s.tenant_id = p.tenant_id
   WHERE s.sku_code = 'G04065-01' AND p.scope = 'branch' AND p.scope_id IS NULL
  UNION ALL
  SELECT 2,
         CASE WHEN count(i.id) = 0 THEN '12 月月結：沒有存著 38 的明細，不用重算'
              ELSE '⚠ 12 月月結草稿還存著 38：到月結頁選 2026-12 重新產生，產生前不要送店家核對、不要按確認（右邊是數量）' END,
         NULL, NULL, NULL, COALESCE(sum(i.qty_received), 0)::numeric
    FROM public.store_monthly_settlements m
    JOIN public.store_monthly_settlement_items i ON i.settlement_id = m.id
    JOIN public.skus s ON s.id = i.sku_id
   WHERE s.sku_code = 'G04065-01' AND m.settlement_month = DATE '2026-12-01'
     AND i.unit_branch_price = 38
) x
ORDER BY "順序", "從";
