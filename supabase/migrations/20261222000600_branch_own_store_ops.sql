-- ============================================================================
-- 分店帳號的寫入範圍：收貨、庫存、訂單、轉單、互助、撤銷取貨
-- ============================================================================
-- 對象：public._is_branch_scoped_user() 為真的帳號（20260831000000；店長／店員、
--   stores 非空且不含「總倉」）。其他身分（總部各角色、空角色、排程、service_role、
--   客人商城、漂漂館上架）行為不變。
--
-- 做法：資料表上的觸發器。⛔ 不重建任何既有函式 —— SECURITY DEFINER 函式與 RLS
--   直寫都會經過同一道。「自己店」＝ _jwt_store_ids() / _jwt_store_location_ids()，
--   一人管多店的每一家都算。
--
-- 放行依據只用「資料本身」，不看呼叫端可以自己填的值（來源類型、操作者、備註、店別）：
--   * 資料歸屬：訂單的取貨店、調撥的出貨地／收貨地、貼文的釋出店、開團的店。
--   * 欄位實際變化：哪些欄位動了、狀態從什麼變成什麼。
--   * 同一筆交易裡的上層單據：以 created_at / updated_at = NOW() 判定
--     （NOW() 是交易開始時間，同一筆交易內每一列都相同）。
--
-- | 表                        | 自己店 | 不是自己店時，只放行                              |
-- |---------------------------|--------|---------------------------------------------------|
-- | stock_movements           | 可     | 同交易建立／取消的調撥帶出來的那一邊；取消收貨時  |
-- |                           |        | 撤回同一張單的短收沖回                            |
-- | stock_balances            | 可     | 同交易有對應的 stock_movements                    |
-- | transfers                 | 收貨地＝自己店才能收／取消收／拒收；出貨地＝自己店才能開單 |
-- |                           |        | 認領互助、會員搬店、互助取消／退回／拒收的連帶單  |
-- | transfer_items            | 收貨地＝自己店 | 同交易剛建立的調撥；自己店開的草稿        |
-- | customer_orders、_items   | 可     | 自己店轉出去的那張；自己店轉入單取消時還原來源單；|
-- |                           |        | 認領貼文；會員搬店；合併會員；自己店開的團；收貨  |
-- |                           |        | 推進掛在這張調撥上的單；儲值金付款／沖銷的回寫；  |
-- |                           |        | 代客下單（只能新增，見下）                        |
-- | mutual_aid_board          | 可     | 認領／提供時扣數量、取消／退回時加回數量          |
-- | inventory_deduction_notes | 可     | 訂單取消時自動釋放                                |
--
-- 代客下單：店家之間會互相幫對方的客人下單。單子的取貨店＝會員現在的取貨店
--   （members.home_store_id）時，只放行 rpc_create_customer_orders 會做的「往上加」：
--     * 新增一般單（待確認、沒有付款／折扣／運費、不是轉入單、不掛互助）；
--     * 加品項（單價＝該團品項現價、待處理、沒有折扣／贈品）、把既有品項的數量加大；
--     * LINE 記事本留言加單：剛新增的品項來源從 manual 標成 line_bot；
--     * 單頭只動暱稱；已取貨完成的單被加了品項時重開（同一筆交易真的有加才算）。
--   減量、刪除、改價、改狀態、取消、撤銷取貨照擋。店家自己的內部會員不算客人，
--   內部叫貨、抵減單、現貨配單維持只限自己店。
--   ⚠ rpc_create_customer_orders、_reopen_order_if_completed、rpc_line_note_apply_comment
--     之後多寫欄位時，這裡要一起改。
--
-- ⚠ 四個延後到交易結尾才檢查的觸發器（stock_movements、stock_balances、customer_orders、
--   transfers）：有些流程是「先動庫存／訂單，最後才寫單據」，當下看不到憑據。
--   不成立時整筆交易一起退回，不會只做一半。WHEN 先篩過，只有分店帳號動到
--   不是自己店的列才會排進去檢查，總部大量派貨不會多排。
--   反過來：之後的函式若在分店身分下「先改這幾張表、同一筆交易再 ALTER TABLE 這幾張表」
--   會失敗（還有待檢查的事件）。
-- ⚠ 整批收貨／分配出貨的 *_batch 函式用 EXCEPTION WHEN OTHERS 逐張包住：收貨類的檢查
--   都做成當下就擋（BEFORE），那一張整張退回並列進 failed，不影響同批其他張。
-- ⚠ 以後新增「店家動作會連帶寫到別家店」的函式，要在這裡補對應的放行。
--
-- 需要先有：20260831000000、20261222000200。可重複執行。
-- Rollback：scripts/branch-own-store-scope/rollback.sql
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
  IF to_regprocedure('public._is_branch_scoped_user()') IS NULL
     OR to_regprocedure('public._jwt_store_ids()') IS NULL
     OR to_regprocedure('public._jwt_store_location_ids()') IS NULL
     OR to_regprocedure('public._finance_scope_transfer_delete()') IS NULL THEN
    RAISE EXCEPTION '請先套用 20261222000200_branch_finance_scope.sql';
  END IF;
END $$;

-- ----------------------------------------------------------------------------
-- 0. 共用
-- ----------------------------------------------------------------------------
-- 分店帳號、而且這個地點不是自己店（給延後觸發器的 WHEN 用；以寫入者身分執行，
-- 所以要開放執行權限。只回答「呼叫者自己」的問題，沒有外洩）
CREATE OR REPLACE FUNCTION public._store_scope_other_location(p_location_id BIGINT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN public._is_branch_scoped_user()
              THEN COALESCE(p_location_id <> ALL (public._jwt_store_location_ids()), TRUE)
              ELSE FALSE END;
$$;

CREATE OR REPLACE FUNCTION public._store_scope_other_store(p_store_id BIGINT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN public._is_branch_scoped_user()
              THEN COALESCE(p_store_id <> ALL (public._jwt_store_ids()), TRUE)
              ELSE FALSE END;
$$;
REVOKE ALL ON FUNCTION public._store_scope_other_location(BIGINT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public._store_scope_other_store(BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public._store_scope_other_location(BIGINT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public._store_scope_other_store(BIGINT) TO anon, authenticated, service_role;

-- 除了指定欄位（與 updated_*）以外都沒動
CREATE OR REPLACE FUNCTION public._store_scope_only(p_old JSONB, p_new JSONB, p_cols TEXT[])
RETURNS BOOLEAN
LANGUAGE sql IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT (p_new - p_cols - ARRAY['updated_at', 'updated_by'])
         IS NOT DISTINCT FROM (p_old - p_cols - ARRAY['updated_at', 'updated_by']);
$$;

-- 這張單是不是從我的店轉出去的
CREATE OR REPLACE FUNCTION public._store_scope_from_mine(p_order_id BIGINT, p_from_order_id BIGINT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM customer_orders s
     WHERE s.id = p_from_order_id
       AND s.pickup_store_id = ANY (public._jwt_store_ids()))
  OR EXISTS (
    SELECT 1 FROM customer_order_transfer_links l
      JOIN customer_orders s ON s.id = l.source_order_id
     WHERE l.dest_order_id = p_order_id
       AND s.pickup_store_id = ANY (public._jwt_store_ids()));
$$;

-- 這張單所屬的團是不是我的店開的
CREATE OR REPLACE FUNCTION public._store_scope_my_campaign(p_campaign_id BIGINT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM group_buy_campaigns g
     WHERE g.id = p_campaign_id
       AND g.owner_store_id = ANY (public._jwt_store_ids()));
$$;

-- 代客下單可以加的單：一般單、還有效，而且取貨店就是這位客人現在的取貨店
CREATE OR REPLACE FUNCTION public._store_scope_proxy_order(p_order customer_orders)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p_order.order_kind = 'normal'
     AND p_order.status NOT IN ('cancelled', 'expired', 'transferred_out')
     AND p_order.transferred_from_order_id IS NULL
     AND p_order.aid_board_id IS NULL
     AND EXISTS (SELECT 1 FROM members m
                  WHERE m.id = p_order.member_id AND m.tenant_id = p_order.tenant_id
                    AND m.home_store_id = p_order.pickup_store_id
                    AND m.member_type <> 'store_internal');
$$;
REVOKE ALL ON FUNCTION public._store_scope_only(JSONB, JSONB, TEXT[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_from_mine(BIGINT, BIGINT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_my_campaign(BIGINT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_proxy_order(customer_orders) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 1. 庫存異動（延後檢查；只有動到不是自己店的地點才會進來）
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_stock_movement()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_t       transfers%ROWTYPE;
  v_moved   NUMERIC;
  v_on_doc  NUMERIC;
BEGIN
  IF NEW.source_doc_type = 'transfer' THEN
    SELECT * INTO v_t FROM transfers WHERE id = NEW.source_doc_id;
  END IF;

  -- 取消收貨：撤回「同一張調撥」先前的短收沖回
  IF v_t.id IS NOT NULL
     AND NEW.reverses IS NOT NULL
     AND v_t.updated_at = NOW()
     AND v_t.status = 'shipped'
     AND v_t.dest_location = ANY (public._jwt_store_location_ids())
     AND EXISTS (SELECT 1 FROM stock_movements o
                  WHERE o.id = NEW.reverses
                    AND o.source_doc_type = 'transfer'
                    AND o.source_doc_id = v_t.id
                    AND o.location_id = NEW.location_id
                    AND o.sku_id = NEW.sku_id
                    AND o.quantity = -NEW.quantity) THEN
    RETURN NULL;
  END IF;

  -- 這張調撥是同一筆交易裡剛建立或剛取消的（單據本身由 transfers 的觸發器把關），
  -- 而且數量不超過單據
  IF v_t.id IS NOT NULL AND NEW.reverses IS NULL
     AND ((v_t.created_at = NOW()
           AND ((NEW.location_id = v_t.source_location AND NEW.quantity < 0)
             OR (NEW.location_id = v_t.dest_location AND NEW.quantity > 0
                 AND v_t.status = 'received')))
       OR (v_t.updated_at = NOW() AND v_t.status = 'cancelled'
           AND NEW.location_id = v_t.source_location AND NEW.quantity > 0)) THEN
    SELECT COALESCE(SUM(ABS(m.quantity)), 0) INTO v_moved
      FROM stock_movements m
     WHERE m.source_doc_type = 'transfer'
       AND m.source_doc_id = v_t.id
       AND m.location_id = NEW.location_id
       AND m.sku_id = NEW.sku_id
       AND SIGN(m.quantity) = SIGN(NEW.quantity)
       AND m.reverses IS NULL
       AND m.created_at = NOW();
    SELECT COALESCE(SUM(ti.qty_shipped), 0) INTO v_on_doc
      FROM transfer_items ti
     WHERE ti.transfer_id = v_t.id AND ti.sku_id = NEW.sku_id;
    IF v_moved <= v_on_doc THEN
      RETURN NULL;
    END IF;
  END IF;

  RAISE EXCEPTION '分店帳號只能異動自己店的庫存，別家店或總倉的庫存請聯絡總部處理';
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. 庫存餘額（延後檢查）：別的地點一定要有同一筆交易的庫存異動對應
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_stock_balance()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_r stock_balances%ROWTYPE;
BEGIN
  IF TG_OP = 'DELETE' THEN v_r := OLD; ELSE v_r := NEW; END IF;
  IF TG_OP <> 'DELETE'
     AND EXISTS (SELECT 1 FROM stock_movements m
                  WHERE m.tenant_id = v_r.tenant_id
                    AND m.location_id = v_r.location_id
                    AND m.sku_id = v_r.sku_id
                    AND m.created_at = NOW()) THEN
    RETURN NULL;
  END IF;
  RAISE EXCEPTION '分店帳號只能異動自己店的庫存，別家店或總倉的庫存請聯絡總部處理';
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. 調撥單
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_transfer()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_loc   BIGINT[];
  v_o     customer_orders%ROWTYPE;
  v_oid   BIGINT;
  v_ok    BOOLEAN := FALSE;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN NEW;
  END IF;
  v_loc := public._jwt_store_location_ids();

  IF TG_OP = 'INSERT' THEN
    -- 從自己店出貨：退貨回總倉、空中轉、互助退回
    IF NEW.source_location = ANY (v_loc) THEN
      RETURN NEW;
    END IF;

    IF NEW.customer_order_id IS NOT NULL THEN
      SELECT * INTO v_o FROM customer_orders WHERE id = NEW.customer_order_id;
      v_ok := v_o.id IS NOT NULL
        AND EXISTS (SELECT 1 FROM stores s
                     WHERE s.id = v_o.pickup_store_id AND s.location_id = NEW.dest_location)
        AND (
          -- 認領：訂單是同一筆交易剛轉進來的，貨從來源單那家店出
          (v_o.created_at = NOW()
           AND EXISTS (SELECT 1 FROM customer_orders src JOIN stores s ON s.id = src.pickup_store_id
                        WHERE src.id = v_o.transferred_from_order_id
                          AND s.location_id = NEW.source_location))
          -- 會員搬店：既有訂單同一筆交易剛換了取貨店（由訂單的觸發器把關）
          OR (v_o.created_at < NOW() AND v_o.updated_at = NOW() AND NEW.is_air_transfer)
          -- 經總倉的互助單，第二段（總倉→接收店）先開成草稿；來源單要是自己店的
          OR (NEW.status = 'draft' AND NEW.transfer_type = 'hq_to_store'
              AND public._store_scope_from_mine(v_o.id, v_o.transferred_from_order_id)));
    ELSIF NEW.status = 'received' AND NEW.transfer_type = 'store_to_store'
          AND NEW.dest_location = ANY (v_loc) THEN
      v_ok := TRUE;   -- 互助退回、由轉出店按：憑據最後才寫，交易結尾再查（_store_scope_transfer_late）
    ELSE
      -- 拒收第二段時，把貨退回原轉出店的那一張
      v_ok := EXISTS (
        SELECT 1 FROM transfers l2 JOIN transfers l1 ON l1.next_transfer_id = l2.id
         WHERE l2.source_location = NEW.source_location
           AND l2.dest_location = ANY (v_loc)
           AND l2.status = 'cancelled' AND l2.updated_at = NOW()
           AND l1.status = 'received'
           AND l1.source_location = NEW.dest_location);
    END IF;
    IF NOT v_ok THEN
      RAISE EXCEPTION '分店帳號只能從自己店出貨，這張調撥單的出貨地不是你的店';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.source_location IS DISTINCT FROM OLD.source_location
     OR NEW.dest_location IS DISTINCT FROM OLD.dest_location
     OR NEW.transfer_type IS DISTINCT FROM OLD.transfer_type
     OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
     OR NEW.customer_order_id IS DISTINCT FROM OLD.customer_order_id THEN
    RAISE EXCEPTION '分店帳號不能更改調撥單的出貨地或收貨地，請聯絡總部處理';
  END IF;

  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    IF OLD.source_location = ANY (v_loc) OR OLD.dest_location = ANY (v_loc) THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION '這張調撥單不是你店裡的，分店帳號不能更改';
  END IF;

  -- 收貨、取消收貨
  IF (OLD.status = 'shipped' AND NEW.status = 'received')
     OR (OLD.status = 'received' AND NEW.status = 'shipped') THEN
    IF OLD.dest_location = ANY (v_loc) THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION '這張調撥單的收貨地不是你的店，分店帳號只能收自己店的貨';
  END IF;

  IF NEW.status = 'cancelled' AND OLD.status IN ('received', 'closed') THEN
    -- 取消收貨時，連帶作廢同一張調撥的短收沖帳單
    IF EXISTS (SELECT 1 FROM transfer_items ti JOIN transfers p ON p.id = ti.transfer_id
                WHERE ti.shortage_return_transfer_id = OLD.id
                  AND p.dest_location = ANY (v_loc)
                  AND p.status = 'shipped' AND p.updated_at = NOW()) THEN
      RETURN NEW;
    END IF;
  ELSIF NEW.status = 'cancelled' AND OLD.status IN ('draft', 'confirmed', 'shipped') THEN
    -- 退回（拒收）：收貨地是自己店
    IF OLD.dest_location = ANY (v_loc) THEN
      RETURN NEW;
    END IF;
    -- 取消互助單：轉出店、接收店都可以；退貨回總倉的單不在此列（由總倉決定收或退）
    IF OLD.transfer_type <> 'return_to_hq' THEN
      v_oid := COALESCE(OLD.customer_order_id,
                        (SELECT n.customer_order_id FROM transfers n WHERE n.id = OLD.next_transfer_id));
      SELECT * INTO v_o FROM customer_orders WHERE id = v_oid;
      IF v_o.id IS NOT NULL
         AND (v_o.pickup_store_id = ANY (public._jwt_store_ids())
              OR public._store_scope_from_mine(v_o.id, v_o.transferred_from_order_id))
         -- 前一段已經收進總倉的，要由收貨店拒收或總倉處理
         AND NOT EXISTS (SELECT 1 FROM transfers p
                          WHERE p.next_transfer_id = OLD.id AND p.status = 'received') THEN
        RETURN NEW;
      END IF;
    END IF;
  END IF;

  RAISE EXCEPTION '分店帳號不能這樣處理這張調撥單，請聯絡總部處理';
END;
$$;

-- 互助退回由轉出店按的那一張：交易結尾確認原收貨單接到這一張、而且訂單真的取消了
CREATE OR REPLACE FUNCTION public._store_scope_transfer_late()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM transfers p JOIN customer_orders o ON o.id = p.customer_order_id
     WHERE p.next_transfer_id = NEW.id
       AND p.status = 'received'
       AND p.dest_location = NEW.source_location
       AND o.status = 'cancelled' AND o.cancelled_at = NOW()
       AND public._store_scope_from_mine(o.id, o.transferred_from_order_id)) THEN
    RETURN NULL;
  END IF;
  RAISE EXCEPTION '分店帳號只能從自己店出貨，這張調撥單的出貨地不是你的店';
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. 調撥明細：收貨數量、損耗、短收標記都跟著收貨地走
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_transfer_item()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_t transfers%ROWTYPE;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.transfer_id IS DISTINCT FROM OLD.transfer_id THEN
    RAISE EXCEPTION '分店帳號不能把調撥明細搬到別張單';
  END IF;
  SELECT * INTO v_t FROM transfers
   WHERE id = CASE WHEN TG_OP = 'DELETE' THEN OLD.transfer_id ELSE NEW.transfer_id END;
  IF v_t.id IS NULL                -- 整張刪除時連帶刪明細（單頭已經把關過）
     OR v_t.created_at = NOW()     -- 同一筆交易剛開的單
     OR (v_t.status = 'draft' AND v_t.source_location = ANY (public._jwt_store_location_ids()))
     OR v_t.dest_location = ANY (public._jwt_store_location_ids()) THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  RAISE EXCEPTION '這張調撥單的收貨地不是你的店，分店帳號只能處理自己店收的貨';
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. 訂單
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_order()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_my    BIGINT[];
  v_row   customer_orders%ROWTYPE;
  v_o     JSONB;
  v_n     JSONB;
  v_name  TEXT;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  v_my := public._jwt_store_ids();

  IF TG_OP = 'INSERT' THEN
    IF NEW.transferred_from_order_id IS NOT NULL
       AND NOT public._store_scope_from_mine(NULL, NEW.transferred_from_order_id) THEN
      -- 來源單不是自己店的：只有認領對方貼在互助板上的那一張，轉進自己店
      IF NEW.pickup_store_id = ANY (v_my)
         AND EXISTS (
           SELECT 1 FROM mutual_aid_board b
             JOIN customer_orders src ON src.id = NEW.transferred_from_order_id
            WHERE b.id = NEW.aid_board_id
              AND b.post_type = 'offer' AND b.status = 'active'
              AND b.offering_store_id = src.pickup_store_id
              AND (b.source_customer_order_id = src.id
                   OR (b.source_customer_order_id IS NULL AND src.created_at = NOW()))) THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION '只能把自己店的訂單轉出去；要別家店的貨請到互助交流板認領';
    END IF;
    IF NEW.pickup_store_id = ANY (v_my)
       OR NEW.transferred_from_order_id IS NOT NULL
       OR public._store_scope_my_campaign(NEW.campaign_id)
       OR NEW.order_kind = 'restock' THEN   -- 認領手動貼文的載體單：交易結尾再查
      RETURN NEW;
    END IF;
    -- 代客下單：開到客人自己的取貨店，而且是還沒處理、沒有金額的新單
    IF public._store_scope_proxy_order(NEW)
       AND NEW.status = 'pending' AND NEW.notes IS NULL
       AND NEW.transferred_to_order_id IS NULL
       AND NOT NEW.is_air_transfer
       AND NEW.payment_status = 'unpaid' AND NEW.payment_method IS NULL
       AND NEW.wallet_paid_amount = 0 AND NEW.remit_amount = 0 AND NEW.remit_at IS NULL
       AND NEW.discount_amount = 0 AND NEW.discount_percent = 0 AND NEW.shipping_fee = 0
       AND COALESCE(NEW.paid_at, NEW.confirmed_at, NEW.shipping_at, NEW.ready_at,
                    NEW.completed_at, NEW.cancelled_at) IS NULL THEN
      RETURN NEW;
    END IF;
    SELECT name INTO v_name FROM stores WHERE id = NEW.pickup_store_id;
    RAISE EXCEPTION '取貨店是「%」，分店帳號只能新增自己店取貨的訂單；幫別家店的客人下單，取貨店要跟會員資料的取貨店相同',
      COALESCE(v_name, '未設定');
  END IF;

  v_row := OLD;
  IF TG_OP = 'DELETE' THEN
    IF OLD.pickup_store_id = ANY (v_my) OR public._store_scope_my_campaign(OLD.campaign_id) THEN
      RETURN OLD;
    END IF;
  ELSE
    IF NEW.transferred_from_order_id IS DISTINCT FROM OLD.transferred_from_order_id
       AND NEW.transferred_from_order_id IS NOT NULL THEN
      RAISE EXCEPTION '分店帳號不能更改轉單的來源';
    END IF;
    IF (OLD.pickup_store_id = ANY (v_my) AND NEW.pickup_store_id = ANY (v_my))
       OR public._store_scope_my_campaign(OLD.campaign_id) THEN
      RETURN NEW;
    END IF;
    v_o := to_jsonb(OLD); v_n := to_jsonb(NEW);

    -- 會員搬店（改取貨店）、會員合併（改會員）：憑據最後才寫，交易結尾再查
    IF NEW.pickup_store_id IS DISTINCT FROM OLD.pickup_store_id THEN
      IF public._store_scope_only(v_o, v_n, ARRAY['pickup_store_id', 'notes']) THEN
        RETURN NEW;
      END IF;
      IF OLD.pickup_store_id = ANY (v_my) THEN
        RAISE EXCEPTION '訂單 % 不能直接改到別家店取貨；客人換店請用會員資料的「改取貨店」', OLD.order_no;
      END IF;
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['member_id']) THEN
      RETURN NEW;

    -- 代客加單：單頭只動暱稱
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['nickname_snapshot'])
          AND public._store_scope_proxy_order(OLD) THEN
      RETURN NEW;

    -- 代客加單加到已取貨完成的單：重開（_reopen_order_if_completed），同一筆交易真的有加才算
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['status', 'completed_at', 'notes'])
          AND OLD.status = 'completed'
          AND NEW.status IN ('partially_completed', 'ready', 'shipping')
          AND NEW.completed_at IS NULL
          AND starts_with(NEW.notes, COALESCE(OLD.notes, ''))
          AND public._store_scope_proxy_order(OLD)
          AND EXISTS (SELECT 1 FROM customer_order_items i
                       WHERE i.order_id = OLD.id AND i.updated_at = NOW()) THEN
      RETURN NEW;

    -- 自己店轉出去的那張：確認、出貨、取消／退回
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['status', 'confirmed_at', 'shipping_at', 'ready_at', 'cancelled_at'])
          AND public._store_scope_from_mine(OLD.id, OLD.transferred_from_order_id)
          AND ((OLD.status = 'pending' AND NEW.status = 'confirmed')
            OR (OLD.status IN ('pending', 'confirmed', 'shipping', 'ready') AND NEW.status = 'cancelled')
            OR (OLD.status IN ('pending', 'confirmed') AND NEW.status = 'shipping'
                AND EXISTS (SELECT 1 FROM transfers t
                             WHERE t.customer_order_id = OLD.id AND t.created_at = NOW()))) THEN
      RETURN NEW;

    -- 自己店的轉入單同一筆交易取消了：還原來源單
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['status', 'transferred_to_order_id', 'ready_at', 'notes'])
          AND (NEW.status = OLD.status
            OR (OLD.status = 'transferred_out' AND NEW.status = 'confirmed')
            OR (OLD.status = 'confirmed' AND NEW.status = 'ready'))
          AND EXISTS (SELECT 1 FROM customer_orders d
                       WHERE d.transferred_from_order_id = OLD.id
                         AND d.pickup_store_id = ANY (v_my)
                         AND d.status = 'cancelled' AND d.cancelled_at = NOW()) THEN
      RETURN NEW;

    -- 自己店剛認領走：來源單標記轉出
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['status', 'transferred_to_order_id', 'notes', 'completed_at'])
          AND (NEW.status = OLD.status OR NEW.status IN ('transferred_out', 'completed'))
          AND EXISTS (SELECT 1 FROM customer_orders d
                       WHERE d.transferred_from_order_id = OLD.id
                         AND d.pickup_store_id = ANY (v_my)
                         AND d.aid_board_id IS NOT NULL
                         AND d.created_at = NOW()
                         AND (NEW.transferred_to_order_id IS NOT DISTINCT FROM OLD.transferred_to_order_id
                              OR NEW.transferred_to_order_id = d.id)) THEN
      RETURN NEW;

    -- 會員搬店，貨改走空中轉
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['status', 'shipping_at'])
          AND NEW.status = 'shipping' AND OLD.updated_at = NOW()
          AND EXISTS (SELECT 1 FROM transfers t
                       WHERE t.customer_order_id = OLD.id AND t.created_at = NOW()) THEN
      RETURN NEW;

    -- 自己店收貨／取消收貨，推進掛在那張調撥上的單
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['status', 'ready_at'])
          AND ((OLD.status = 'shipping' AND NEW.status = 'ready')
            OR (OLD.status = 'ready' AND NEW.status = 'shipping'))
          AND EXISTS (SELECT 1 FROM transfers t
                       WHERE t.customer_order_id = OLD.id AND t.updated_at = NOW()
                         AND t.dest_location = ANY (public._jwt_store_location_ids())) THEN
      RETURN NEW;

    -- 儲值金付款／退款／沖銷的回寫（那筆流水由 wallet_ledger 的觸發器把關）
    ELSIF public._store_scope_only(v_o, v_n, ARRAY['wallet_paid_amount', 'payment_status', 'paid_at'])
          AND EXISTS (SELECT 1 FROM wallet_ledger w
                       WHERE w.member_id = OLD.member_id
                         AND w.source_type = 'customer_order' AND w.source_id = OLD.id
                         AND w.created_at = NOW()) THEN
      RETURN NEW;
    END IF;
  END IF;

  SELECT name INTO v_name FROM stores WHERE id = v_row.pickup_store_id;
  RAISE EXCEPTION '訂單 % 的取貨店是「%」，分店帳號只能處理自己店的訂單', v_row.order_no, COALESCE(v_name, '未設定');
END;
$$;

-- 延後：認領的載體單（代客下單同條件放行）、會員搬店、會員合併
CREATE OR REPLACE FUNCTION public._store_scope_order_late()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public._store_scope_my_campaign(NEW.campaign_id) THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF public._store_scope_proxy_order(NEW) THEN   -- 代客下單（其餘欄位新增當下已檢查）
      RETURN NULL;
    END IF;
    -- 載體單：整張已經轉給我的店，而且是認領那家店的手動貼文
    IF EXISTS (
      SELECT 1 FROM customer_orders o
        JOIN customer_orders d ON d.transferred_from_order_id = o.id
        JOIN mutual_aid_board b ON b.id = d.aid_board_id
       WHERE o.id = NEW.id AND o.status = 'transferred_out'
         AND d.created_at = NOW()
         AND d.pickup_store_id = ANY (public._jwt_store_ids())
         AND b.offering_store_id = NEW.pickup_store_id
         AND b.source_customer_order_id IS NULL) THEN
      RETURN NULL;
    END IF;
    RAISE EXCEPTION '分店帳號只能新增自己店取貨的訂單';
  END IF;

  IF NEW.pickup_store_id IS DISTINCT FROM OLD.pickup_store_id THEN
    IF EXISTS (SELECT 1 FROM members m
                WHERE m.id = NEW.member_id
                  AND m.home_store_id = NEW.pickup_store_id
                  AND m.updated_at = NOW()) THEN
      RETURN NULL;
    END IF;
    RAISE EXCEPTION '訂單 % 不能直接改到別家店取貨；客人換店請用會員資料的「改取貨店」', NEW.order_no;
  END IF;

  IF EXISTS (SELECT 1 FROM member_merges g
              WHERE (g.created_at = NOW()
                     AND g.merged_member_id = OLD.member_id AND g.primary_member_id = NEW.member_id)
                 OR (g.reverted_at = NOW()
                     AND g.primary_member_id = OLD.member_id AND g.merged_member_id = NEW.member_id)) THEN
    RETURN NULL;
  END IF;
  RAISE EXCEPTION '訂單 % 不是你店裡的，分店帳號不能更換訂購人', NEW.order_no;
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. 訂單品項
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_order_item()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_my    BIGINT[];
  v_o     customer_orders%ROWTYPE;
  v_gain  NUMERIC;
  v_name  TEXT;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.order_id IS DISTINCT FROM OLD.order_id THEN
    RAISE EXCEPTION '分店帳號不能把品項搬到別張訂單';
  END IF;
  v_my := public._jwt_store_ids();
  SELECT * INTO v_o FROM customer_orders
   WHERE id = CASE WHEN TG_OP = 'DELETE' THEN OLD.order_id ELSE NEW.order_id END;
  IF v_o.id IS NULL                                -- 整張刪除時連帶刪品項
     OR v_o.pickup_store_id = ANY (v_my)
     OR (v_o.created_at = NOW()                    -- 同一筆交易剛建的轉入單、載體單（單頭已把關）
         AND (v_o.transferred_from_order_id IS NOT NULL OR v_o.order_kind = 'restock'))
     OR public._store_scope_my_campaign(v_o.campaign_id) THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'UPDATE'
     AND public._store_scope_only(to_jsonb(OLD), to_jsonb(NEW), ARRAY['status', 'qty']) THEN
    -- 自己店轉出去的那張同一筆交易取消了
    IF NEW.status = 'cancelled' AND NEW.qty = OLD.qty
       AND v_o.status = 'cancelled' AND v_o.cancelled_at = NOW()
       AND public._store_scope_from_mine(v_o.id, v_o.transferred_from_order_id) THEN
      RETURN NEW;
    END IF;
    -- 自己店剛認領走：來源單扣掉那個品項，不超過貼文剩餘數量
    IF (NEW.status = 'cancelled' OR (NEW.status = OLD.status AND NEW.qty < OLD.qty))
       AND EXISTS (
         SELECT 1 FROM customer_orders d JOIN mutual_aid_board b ON b.id = d.aid_board_id
          WHERE d.transferred_from_order_id = v_o.id
            AND d.pickup_store_id = ANY (v_my) AND d.created_at = NOW()
            AND b.sku_id = NEW.sku_id
            AND OLD.qty - CASE WHEN NEW.status = 'cancelled' THEN 0 ELSE NEW.qty END <= b.qty_remaining) THEN
      RETURN NEW;
    END IF;
  END IF;

  -- 代客下單：加品項（單價＝該團品項現價）、把數量加大
  IF TG_OP <> 'DELETE' AND public._store_scope_proxy_order(v_o) THEN
    IF TG_OP = 'UPDATE' THEN
      IF NEW.qty > OLD.qty
         AND public._store_scope_only(to_jsonb(OLD), to_jsonb(NEW), ARRAY['qty']) THEN
        RETURN NEW;
      END IF;
      -- 記事本留言加單（rpc_line_note_apply_comment）：同一筆交易剛新增的品項標成機器人來源
      IF OLD.source = 'manual' AND NEW.source = 'line_bot'
         AND OLD.status = 'pending' AND OLD.created_at = NOW()
         AND public._store_scope_only(to_jsonb(OLD), to_jsonb(NEW), ARRAY['source']) THEN
        RETURN NEW;
      END IF;
    ELSIF NEW.qty > 0 AND NEW.status = 'pending'
          AND NEW.discount_amount = 0 AND NEW.discount_percent = 0
          AND NOT NEW.is_gift
          AND NEW.backorder_at IS NULL AND NEW.stockout_at IS NULL
          AND NEW.reserved_movement_id IS NULL AND NEW.pickup_movement_id IS NULL
          AND EXISTS (SELECT 1 FROM campaign_items ci
                       WHERE ci.id = NEW.campaign_item_id
                         AND ci.campaign_id = v_o.campaign_id
                         AND ci.sku_id = NEW.sku_id
                         AND ci.unit_price = NEW.unit_price) THEN
      RETURN NEW;
    END IF;
  END IF;

  -- 自己店的轉入單同一筆交易取消了：把那個品項、那個數量還給來源單
  IF TG_OP = 'INSERT' THEN
    v_gain := NEW.qty;
  ELSIF TG_OP = 'UPDATE'
        AND public._store_scope_only(to_jsonb(OLD), to_jsonb(NEW), ARRAY['status', 'qty']) THEN
    v_gain := CASE WHEN OLD.status = 'cancelled' AND NEW.status = 'pending' THEN NEW.qty
                   WHEN OLD.status = NEW.status THEN NEW.qty - OLD.qty END;
  END IF;
  IF v_gain >= 0
     AND EXISTS (
       SELECT 1 FROM customer_orders d JOIN customer_order_items i ON i.order_id = d.id
        WHERE d.transferred_from_order_id = v_o.id
          AND d.pickup_store_id = ANY (v_my)
          AND d.status = 'cancelled' AND d.cancelled_at = NOW()
          AND i.source = 'aid_transfer'
          AND i.sku_id = NEW.sku_id AND i.campaign_item_id = NEW.campaign_item_id
          AND i.qty = v_gain) THEN
    RETURN NEW;
  END IF;

  SELECT name INTO v_name FROM stores WHERE id = v_o.pickup_store_id;
  RAISE EXCEPTION '訂單 % 的取貨店是「%」，分店帳號只能處理自己店的訂單', v_o.order_no, COALESCE(v_name, '未設定');
END;
$$;

-- ----------------------------------------------------------------------------
-- 7. 互助貼文
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_aid_board()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_my BIGINT[];
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  v_my := public._jwt_store_ids();
  IF (TG_OP = 'INSERT' OR OLD.offering_store_id = ANY (v_my))
     AND (TG_OP = 'DELETE' OR NEW.offering_store_id = ANY (v_my)) THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'UPDATE'
     AND public._store_scope_only(to_jsonb(OLD), to_jsonb(NEW), ARRAY['qty_remaining', 'status']) THEN
    -- 扣數量：我的店剛認領走這則貼文，或剛提供貨給這則求助。
    -- 認領與扣數量是畫面分兩次送的，所以看 10 分鐘內的轉單，不能只看同一筆交易。
    IF NEW.qty_remaining < OLD.qty_remaining
       AND OLD.status = 'active'
       AND NEW.status = (CASE WHEN NEW.qty_remaining = 0 THEN 'exhausted' ELSE 'active' END)
       AND EXISTS (
         SELECT 1 FROM customer_orders d JOIN customer_orders src ON src.id = d.transferred_from_order_id
          WHERE d.aid_board_id = OLD.id
            AND d.created_at > NOW() - INTERVAL '10 minutes'
            AND ((OLD.post_type = 'offer'
                  AND src.pickup_store_id = OLD.offering_store_id
                  AND d.pickup_store_id = ANY (v_my))
              OR (OLD.post_type = 'request'
                  AND d.pickup_store_id = OLD.offering_store_id
                  AND src.pickup_store_id = ANY (v_my)))
            AND (SELECT COALESCE(SUM(i.qty), 0) FROM customer_order_items i WHERE i.order_id = d.id)
                >= OLD.qty_remaining - NEW.qty_remaining) THEN
      RETURN NEW;
    END IF;
    -- 加回數量：取消／退回互助單（加回只能由那兩支函式做，單據另由訂單與調撥的觸發器把關）
    IF NEW.qty_remaining >= OLD.qty_remaining
       AND (NEW.status = OLD.status OR (OLD.status = 'exhausted' AND NEW.status IN ('active', 'expired')))
       AND EXISTS (
         SELECT 1 FROM customer_orders d
          WHERE d.status IN ('pending', 'confirmed', 'shipping', 'ready')
            AND (d.aid_board_id = OLD.id
                 OR EXISTS (SELECT 1 FROM customer_order_transfer_links l
                             WHERE l.dest_order_id = d.id AND l.aid_board_id = OLD.id))
            AND (d.pickup_store_id = ANY (v_my)
                 OR public._store_scope_from_mine(d.id, d.transferred_from_order_id))) THEN
      RETURN NEW;
    END IF;
  END IF;

  RAISE EXCEPTION '分店帳號只能發佈、修改或關閉自己店的互助貼文';
END;
$$;

-- ----------------------------------------------------------------------------
-- 8. 庫存減抵單
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._store_scope_deduction_note()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_my BIGINT[];
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  v_my := public._jwt_store_ids();
  IF (TG_OP = 'INSERT' OR OLD.store_id = ANY (v_my))
     AND (TG_OP = 'DELETE' OR NEW.store_id = ANY (v_my)) THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  -- 訂單取消時，系統自動釋放綁在上面的減抵
  IF TG_OP = 'UPDATE'
     AND public._store_scope_only(to_jsonb(OLD), to_jsonb(NEW), ARRAY['cancelled_at', 'cancelled_by', 'qty', 'reason'])
     AND EXISTS (SELECT 1 FROM inventory_deduction_note_items ni JOIN customer_orders o ON o.id = ni.order_id
                  WHERE ni.note_id = OLD.id AND o.status = 'cancelled' AND o.cancelled_at = NOW()) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION '分店帳號只能開立或修改自己店的庫存減抵單';
END;
$$;

REVOKE ALL ON FUNCTION public._store_scope_stock_movement() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_stock_balance() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_transfer() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_transfer_late() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_transfer_item() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_order() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_order_late() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_order_item() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_aid_board() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._store_scope_deduction_note() FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 9. 掛上去（約束觸發器不能 CREATE OR REPLACE，先卸再掛）
-- ----------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_store_scope_movement ON stock_movements;
CREATE CONSTRAINT TRIGGER trg_store_scope_movement
  AFTER INSERT ON stock_movements DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (public._store_scope_other_location(NEW.location_id))
  EXECUTE FUNCTION public._store_scope_stock_movement();

DROP TRIGGER IF EXISTS trg_store_scope_balance ON stock_balances;
CREATE CONSTRAINT TRIGGER trg_store_scope_balance
  AFTER INSERT OR UPDATE ON stock_balances DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (public._store_scope_other_location(NEW.location_id))
  EXECUTE FUNCTION public._store_scope_stock_balance();
DROP TRIGGER IF EXISTS trg_store_scope_balance_delete ON stock_balances;
CREATE CONSTRAINT TRIGGER trg_store_scope_balance_delete
  AFTER DELETE ON stock_balances DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (public._store_scope_other_location(OLD.location_id))
  EXECUTE FUNCTION public._store_scope_stock_balance();

-- 刪除由 trg_finance_scope_transfer_delete（20261222000200）管
CREATE OR REPLACE TRIGGER trg_store_scope_transfer
  BEFORE INSERT OR UPDATE ON transfers
  FOR EACH ROW EXECUTE FUNCTION public._store_scope_transfer();
DROP TRIGGER IF EXISTS trg_store_scope_transfer_late ON transfers;
CREATE CONSTRAINT TRIGGER trg_store_scope_transfer_late
  AFTER INSERT ON transfers DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (NEW.status = 'received' AND NEW.customer_order_id IS NULL
                     AND NEW.transfer_type = 'store_to_store'
                     AND public._store_scope_other_location(NEW.source_location))
  EXECUTE FUNCTION public._store_scope_transfer_late();

CREATE OR REPLACE TRIGGER trg_store_scope_transfer_item
  BEFORE INSERT OR UPDATE OR DELETE ON transfer_items
  FOR EACH ROW EXECUTE FUNCTION public._store_scope_transfer_item();

CREATE OR REPLACE TRIGGER trg_store_scope_order
  BEFORE INSERT OR UPDATE OR DELETE ON customer_orders
  FOR EACH ROW EXECUTE FUNCTION public._store_scope_order();
DROP TRIGGER IF EXISTS trg_store_scope_order_carrier ON customer_orders;
CREATE CONSTRAINT TRIGGER trg_store_scope_order_carrier
  AFTER INSERT ON customer_orders DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (NEW.transferred_from_order_id IS NULL
                     AND public._store_scope_other_store(NEW.pickup_store_id))
  EXECUTE FUNCTION public._store_scope_order_late();
DROP TRIGGER IF EXISTS trg_store_scope_order_move ON customer_orders;
CREATE CONSTRAINT TRIGGER trg_store_scope_order_move
  AFTER UPDATE ON customer_orders DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN ((OLD.pickup_store_id IS DISTINCT FROM NEW.pickup_store_id
                      OR OLD.member_id IS DISTINCT FROM NEW.member_id)
                     AND (public._store_scope_other_store(OLD.pickup_store_id)
                          OR public._store_scope_other_store(NEW.pickup_store_id)))
  EXECUTE FUNCTION public._store_scope_order_late();

CREATE OR REPLACE TRIGGER trg_store_scope_order_item
  BEFORE INSERT OR UPDATE OR DELETE ON customer_order_items
  FOR EACH ROW EXECUTE FUNCTION public._store_scope_order_item();

CREATE OR REPLACE TRIGGER trg_store_scope_aid_board
  BEFORE INSERT OR UPDATE OR DELETE ON mutual_aid_board
  FOR EACH ROW EXECUTE FUNCTION public._store_scope_aid_board();

CREATE OR REPLACE TRIGGER trg_store_scope_deduction_note
  BEFORE INSERT OR UPDATE OR DELETE ON inventory_deduction_notes
  FOR EACH ROW EXECUTE FUNCTION public._store_scope_deduction_note();

COMMIT;
