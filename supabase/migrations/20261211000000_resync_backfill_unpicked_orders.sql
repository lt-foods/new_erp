-- ============================================================================
-- 開團「重新同步商品/價格」：訂單回填擴大到「已確認但還沒取貨」的品項
--
-- 解決的問題（2026-12-11 永和店回報，GRP-20261123-002 媽媽好幫手鐵板麵來囉）
--   開團時 6 個規格的售價全填成 $22（文案寫的是 22/22/30/32/27/32）。
--   11/30 09:19 建採購單 → 本團 45 張訂單自動「已確認」；09:25～09:43 採購才把
--   商品售價改對；13:43 管理員把團重開、按「重新同步商品/價格」→ 團的單價改對了，
--   但這支 RPC 只回填 status='pending'（待確認）的訂單，那 45 張早就是 confirmed
--   ⇒ 預覽寫「回填 0 筆」、訂單一筆都沒動，之後也沒有任何畫面會再提醒。
--   結果：分店進貨價 23/24/20，取貨單照 $22 收（永和 12/11 那張就是這樣收的）；
--   12/11 當天還有 78 個未取品項（153 件）掛著舊價，少收 NT$1,312，
--   已取走的 24 件（少收 NT$202）追不回來。
--   「結單 → 建採購單（訂單自動確認）→ 才補／改售價」是日常順序，所以這個洞每次都會中。
--
-- 做法
--   訂單回填的母體從「待確認訂單」改成：
--     a) 待確認訂單（co.status = 'pending'）—— 照舊，整張單的明細都回填；
--     b) 其他還沒結束的訂單（不是 completed / cancelled / expired / transferred_out）裡
--        **還沒取走**的品項（coi.status IN pending / reserved / ready，
--        跟 rpc_record_pickup 的 v_active_remaining 同一套）。
--   b) 另外跳過「有人手動改過單價」的品項：customer_order_audit_log 裡有 field='unit_price'
--      而且 edit_reason 不是本功能寫的那兩句 —— 店員給的優惠價、補填金額不會被蓋掉。
--   已取貨的品項、已結束的訂單一律不動（錢已經收了）。贈品照舊全程跳過。
--   預覽先算出一份名單（v_target_ids），套用就照那份名單改 —— 預覽看到幾筆就改幾筆。
--   預覽多回：confirmed_orders / confirmed_order_lines（b 那一部分）、orders_scope = 'unpicked'。
--     pending_orders / pending_order_lines / amount_before / amount_after 欄位名沿用，
--     口徑變成 a + b（舊畫面靠 pending_order_lines > 0 判斷「有沒有變更」，沿用才不會漏掉確認鈕）。
--   稽核紀錄：a 沿用原字串；b 寫「…批次回填（已確認未取貨訂單）」。
--
-- 沒有動的：權限（僅管理員）、狀態守門（只 draft／open —— 已結單的團要先重開才能按）、
--   零售價守門、改團名、改文案、改團單價、補新規格、移除停售規格、贈品全程跳過。
--   另外多一道 new_price > 0：零售價查不到的品項不回填（原本會把單價寫成 NULL 而整支失敗）。
--
-- 基底版本
--   rpc_resync_campaign_from_product ← 20261008010000_campaign_resync_description.sql
--   （全 repo 定義 5 支：20260620000010 / 20260620000020 / 20260620000060 /
--     20260819000000 / 20261008010000，最後一支是它）
--   線上版指紋 md5(replace(prosrc, E'\r\n', E'\n')) = f9f09502ef9aebffb0f368d738b2da3f
--   （2026-12-11 實測；線上那份是從 SQL Editor 貼的、換行是 CRLF，換成 LF 後與該檔 $$…$$
--     內文逐字一致）。前置檢查會再比一次。
--   簽名 (BIGINT, BOOLEAN, UUID) RETURNS JSONB 不變 → CREATE OR REPLACE，不需要 DROP。
--
-- 上線順序：本檔先套、畫面後上都安全。
--   舊畫面＋本檔：功能已生效，只是預覽那一行還寫「待確認」（數字是 a + b）。
--   新畫面＋舊函式：沒有 orders_scope → 新畫面照舊寫「待確認」。
--
-- 整份可重貼：前置檢查認得「20261008010000 那一版」（第一次）和「本檔建的版本」（重貼）。
--
-- Rollback：重跑 20261008010000 整份（它的前置檢查認得本檔保留的基底記號）。
--   ⚠ 已經被回填的訂單單價不會自己變回來；逐筆的改前／改後在 customer_order_audit_log。
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 0. 前置檢查 —— 放在所有 DDL 之前、唯讀
-- ----------------------------------------------------------------------------
DO $precheck$
DECLARE
  v_missing TEXT[] := ARRAY[]::TEXT[];
  v_name    TEXT;
  v_cnt     INT;
  v_src     TEXT;
BEGIN
  FOREACH v_name IN ARRAY ARRAY[
    'customer_orders.status',
    'customer_orders.campaign_id',
    'customer_order_items.status',
    'customer_order_items.unit_price',
    'customer_order_items.is_gift',
    'customer_order_items.campaign_item_id',
    'customer_order_audit_log.order_id',
    'customer_order_audit_log.entity_type',
    'customer_order_audit_log.entity_id',
    'customer_order_audit_log.field',
    'customer_order_audit_log.edit_reason',
    'campaign_items.is_gift',
    'group_buy_campaigns.description'
  ] LOOP
    IF NOT EXISTS (
      SELECT 1
        FROM pg_attribute a
       WHERE a.attrelid = to_regclass('public.' || split_part(v_name, '.', 1))
         AND a.attname = split_part(v_name, '.', 2)
         AND a.attnum > 0
         AND NOT a.attisdropped
    ) THEN
      v_missing := v_missing || ('column public.' || v_name);
    END IF;
  END LOOP;

  IF array_length(v_missing, 1) > 0 THEN
    RAISE EXCEPTION E'前置檢查未通過，本檔一行都沒有執行。缺少：\n%',
      array_to_string(v_missing, E'\n');
  END IF;

  SELECT COUNT(*) INTO v_cnt
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public'
     AND p.proname = 'rpc_resync_campaign_from_product';
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION '前置檢查未通過，本檔一行都沒有執行。public.rpc_resync_campaign_from_product 應該剛好 1 支，現在有 % 支', v_cnt;
  END IF;

  SELECT p.prosrc INTO v_src
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public'
     AND p.proname = 'rpc_resync_campaign_from_product'
     AND pg_get_function_identity_arguments(p.oid) = 'p_campaign_id bigint, p_dry_run boolean, p_operator uuid'
     AND pg_get_function_result(p.oid) = 'jsonb';
  IF v_src IS NULL THEN
    RAISE EXCEPTION '前置檢查未通過，本檔一行都沒有執行。public.rpc_resync_campaign_from_product 的參數或回傳型別跟預期 (p_campaign_id bigint, p_dry_run boolean, p_operator uuid) RETURNS jsonb 不一樣';
  END IF;

  -- 線上這支必須是基底那一版（第一次貼；換行統一成 LF 再比），或是本檔建的版本（重貼）
  IF md5(replace(v_src, E'\r\n', E'\n')) <> 'f9f09502ef9aebffb0f368d738b2da3f'
     AND position('resync_backfill_unpicked:20261211000000' IN v_src) = 0 THEN
    RAISE EXCEPTION '前置檢查未通過，本檔一行都沒有執行。線上 rpc_resync_campaign_from_product 不是 20261008010000 那一版（md5=%），也不是本檔建的版本；可能有人改過，請先比對再決定',
      md5(replace(v_src, E'\r\n', E'\n'));
  END IF;
END;
$precheck$;


-- ----------------------------------------------------------------------------
-- 1. rpc_resync_campaign_from_product —— 基底 20261008010000，只改訂單回填那三段
--    （預覽的筆數、預覽的金額、套用的稽核＋UPDATE）與回傳欄位
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rpc_resync_campaign_from_product(
  p_campaign_id BIGINT,
  p_dry_run     BOOLEAN DEFAULT TRUE,
  p_operator    UUID    DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
-- campaign_resync_description:20261008010000（基底記號，保留）
-- resync_backfill_unpicked:20261211000000（本檔記號：前置檢查靠它認出「這是本檔建的版本」，勿刪）
DECLARE
  v_tenant    UUID := (auth.jwt() ->> 'tenant_id')::uuid;
  v_role      TEXT := COALESCE(auth.jwt() -> 'app_metadata' ->> 'role', '');
  v_op        UUID := COALESCE(p_operator, auth.uid());
  v_camp      group_buy_campaigns%ROWTYPE;
  v_prod_name TEXT;
  v_bad_cnt   INT;
  v_bad_list  TEXT;
  v_name_changed       BOOLEAN := FALSE;
  -- 20261008010000：文案←商品文案
  v_prod_desc          TEXT;
  v_desc_changed       BOOLEAN := FALSE;
  v_items_repriced     INT := 0;
  v_items_removed_cnt  INT := 0;
  v_items_removed_json JSONB;
  v_skus_added         INT := 0;
  v_orders             INT := 0;
  v_lines              INT := 0;
  -- 20261211000000：要回填的訂單明細（預覽與套用共用同一份名單）
  v_target_ids         BIGINT[] := '{}';
  v_conf_orders        INT := 0;
  v_conf_lines         INT := 0;
  v_amt_before         NUMERIC := 0;
  v_amt_after          NUMERIC := 0;
  v_items_json         JSONB;
  v_result             JSONB;
BEGIN
  -- ---------- 權限：僅管理員 ----------
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'tenant_id missing in JWT';
  END IF;
  IF v_role NOT IN ('owner','admin','') THEN
    RAISE EXCEPTION '權限不足：僅管理員可重新同步開團（role=%）', v_role;
  END IF;

  -- ---------- 開團 + 狀態守門 ----------
  SELECT * INTO v_camp
    FROM group_buy_campaigns
   WHERE id = p_campaign_id AND tenant_id = v_tenant
   FOR UPDATE;
  IF v_camp.id IS NULL THEN
    RAISE EXCEPTION 'campaign % 不在 tenant 內', p_campaign_id;
  END IF;
  IF v_camp.status NOT IN ('draft','open') THEN
    RAISE EXCEPTION '只有草稿/開團中的開團可以重新同步（目前狀態：%）', v_camp.status;
  END IF;

  -- ---------- 守門：已在 campaign_items 的 active SKU 必須都有有效零售價 ----------
  SELECT COUNT(*),
         string_agg(s.sku_code, ', ' ORDER BY s.sku_code)
    INTO v_bad_cnt, v_bad_list
    FROM campaign_items ci
    JOIN skus s ON s.id = ci.sku_id AND s.tenant_id = ci.tenant_id
   WHERE ci.campaign_id = p_campaign_id
     AND ci.tenant_id   = v_tenant
     AND s.status = 'active'
     -- 20260819000000：贈品本來就是 $0、也不跟零售價走，缺價不該擋住整支 resync
     AND NOT COALESCE(ci.is_gift, FALSE)
     AND COALESCE((
           SELECT pr.price FROM prices pr
            WHERE pr.tenant_id = v_tenant AND pr.sku_id = ci.sku_id
              AND pr.scope = 'retail' AND pr.effective_to IS NULL
            ORDER BY pr.effective_from DESC LIMIT 1
         ), 0) <= 0;
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION '仍有 % 個 active SKU 沒有有效零售價，請先到商品頁設定售價（避免回填成 0）：%',
      v_bad_cnt, v_bad_list;
  END IF;

  -- ---------- 名稱 ----------
  IF v_camp.product_id IS NOT NULL THEN
    SELECT name INTO v_prod_name
      FROM products WHERE id = v_camp.product_id AND tenant_id = v_tenant;
  END IF;
  v_name_changed := (v_prod_name IS NOT NULL AND v_prod_name IS DISTINCT FROM v_camp.name);

  -- ---------- 文案（20261008010000）----------
  -- 團文案＝開團那一刻從商品複製的一份；之後商品文案改了，靠這裡帶進團。
  -- 商品文案沒有字（NULL／空字串／編輯器清空後留下的 <p></p>）→ 不動團文案，避免把團文案清掉。
  IF v_camp.product_id IS NOT NULL THEN
    SELECT description INTO v_prod_desc
      FROM products WHERE id = v_camp.product_id AND tenant_id = v_tenant;
  END IF;
  v_desc_changed := (
    v_prod_desc IS NOT NULL
    AND regexp_replace(v_prod_desc, '<[^>]*>|&nbsp;|[[:space:]]', '', 'gi') <> ''
    AND v_prod_desc IS DISTINCT FROM v_camp.description
  );

  -- ---------- 預覽：reprice 列表 ----------
  SELECT COUNT(*),
         jsonb_agg(jsonb_build_object(
           'sku_id', t.sku_id, 'sku_code', t.sku_code,
           'old_price', t.old_price, 'new_price', t.new_price
         ) ORDER BY t.sku_code)
    INTO v_items_repriced, v_items_json
    FROM (
      SELECT ci.sku_id, s.sku_code, ci.unit_price AS old_price,
             (SELECT pr.price FROM prices pr
               WHERE pr.tenant_id = v_tenant AND pr.sku_id = ci.sku_id
                 AND pr.scope = 'retail' AND pr.effective_to IS NULL
               ORDER BY pr.effective_from DESC LIMIT 1) AS new_price
        FROM campaign_items ci
        JOIN skus s ON s.id = ci.sku_id AND s.tenant_id = ci.tenant_id
       WHERE ci.campaign_id = p_campaign_id AND ci.tenant_id = v_tenant
         AND s.status = 'active'
         -- 20260819000000：贈品的 $0 是刻意的，不列入重新定價
         AND NOT COALESCE(ci.is_gift, FALSE)
    ) t
   WHERE t.old_price IS DISTINCT FROM t.new_price;

  -- ---------- 預覽：將被移除的 discontinued SKU items（無訂單引用）----------
  SELECT COUNT(*),
         jsonb_agg(jsonb_build_object(
           'ci_id', t.ci_id, 'sku_id', t.sku_id, 'sku_code', t.sku_code,
           'unit_price', t.unit_price
         ) ORDER BY t.sku_code)
    INTO v_items_removed_cnt, v_items_removed_json
    FROM (
      SELECT ci.id AS ci_id, ci.sku_id, s.sku_code, ci.unit_price
        FROM campaign_items ci
        JOIN skus s ON s.id = ci.sku_id AND s.tenant_id = ci.tenant_id
       WHERE ci.campaign_id = p_campaign_id AND ci.tenant_id = v_tenant
         AND s.status = 'discontinued'
         AND NOT EXISTS (
           SELECT 1 FROM customer_order_items coi WHERE coi.campaign_item_id = ci.id
         )
    ) t;

  -- ---------- 預覽：補進的新 active SKU ----------
  SELECT COUNT(*) INTO v_skus_added
    FROM skus s
   WHERE v_camp.product_id IS NOT NULL
     AND s.tenant_id  = v_tenant
     AND s.product_id = v_camp.product_id
     AND s.status     = 'active'
     AND NOT EXISTS (SELECT 1 FROM campaign_items ci
                      WHERE ci.campaign_id = p_campaign_id
                        AND ci.tenant_id = v_tenant AND ci.sku_id = s.id)
     AND COALESCE((
           SELECT pr.price FROM prices pr
            WHERE pr.tenant_id = v_tenant AND pr.sku_id = s.id
              AND pr.scope = 'retail' AND pr.effective_to IS NULL
            ORDER BY pr.effective_from DESC LIMIT 1
         ), 0) > 0;

  -- 受影響的訂單明細（20261211000000：待確認 ＋ 已確認但還沒取貨）
  --   待確認（co.status = 'pending'）：照舊，整張單的明細都回填。
  --   其他還沒結束的單（confirmed / shipping / ready / partially_completed…）：
  --     只回填還沒取走的品項（pending / reserved / ready），
  --     而且跳過「有人手動改過單價」的品項（稽核紀錄裡有不是本功能寫的 unit_price 列）。
  --   completed / cancelled / expired / transferred_out 的單不動；已取貨的品項不動。
  SELECT COALESCE(array_agg(coi.id), '{}'),
         COUNT(DISTINCT co.id),
         COUNT(*),
         COUNT(DISTINCT co.id) FILTER (WHERE co.status <> 'pending'),
         COUNT(*)              FILTER (WHERE co.status <> 'pending')
    INTO v_target_ids, v_orders, v_lines, v_conf_orders, v_conf_lines
    FROM customer_orders co
    JOIN customer_order_items coi ON coi.order_id = co.id
    JOIN LATERAL (
      SELECT (SELECT pr.price FROM prices pr
                WHERE pr.tenant_id = v_tenant AND pr.sku_id = coi.sku_id
                  AND pr.scope = 'retail' AND pr.effective_to IS NULL
                ORDER BY pr.effective_from DESC LIMIT 1) AS new_price
    ) rc ON TRUE
    JOIN skus s ON s.id = coi.sku_id AND s.tenant_id = co.tenant_id AND s.status = 'active'
   WHERE co.campaign_id = p_campaign_id AND co.tenant_id = v_tenant
     AND (
       co.status = 'pending'
       OR (
         co.status NOT IN ('completed','cancelled','expired','transferred_out')
         AND coi.status IN ('pending','reserved','ready')
         AND NOT EXISTS (
           SELECT 1 FROM customer_order_audit_log al
            WHERE al.order_id = co.id
              AND al.entity_type = 'item' AND al.entity_id = coi.id
              AND al.field = 'unit_price'
              AND al.edit_reason IS DISTINCT FROM '開團「重新同步商品/價格」批次回填（待確認訂單）'
              AND al.edit_reason IS DISTINCT FROM '開團「重新同步商品/價格」批次回填（已確認未取貨訂單）'
         )
       )
     )
     -- 20260819000000：贈品列不回填價格
     AND NOT EXISTS (SELECT 1 FROM campaign_items gi
                      WHERE gi.id = coi.campaign_item_id AND gi.is_gift)
     AND NOT COALESCE(coi.is_gift, FALSE)
     AND rc.new_price > 0
     AND coi.unit_price IS DISTINCT FROM rc.new_price;

  -- 金額：母體＝待確認訂單的全部明細（照舊）＋ 其他未結束訂單裡還沒取走的品項
  SELECT
    COALESCE(SUM(coi.qty * coi.unit_price), 0),
    COALESCE(SUM(coi.qty * CASE
       WHEN coi.id = ANY (v_target_ids) THEN
         (SELECT pr.price FROM prices pr
           WHERE pr.tenant_id = v_tenant AND pr.sku_id = coi.sku_id
             AND pr.scope = 'retail' AND pr.effective_to IS NULL
           ORDER BY pr.effective_from DESC LIMIT 1)
       ELSE coi.unit_price
     END), 0)
    INTO v_amt_before, v_amt_after
    FROM customer_orders co
    JOIN customer_order_items coi ON coi.order_id = co.id
   WHERE co.campaign_id = p_campaign_id AND co.tenant_id = v_tenant
     AND (
       co.status = 'pending'
       OR (co.status NOT IN ('completed','cancelled','expired','transferred_out')
           AND coi.status IN ('pending','reserved','ready'))
     );

  v_result := jsonb_build_object(
    'dry_run',             p_dry_run,
    'campaign_id',         p_campaign_id,
    'campaign_no',         v_camp.campaign_no,
    'campaign_status',     v_camp.status,
    'name_before',         v_camp.name,
    'name_after',          COALESCE(v_prod_name, v_camp.name),
    'name_changed',        v_name_changed,
    -- 20261008010000：文案。改前／改後都回完整文案（新加的規格行常在後段，只給開頭會看不到）
    'description_changed', v_desc_changed,
    'description_before',  v_camp.description,
    'description_after',   CASE WHEN v_desc_changed THEN v_prod_desc ELSE v_camp.description END,
    'items',               COALESCE(v_items_json, '[]'::jsonb),
    'items_repriced',      v_items_repriced,
    'items_removed',       COALESCE(v_items_removed_json, '[]'::jsonb),
    'items_removed_count', v_items_removed_cnt,
    'skus_added',          v_skus_added,
    -- 20261211000000：pending_* 現在是「全部會被回填的」（待確認＋已確認未取貨），
    --   欄位名沿用（舊畫面靠 pending_order_lines > 0 判斷有沒有變更）；
    --   confirmed_* 是其中「已確認未取貨」那一部分；orders_scope 讓畫面知道是新版口徑。
    'pending_orders',      v_orders,
    'pending_order_lines', v_lines,
    'confirmed_orders',      v_conf_orders,
    'confirmed_order_lines', v_conf_lines,
    'orders_scope',          'unpicked',
    'amount_before',       v_amt_before,
    'amount_after',        v_amt_after
  );

  IF p_dry_run THEN
    RETURN v_result;
  END IF;

  -- ================= 實跑（單一交易，出錯全 rollback）=================

  IF v_name_changed THEN
    UPDATE group_buy_campaigns
       SET name = v_prod_name, updated_at = NOW()
     WHERE id = p_campaign_id AND tenant_id = v_tenant;
  END IF;

  -- 20261008010000：團文案←商品文案（只動這一團的 description）
  IF v_desc_changed THEN
    UPDATE group_buy_campaigns
       SET description = v_prod_desc, updated_at = NOW()
     WHERE id = p_campaign_id AND tenant_id = v_tenant;
  END IF;

  -- 移除 discontinued SKU 的 campaign_items（無訂單引用的才動）
  DELETE FROM campaign_items ci
   USING skus s
   WHERE ci.sku_id = s.id AND s.tenant_id = ci.tenant_id
     AND ci.campaign_id = p_campaign_id AND ci.tenant_id = v_tenant
     AND s.status = 'discontinued'
     AND NOT EXISTS (
       SELECT 1 FROM customer_order_items coi WHERE coi.campaign_item_id = ci.id
     );

  UPDATE campaign_items ci
     SET unit_price = (SELECT pr.price FROM prices pr
                         WHERE pr.tenant_id = v_tenant AND pr.sku_id = ci.sku_id
                           AND pr.scope = 'retail' AND pr.effective_to IS NULL
                         ORDER BY pr.effective_from DESC LIMIT 1),
         updated_at = NOW(),
         updated_by = v_op
    FROM skus s
   WHERE ci.sku_id = s.id AND s.tenant_id = ci.tenant_id
     AND ci.campaign_id = p_campaign_id AND ci.tenant_id = v_tenant
     AND s.status = 'active'
     -- 20260819000000：贈品維持 $0，不被同步蓋回零售價
     AND NOT COALESCE(ci.is_gift, FALSE)
     AND ci.unit_price IS DISTINCT FROM (SELECT pr.price FROM prices pr
           WHERE pr.tenant_id = v_tenant AND pr.sku_id = ci.sku_id
             AND pr.scope = 'retail' AND pr.effective_to IS NULL
           ORDER BY pr.effective_from DESC LIMIT 1);

  INSERT INTO campaign_items
    (tenant_id, campaign_id, sku_id, unit_price, sort_order, created_by, updated_by)
  SELECT v_tenant, p_campaign_id, s.id,
         (SELECT pr.price FROM prices pr
           WHERE pr.tenant_id = v_tenant AND pr.sku_id = s.id
             AND pr.scope = 'retail' AND pr.effective_to IS NULL
           ORDER BY pr.effective_from DESC LIMIT 1),
         999, v_op, v_op
    FROM skus s
   WHERE v_camp.product_id IS NOT NULL
     AND s.tenant_id  = v_tenant
     AND s.product_id = v_camp.product_id
     AND s.status     = 'active'
     AND NOT EXISTS (SELECT 1 FROM campaign_items ci
                      WHERE ci.campaign_id = p_campaign_id
                        AND ci.tenant_id = v_tenant AND ci.sku_id = s.id)
     AND COALESCE((SELECT pr.price FROM prices pr
                    WHERE pr.tenant_id = v_tenant AND pr.sku_id = s.id
                      AND pr.scope = 'retail' AND pr.effective_to IS NULL
                    ORDER BY pr.effective_from DESC LIMIT 1), 0) > 0
  ON CONFLICT (campaign_id, sku_id) DO NOTHING;

  -- 20261211000000：照預覽那份名單回填（v_target_ids），不再各自重寫一次母體條件
  INSERT INTO customer_order_audit_log
    (tenant_id, order_id, entity_type, entity_id, field,
     before_value, after_value, edit_reason, operator_id)
  SELECT co.tenant_id, co.id, 'item', coi.id, 'unit_price',
         to_jsonb(coi.unit_price),
         to_jsonb((SELECT pr.price FROM prices pr
                     WHERE pr.tenant_id = v_tenant AND pr.sku_id = coi.sku_id
                       AND pr.scope = 'retail' AND pr.effective_to IS NULL
                     ORDER BY pr.effective_from DESC LIMIT 1)),
         CASE WHEN co.status = 'pending'
              THEN '開團「重新同步商品/價格」批次回填（待確認訂單）'
              ELSE '開團「重新同步商品/價格」批次回填（已確認未取貨訂單）' END,
         COALESCE(v_op, co.updated_by, co.created_by, v_camp.created_by)
    FROM customer_orders co
    JOIN customer_order_items coi ON coi.order_id = co.id
   WHERE co.campaign_id = p_campaign_id AND co.tenant_id = v_tenant
     AND coi.id = ANY (v_target_ids)
     AND (co.status = 'pending' OR coi.status IN ('pending','reserved','ready'));

  UPDATE customer_order_items coi
     SET unit_price = (SELECT pr.price FROM prices pr
                         WHERE pr.tenant_id = v_tenant AND pr.sku_id = coi.sku_id
                           AND pr.scope = 'retail' AND pr.effective_to IS NULL
                         ORDER BY pr.effective_from DESC LIMIT 1),
         updated_at = NOW(),
         updated_by = v_op
    FROM customer_orders co
   WHERE coi.order_id = co.id
     AND co.campaign_id = p_campaign_id AND co.tenant_id = v_tenant
     AND coi.id = ANY (v_target_ids)
     AND (co.status = 'pending' OR coi.status IN ('pending','reserved','ready'));

  RETURN v_result || jsonb_build_object('applied', TRUE);
END;
$$;

GRANT EXECUTE ON FUNCTION
  public.rpc_resync_campaign_from_product(BIGINT, BOOLEAN, UUID) TO authenticated;

COMMENT ON FUNCTION public.rpc_resync_campaign_from_product(BIGINT, BOOLEAN, UUID) IS
  '開團重新同步：名稱←product、campaign_items 單價←現行零售價、補 active SKU、'
  '移除 discontinued SKU（無訂單引用者）、回填訂單明細並寫 customer_order_audit_log。'
  'draft/open 限定、僅管理員(owner/admin) 限定、active SKU 缺有效零售價則拒跑、p_dry_run 預設只預覽。'
  '20260819000000：贈品（campaign_items.is_gift / customer_order_items.is_gift）全程跳過'
  '——不重新定價、不回填訂單、缺零售價也不擋跑。'
  '20261008010000：團文案←商品文案（商品文案沒有字時不動團文案）；預覽回 description_changed / _before / _after（完整文案）。'
  '20261211000000：訂單回填從「只有待確認」擴大到「已確認但還沒取貨的品項」'
  '（已取貨／已結束的單不動、手動改過單價的品項不動）；預覽多回 confirmed_orders / confirmed_order_lines / orders_scope。';
