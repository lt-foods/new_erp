-- ============================================================================
-- 記事本漏單提醒：上線設定（貼到 Supabase SQL 視窗執行，前提是 20261219000100 已套用）
--
-- 1. 把下面兩處 <門市名稱> 換成要收通知那家店在系統裡的店名（stores.name，要一字不差）。
-- 2. 整段執行。最後一個結果是一組綁定代碼（XXXX-XXXX-XXXX，7 天內有效、用一次就作廢）。
--    ⚠ 代碼只會顯示這一次（資料庫只存雜湊）；交給店長，請他加通知帳號好友後打給它。
-- 3. 店長收到「綁定完成」即可。代碼弄丟或過期 → 跑 new-code.sql 再產一組。
--
-- 會寫入：line_todo_notify_settings 一列（已有就只是確保開啟）、line_todo_notify_bind_codes 一列。
-- 不動任何訂單、留言、社群設定。
-- ============================================================================

-- 店名要剛好對到一家，否則停下來（不會寫入任何東西）
DO $$
DECLARE v_n INT;
BEGIN
  SELECT count(*) INTO v_n FROM public.stores WHERE name = '<門市名稱>';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '店名「<門市名稱>」對到 % 家店，要剛好 1 家。請檢查店名。', v_n;
  END IF;
END $$;

WITH st AS (
  SELECT id, tenant_id FROM public.stores WHERE name = '<門市名稱>'
), up AS (
  INSERT INTO public.line_todo_notify_settings (tenant_id, store_id)
  SELECT tenant_id, id FROM st
  ON CONFLICT (tenant_id, store_id) DO UPDATE SET enabled = TRUE
  RETURNING id
)
SELECT public.line_todo_notify_new_bind_code(up.id) AS 綁定代碼_只顯示這一次 FROM up;

-- 確認這家店有綁到社群（0 個 ＝ 不會有任何通知；要先到「LINE 記事本 → 社群設定」把社群綁到這家店）
SELECT count(*) AS 綁這家店的社群數
  FROM public.line_note_communities lc
  JOIN public.stores s ON s.id = lc.store_id AND s.tenant_id = lc.tenant_id
 WHERE s.name = '<門市名稱>';
