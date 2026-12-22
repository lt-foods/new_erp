-- ============================================================================
-- 20261222000000_branch_readonly_shared_catalog.sql
--
-- 共用商品資料、總倉的團：分店帳號（_is_branch_scoped_user() 為真）唯讀。
--
-- 做法：只加觸發器，不重建任何既有函式。寫入不管從哪支函式、哪個畫面進來，
-- 最後都要落到這幾張表，所以守在表上。
--
--   A. products / skus / sku_packs / prices / barcodes / brands / categories /
--      sku_suppliers：分店帳號不能新增、修改、刪除。
--   B. group_buy_campaigns：分店帳號只能寫自己店的自開團（UPDATE 同時看改前、改後）。
--   C. campaign_items：跟著所屬的團走，規則同 B。
--
-- 分店日常會寫到總倉團的兩種情況，照樣放行（都只放行「新增」）：
--   1. 系統用的內部團 campaign_no = '__INTERNAL_RESTOCK__'
--      （_restock_sentinel_campaign / _restock_sentinel_campaign_item，20260612000020）。
--      收貨多給、補貨申請、現貨直配、現場銷售、互助認領都掛在它底下，
--      第一次用到時由當下的使用者建立。(tenant_id, campaign_no) 是唯一鍵；
--      自開團不准取用這個編號，所以不會認錯。
--   2. 代客下單時挑「同商品、還沒進這團」的規格，畫面會先把那個規格補進團裡
--      （OrderEntryView → rpc_upsert_campaign_item，選項來自 rpc_search_skus_for_campaign）。
--      只放行跟那份選項同樣條件的列：團是開團中／已收單、商品已在團裡、商品與規格都上架、
--      單價等於現行零售價、不帶上限、不是贈品。
--
-- 不受影響：總部各角色、沒有顯式角色的舊帳號、排程（沒有登入身分）、雲端函式（service_role）。
--
-- 觸發器名稱用 trg_00_ 開頭：同表 BEFORE 觸發器照名稱排序，讓它先跑，
-- 使用者看到的是這裡的中文訊息。不影響 rpc_delete_product 等「指名停用」別的觸發器的函式。
-- 用逐列（FOR EACH ROW）而不是逐句：沒有動到任何一列的 UPDATE 不該報錯。
--
-- 可重複執行。退回：
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.products;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.skus;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.sku_packs;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.prices;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.barcodes;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.brands;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.categories;
--   DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.sku_suppliers;
--   DROP TRIGGER IF EXISTS trg_00_branch_own_campaign ON public.group_buy_campaigns;
--   DROP TRIGGER IF EXISTS trg_00_branch_own_campaign ON public.campaign_items;
--   DROP FUNCTION IF EXISTS public._trg_branch_readonly_catalog();
--   DROP FUNCTION IF EXISTS public._trg_branch_own_campaign();
--   DROP FUNCTION IF EXISTS public._trg_branch_own_campaign_item();
--   DROP FUNCTION IF EXISTS public._branch_campaign_writable(BIGINT, TEXT);
-- ============================================================================

BEGIN;

-- 加觸發器要短暫鎖表；5 秒拿不到就整份放棄，不要卡住正在用的人
SET LOCAL lock_timeout = '5s';

-- ----------------------------------------------------------------------------
-- 0. 開頭檢查：依賴的函式、表、欄位都要在，缺一個就整份不套
-- ----------------------------------------------------------------------------
DO $check$
DECLARE
  v_missing TEXT[] := '{}';
  v_name    TEXT;
BEGIN
  FOREACH v_name IN ARRAY ARRAY[
    'public._is_branch_scoped_user()', 'public._jwt_store_ids()'
  ] LOOP
    IF to_regprocedure(v_name) IS NULL THEN
      v_missing := v_missing || v_name;
    END IF;
  END LOOP;

  FOREACH v_name IN ARRAY ARRAY[
    'products', 'skus', 'sku_packs', 'prices', 'barcodes', 'brands', 'categories',
    'sku_suppliers', 'group_buy_campaigns', 'campaign_items'
  ] LOOP
    IF to_regclass('public.' || v_name) IS NULL THEN
      v_missing := v_missing || v_name;
    END IF;
  END LOOP;

  FOR v_name IN
    SELECT t.tab || '.' || t.col
      FROM (VALUES ('group_buy_campaigns', 'owner_store_id'),
                   ('group_buy_campaigns', 'campaign_no'),
                   ('campaign_items', 'is_gift'),
                   ('campaign_items', 'cap_qty')) AS t(tab, col)
     WHERE NOT EXISTS (
       SELECT 1 FROM information_schema.columns c
        WHERE c.table_schema = 'public' AND c.table_name = t.tab AND c.column_name = t.col)
  LOOP
    v_missing := v_missing || v_name;
  END LOOP;

  IF array_length(v_missing, 1) IS NOT NULL THEN
    RAISE EXCEPTION '缺少必要的函式／表／欄位，沒有套用：%', array_to_string(v_missing, '、');
  END IF;
END
$check$;

-- ----------------------------------------------------------------------------
-- A. 共用商品資料
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._trg_branch_readonly_catalog()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF public._is_branch_scoped_user() THEN
    RAISE EXCEPTION '這是全部店共用的商品資料，只有總倉可以修改';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public._trg_branch_readonly_catalog() IS
  '共用商品資料的觸發器：分店帳號（_is_branch_scoped_user）不能新增／修改／刪除。';

-- ----------------------------------------------------------------------------
-- B. 團
-- ----------------------------------------------------------------------------

-- 這個分店帳號能不能改這個團：是自己店的自開團，而且沒有取用系統內部團的編號
CREATE OR REPLACE FUNCTION public._branch_campaign_writable(
  p_owner_store_id BIGINT,
  p_campaign_no    TEXT
) RETURNS BOOLEAN
LANGUAGE sql STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(p_owner_store_id = ANY (public._jwt_store_ids()), FALSE)
     AND p_campaign_no IS DISTINCT FROM '__INTERNAL_RESTOCK__';
$$;

COMMENT ON FUNCTION public._branch_campaign_writable(BIGINT, TEXT) IS
  '團是不是目前登入者自己店的自開團（系統內部團不算）。給分店唯讀觸發器用。';

CREATE OR REPLACE FUNCTION public._trg_branch_own_campaign()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ok BOOLEAN := TRUE;
BEGIN
  IF public._is_branch_scoped_user() THEN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
      v_ok := public._branch_campaign_writable(OLD.owner_store_id, OLD.campaign_no);
    END IF;
    IF v_ok AND TG_OP IN ('INSERT', 'UPDATE') THEN
      v_ok := public._branch_campaign_writable(NEW.owner_store_id, NEW.campaign_no)
           -- 系統內部團：第一次用到時由當下的使用者建立
           OR (TG_OP = 'INSERT'
               AND NEW.owner_store_id IS NULL
               AND NEW.campaign_no = '__INTERNAL_RESTOCK__');
    END IF;
    IF NOT v_ok THEN
      RAISE EXCEPTION '店家只能修改自己店開的團，總倉和其他店的團不能改';
    END IF;
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public._trg_branch_own_campaign() IS
  '團的觸發器：分店帳號只能寫自己店的自開團；系統內部團只放行第一次建立。';

-- ----------------------------------------------------------------------------
-- C. 團裡的品項
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._trg_branch_own_campaign_item()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_c  RECORD;
  v_ok BOOLEAN := TRUE;
BEGIN
  IF public._is_branch_scoped_user() THEN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
      SELECT gc.owner_store_id, gc.campaign_no INTO v_c
        FROM group_buy_campaigns gc WHERE gc.id = OLD.campaign_id;
      IF FOUND THEN
        v_ok := public._branch_campaign_writable(v_c.owner_store_id, v_c.campaign_no);
      ELSE
        -- 找不到團只會發生在「刪團連帶刪品項」：團那一列已經先過了 B 的檢查
        v_ok := (TG_OP = 'DELETE');
      END IF;
    END IF;

    IF v_ok AND TG_OP IN ('INSERT', 'UPDATE') THEN
      SELECT gc.owner_store_id, gc.campaign_no, gc.status INTO v_c
        FROM group_buy_campaigns gc
       WHERE gc.id = NEW.campaign_id AND gc.tenant_id = NEW.tenant_id;
      v_ok := FOUND
          AND public._branch_campaign_writable(v_c.owner_store_id, v_c.campaign_no);

      IF NOT v_ok AND TG_OP = 'INSERT' AND v_c.owner_store_id IS NULL THEN
        IF v_c.campaign_no = '__INTERNAL_RESTOCK__' THEN
          v_ok := TRUE;
        ELSIF v_c.status IN ('open', 'closed')
          AND NEW.cap_qty IS NULL
          AND NOT COALESCE(NEW.is_gift, FALSE)
          AND NEW.unit_price > 0
        THEN
          -- 代客下單補同商品規格：條件與 rpc_search_skus_for_campaign 的
          -- siblings 那段一致（20260622000030），改那邊記得改這邊
          v_ok := EXISTS (
            SELECT 1
              FROM skus s
              JOIN products p ON p.id = s.product_id
             WHERE s.id = NEW.sku_id
               AND s.tenant_id = NEW.tenant_id
               AND s.status = 'active'
               AND p.status = 'active'
               AND EXISTS (
                 SELECT 1
                   FROM campaign_items ci
                   JOIN skus s2 ON s2.id = ci.sku_id
                  WHERE ci.campaign_id = NEW.campaign_id
                    AND ci.tenant_id   = NEW.tenant_id
                    AND s2.product_id  = s.product_id)
               AND NEW.unit_price = (
                 SELECT pr.price
                   FROM prices pr
                  WHERE pr.tenant_id = NEW.tenant_id
                    AND pr.sku_id = s.id
                    AND pr.scope = 'retail'
                    AND pr.effective_to IS NULL
                  ORDER BY pr.effective_from DESC
                  LIMIT 1)
          );
        END IF;
      END IF;
    END IF;

    IF NOT v_ok THEN
      RAISE EXCEPTION '店家只能修改自己店開的團，總倉和其他店的團不能改';
    END IF;
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public._trg_branch_own_campaign_item() IS
  '團品項的觸發器：分店帳號只能寫自己店自開團的品項；'
  '另放行系統內部團新增品項、代客下單補同商品規格（單價＝現行零售價）。';

-- 只給觸發器用，不開給前端直接呼叫
REVOKE ALL ON FUNCTION public._trg_branch_readonly_catalog()          FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._trg_branch_own_campaign()              FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._trg_branch_own_campaign_item()         FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._branch_campaign_writable(BIGINT, TEXT) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- D. 掛上觸發器
-- ----------------------------------------------------------------------------
DO $attach$
DECLARE
  v_t TEXT;
BEGIN
  FOREACH v_t IN ARRAY ARRAY[
    'products', 'skus', 'sku_packs', 'prices', 'barcodes', 'brands', 'categories', 'sku_suppliers'
  ] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS trg_00_branch_readonly ON public.%I', v_t);
    EXECUTE format(
      'CREATE TRIGGER trg_00_branch_readonly BEFORE INSERT OR UPDATE OR DELETE ON public.%I '
      'FOR EACH ROW EXECUTE FUNCTION public._trg_branch_readonly_catalog()', v_t);
  END LOOP;
END
$attach$;

DROP TRIGGER IF EXISTS trg_00_branch_own_campaign ON public.group_buy_campaigns;
CREATE TRIGGER trg_00_branch_own_campaign
  BEFORE INSERT OR UPDATE OR DELETE ON public.group_buy_campaigns
  FOR EACH ROW EXECUTE FUNCTION public._trg_branch_own_campaign();

DROP TRIGGER IF EXISTS trg_00_branch_own_campaign ON public.campaign_items;
CREATE TRIGGER trg_00_branch_own_campaign
  BEFORE INSERT OR UPDATE OR DELETE ON public.campaign_items
  FOR EACH ROW EXECUTE FUNCTION public._trg_branch_own_campaign_item();

COMMIT;
