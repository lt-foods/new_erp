-- ============================================================================
-- 分店帳號的寫入範圍：應收付款、月結、儲值金、會員刪除／合併、採購、門市、總倉派貨
-- ============================================================================
-- 對象：public._is_branch_scoped_user() 為真的帳號（20260831000000；店長／店員、
--   stores 非空且不含「總倉」）。其他身分（總部各角色、空角色、排程、service_role、
--   客人商城、漂漂館上架）第一行就 RETURN，行為不變。
--
-- 做法：資料表上的觸發器。⛔ 不重建任何既有函式 —— SECURITY DEFINER 函式與 RLS
--   直寫都會經過同一道。
--
-- 放行依據只用「資料本身」，不看呼叫端可以自己填的值（來源類型、操作者、備註）：
--   * 資料歸屬：會員的取貨店、訂單的取貨店、調撥的收貨地。
--   * 欄位實際變化：哪些欄位動了、動了多少。
--   * 同一筆交易裡已存在的上層單據：以 created_at / updated_at = NOW() 判定
--     （plpgsql 的 NOW() 是交易開始時間，同一筆交易內每一列都相同）。
--
-- | 表                                       | 分店帳號                                     |
-- |------------------------------------------|----------------------------------------------|
-- | store_receivables                        | 只有「同意自己店月結」連帶建立的那一筆       |
-- | store_receivable_payments                | 不可寫                                       |
-- | store_monthly_settlements                | 自己店的 同意／提出爭議／回報已匯款；金額不可動 |
-- | store_monthly_settlement_items、adjustments | 不可寫                                    |
-- | store_settlement_disputes                | 只可對自己店、已送核對的月結新增             |
-- | transfer_items.estimated_amount          | 不可改（會進月結金額）                       |
-- | wallet_ledger、wallet_balances           | 自己店的會員，或自己店訂單的付款／退款／沖銷 |
-- | members、member_imports 的刪除           | 不可（含改成 deleted 狀態）                  |
-- | member_merges、會員 merged 狀態          | 兩邊至少一位是自己店的                       |
-- | 請購／採購／進貨／供應商                 | 不可寫                                       |
-- | stores、locations                        | 不可寫                                       |
-- | picking_waves、picking_wave_items        | 只有取消收貨、會員搬店連帶改的               |
-- | transfers 的刪除                         | 自己店的自由轉貨草稿；同交易剛建的空單       |
--
-- ⚠ 兩個延後到交易結尾才檢查的觸發器（wallet_balances、picking_wave_items）：
--   合併會員與會員搬店都是「先改餘額／撿貨列，最後才寫紀錄」，當下看不到憑據。
--   不成立時整筆交易一起退回，餘額與流水不會只動一邊。
--   反過來：之後的 migration／函式若在同一筆交易裡「先改這兩張表的資料、再 ALTER TABLE
--   這兩張表」會失敗（還有待檢查的事件）。請分成兩筆交易，或先 SET CONSTRAINTS ALL IMMEDIATE。
-- ⚠ wallet_ledger / members / points_ledger / picking_wave_audit_log 會被既有函式
--   ALTER TABLE ... DISABLE TRIGGER，⛔ 不可以在這幾張表上加延後觸發器
--   （有待觸發事件時 ALTER TABLE 會失敗）。
-- ⚠ 採購類用 ERRCODE P0004：rpc_close_campaign 用 EXCEPTION WHEN OTHERS 包住建請購，
--   一般錯誤會被吞掉，變成「團結單了、請購沒建」。P0004 不屬於 OTHERS，整筆退回。
--
-- 可重複執行。
-- Rollback：scripts/branch-finance-scope/rollback.sql
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

-- ----------------------------------------------------------------------------
-- 0. 共用：會員的取貨店是不是我的店
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_is_my_member(p_member_id BIGINT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM members m
     WHERE m.id = p_member_id
       AND m.home_store_id = ANY (public._jwt_store_ids()));
$$;
REVOKE ALL ON FUNCTION public._finance_scope_is_my_member(BIGINT) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 1. 整張表都不給分店寫的，共用這一支
--    TG_ARGV[0] = 給人看的說法；TG_ARGV[1] = 錯誤碼（省略＝P0001）
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_block()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public._is_branch_scoped_user() THEN
    RAISE EXCEPTION '分店帳號不能%，請聯絡總部處理', TG_ARGV[0]
      USING ERRCODE = COALESCE(TG_ARGV[1], 'P0001');
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. 月結主檔
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_settlement()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_allowed TEXT[];
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION '分店帳號不能產生或刪除月結對帳單，請聯絡總部處理';
  END IF;
  IF OLD.store_id <> ALL (public._jwt_store_ids()) THEN
    RAISE EXCEPTION '只能處理自己店的月結對帳單';
  END IF;

  -- 每一種狀態變化各自允許動的欄位；沒列到的變化一律不給
  IF OLD.status = 'sent' AND NEW.status = 'sent'
     AND NEW.store_agreed_at = NOW() THEN
    v_allowed := ARRAY['store_agreed_at', 'store_agreed_by'];
  ELSIF OLD.status = 'sent' AND NEW.status = 'confirmed'
     AND OLD.store_agreed_at = NOW()          -- 同一筆交易裡店家剛按同意
     AND EXISTS (SELECT 1 FROM store_receivables r
                  WHERE r.id = NEW.generated_receivable_id
                    AND r.source_type = 'store_monthly_settlement'
                    AND r.source_id = NEW.id
                    AND r.created_at = NOW()) THEN
    v_allowed := ARRAY['status', 'confirmed_at', 'confirmed_by', 'generated_receivable_id'];
  ELSIF OLD.status = 'sent' AND NEW.status = 'disputed'
     AND EXISTS (SELECT 1 FROM store_settlement_disputes d
                  WHERE d.settlement_id = NEW.id AND d.status = 'open') THEN
    v_allowed := ARRAY['status'];
  ELSIF OLD.status = 'confirmed' AND NEW.status = 'remitted' THEN
    v_allowed := ARRAY['status', 'remitted_at', 'remitted_by', 'remit_note'];
  END IF;

  IF v_allowed IS NULL
     OR (to_jsonb(NEW) - v_allowed - ARRAY['updated_at', 'updated_by'])
        IS DISTINCT FROM
        (to_jsonb(OLD) - v_allowed - ARRAY['updated_at', 'updated_by']) THEN
    RAISE EXCEPTION '分店帳號只能對自己店的月結按同意、提出爭議或回報已匯款，其他請聯絡總部處理';
  END IF;
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. 應收單：只放行「同意月結」連帶建立的那一筆，金額必須等於月結應付
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_receivable()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'INSERT'
     AND NEW.source_type = 'store_monthly_settlement'
     AND NEW.status = 'pending'
     AND COALESCE(NEW.paid_amount, 0) = 0
     AND EXISTS (SELECT 1 FROM store_monthly_settlements s
                  WHERE s.id = NEW.source_id
                    AND s.tenant_id = NEW.tenant_id
                    AND s.store_id = NEW.store_id
                    AND s.store_id = ANY (public._jwt_store_ids())
                    AND s.status = 'sent'
                    AND s.store_agreed_at = NOW()     -- 同一筆交易裡店家剛按同意
                    AND s.payable_amount = NEW.amount)
     AND NOT EXISTS (SELECT 1 FROM store_receivables r
                      WHERE r.source_type = 'store_monthly_settlement'
                        AND r.source_id = NEW.source_id
                        AND r.created_at = NOW()) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION '分店帳號不能新增或修改應收帳款，請聯絡總部處理';
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. 月結爭議：只能對自己店、已送核對的月結新增；處理爭議是總部的事
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_dispute()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'INSERT'
     AND NEW.status = 'open'
     AND EXISTS (SELECT 1 FROM store_monthly_settlements s
                  WHERE s.id = NEW.settlement_id
                    AND s.store_id = ANY (public._jwt_store_ids())
                    AND s.status = 'sent') THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION '分店帳號只能對自己店、已送核對的月結提出爭議';
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. 儲值金流水
--    ① 取貨店是自己店的會員：照舊。
--    ② 不是自己店的會員：只放行「自己店訂單」的付款／退款／沖銷，而且訂單必須真的是
--       這位會員的、金額不能超過訂單本身的付款紀錄。加值與調整跟訂單無關，不放行。
--       不論退款或沖銷，這張訂單的淨扣款都要落在 0 ～ 訂單金額之間。
--    ③ 互助單由轉出店取消／退回時，系統會把接收店客人預付的儲值金退回去 —— 只放行
--       「整筆退回、剛好等於該訂單已付的儲值金」，而且那張訂單要在同一筆交易裡變成已取消
--       （取消是先退款才改狀態，所以留到交易結尾、由第 6 段檢查）。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_wallet_ledger()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_stores   BIGINT[];
  v_src_type TEXT;
  v_src_id   BIGINT;
  v_orig     wallet_ledger%ROWTYPE;
  v_order    customer_orders%ROWTYPE;
  v_mine     BOOLEAN;
  v_net      NUMERIC;   -- 這張訂單目前淨扣了多少儲值金
  v_cap      NUMERIC;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION '分店帳號不能刪除儲值金紀錄，請聯絡總部處理';
  END IF;

  -- 流水只有合併／還原會員時會換人（其他欄位由 forbid_ledger_mutation 擋）
  IF TG_OP = 'UPDATE' THEN
    IF NOT (public._finance_scope_is_my_member(OLD.member_id)
            OR public._finance_scope_is_my_member(NEW.member_id)) THEN
      RAISE EXCEPTION '合併或還原會員，兩位至少要有一位是自己店的會員';
    END IF;
    RETURN NEW;
  END IF;

  IF public._finance_scope_is_my_member(NEW.member_id) THEN
    RETURN NEW;
  END IF;

  v_src_type := NEW.source_type;
  v_src_id   := NEW.source_id;
  IF NEW.type = 'reversal' THEN
    -- 沖銷的來源以「被沖銷的那筆」為準
    SELECT * INTO v_orig FROM wallet_ledger
     WHERE id = NEW.reverses
       AND tenant_id = NEW.tenant_id
       AND member_id = NEW.member_id
       AND type IN ('spend', 'refund')
       AND change = -NEW.change;
    v_src_type := v_orig.source_type;
    v_src_id   := v_orig.source_id;
  END IF;

  IF NEW.type IN ('spend', 'refund', 'reversal') AND v_src_type = 'customer_order' THEN
    SELECT * INTO v_order FROM customer_orders
     WHERE id = v_src_id
       AND tenant_id = NEW.tenant_id
       AND member_id = NEW.member_id;
  END IF;

  IF v_order.id IS NOT NULL THEN
    v_stores := public._jwt_store_ids();
    v_mine   := COALESCE(v_order.pickup_store_id = ANY (v_stores), FALSE);

    IF NOT v_mine AND NEW.type = 'refund'
       AND NEW.change = v_order.wallet_paid_amount THEN
      v_mine := EXISTS (
        SELECT 1 FROM customer_orders s
         WHERE s.id = v_order.transferred_from_order_id
           AND s.pickup_store_id = ANY (v_stores));
    END IF;

    IF v_mine THEN
      SELECT COALESCE(-SUM(w.change), 0) INTO v_net
        FROM wallet_ledger w
       WHERE w.tenant_id = NEW.tenant_id
         AND w.source_type = 'customer_order'
         AND w.source_id = v_order.id
         AND w.type IN ('spend', 'refund', 'reversal');

      IF NEW.type = 'refund' THEN
        -- 不能退超過這張訂單付過的
        IF NEW.change <= LEAST(COALESCE(v_order.wallet_paid_amount, 0), v_net) THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION '退回的儲值金超過這張訂單付過的金額，請聯絡總部處理';
      END IF;

      -- 沖銷一筆扣款＝把錢還給客人：這張訂單已經退過的部分不能再還一次
      IF NEW.type = 'reversal' AND NEW.change > 0 THEN
        IF NEW.change <= v_net THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION '這張訂單的儲值金已經退過，不能再沖銷整筆扣款，請聯絡總部處理';
      END IF;

      -- 扣款，或沖銷一筆退款（等於再扣一次）：不能扣超過訂單金額；
      -- 復原取消單時重扣的是原本付過的 wallet_paid_amount
      SELECT GREATEST(
               COALESCE(SUM(i.qty * i.unit_price), 0)
                 + COALESCE(v_order.shipping_fee, 0)
                 + GREATEST(-COALESCE(v_order.discount_amount, 0), 0),
               COALESCE(v_order.wallet_paid_amount, 0))
        INTO v_cap
        FROM customer_order_items i
       WHERE i.order_id = v_order.id
         AND i.status NOT IN ('cancelled', 'expired');
      IF v_net - NEW.change <= CEIL(v_cap) THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION '扣除的儲值金超過這張訂單的金額，請聯絡總部處理';
    END IF;
  END IF;

  RAISE EXCEPTION '這位會員的取貨店不是你的店，不能異動他的儲值金，請由他的取貨店或總部處理';
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. 儲值金餘額（交易結尾檢查）：別家會員的餘額變動，一定要有同一筆交易的
--    流水或合併紀錄對得上；那兩張表各自已經檢查過歸屬。
--    退的若是別家店的互助單，那張訂單必須在同一筆交易裡變成已取消。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_wallet_balance()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row wallet_balances%ROWTYPE;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN v_row := OLD; ELSE v_row := NEW; END IF;

  IF (TG_OP <> 'UPDATE' AND v_row.balance = 0) THEN   -- 開一列 0 元、刪一列 0 元：沒有錢的變化
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.balance = OLD.balance AND NEW.member_id = OLD.member_id THEN
      RETURN NULL;
    END IF;
  END IF;
  IF public._finance_scope_is_my_member(v_row.member_id) THEN
    RETURN NULL;
  END IF;

  IF EXISTS (
       SELECT 1 FROM wallet_ledger w
         JOIN customer_orders o ON o.id = w.source_id AND o.tenant_id = w.tenant_id
        WHERE w.tenant_id = v_row.tenant_id
          AND w.member_id = v_row.member_id
          AND w.created_at = NOW()
          AND w.type = 'refund'
          AND w.source_type = 'customer_order'
          AND (o.pickup_store_id = ANY (public._jwt_store_ids())) IS NOT TRUE
          AND (o.status = 'cancelled' AND o.cancelled_at = NOW()) IS NOT TRUE) THEN
    RAISE EXCEPTION '這張訂單不是你的店的，只有取消或退回互助單時才能退回儲值金';
  END IF;

  IF TG_OP <> 'DELETE' AND EXISTS (
       SELECT 1 FROM wallet_ledger w
        WHERE w.tenant_id = v_row.tenant_id
          AND w.member_id = v_row.member_id
          AND w.created_at = NOW()
          AND w.balance_after = v_row.balance) THEN
    RETURN NULL;
  END IF;
  IF EXISTS (
       SELECT 1 FROM member_merges mm
        WHERE mm.tenant_id = v_row.tenant_id
          AND v_row.member_id IN (mm.primary_member_id, mm.merged_member_id)
          AND (mm.created_at = NOW() OR mm.reverted_at = NOW())) THEN
    RETURN NULL;
  END IF;
  RAISE EXCEPTION '這位會員的取貨店不是你的店，不能異動他的儲值金，請由他的取貨店或總部處理';
END;
$$;

-- ----------------------------------------------------------------------------
-- 7. 會員：不可刪除、不可清除個資；合併／還原兩邊至少一位是自己店的
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_member()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION '分店帳號不能刪除會員，請聯絡總部處理';
  END IF;
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'deleted' THEN
    RAISE EXCEPTION '分店帳號不能刪除會員，請聯絡總部處理';
  END IF;
  IF 'merged' IN (OLD.status, NEW.status)
     AND NOT COALESCE(OLD.home_store_id = ANY (public._jwt_store_ids()), FALSE)
     AND NOT public._finance_scope_is_my_member(
               COALESCE(NEW.merged_into_member_id, OLD.merged_into_member_id)) THEN
    RAISE EXCEPTION '合併或還原會員，兩位至少要有一位是自己店的會員';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public._finance_scope_member_merge()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION '分店帳號不能刪除會員合併紀錄，請聯絡總部處理';
  END IF;
  IF NOT (public._finance_scope_is_my_member(NEW.primary_member_id)
          OR public._finance_scope_is_my_member(NEW.merged_member_id)) THEN
    RAISE EXCEPTION '合併或還原會員，兩位至少要有一位是自己店的會員';
  END IF;
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 8. 撿貨單主檔
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_picking_wave()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    -- 取消收貨：撤回「短收重派」的草稿。憑據＝這張撿貨單掛在自己店的調撥上，
    -- 而那張調撥在同一筆交易裡剛退回已出貨。
    IF OLD.status = 'draft' AND NEW.status = 'cancelled'
       AND (to_jsonb(NEW) - ARRAY['status', 'updated_at', 'updated_by'])
           = (to_jsonb(OLD) - ARRAY['status', 'updated_at', 'updated_by'])
       AND EXISTS (SELECT 1 FROM transfer_items ti
                     JOIN transfers t ON t.id = ti.transfer_id
                    WHERE ti.shortage_redispatch_wave_id = NEW.id
                      AND t.dest_location = ANY (public._jwt_store_location_ids())
                      AND t.status = 'shipped'
                      AND t.updated_at = NOW()) THEN
      RETURN NEW;
    END IF;
    -- 會員搬店：只重算合計。憑據＝同一筆交易裡成對的 移出／移入 紀錄。
    IF (to_jsonb(NEW) - ARRAY['item_count', 'store_count', 'total_qty', 'updated_at', 'updated_by'])
         = (to_jsonb(OLD) - ARRAY['item_count', 'store_count', 'total_qty', 'updated_at', 'updated_by'])
       AND (SELECT COUNT(DISTINCT a.action) FROM picking_wave_audit_log a
             WHERE a.tenant_id = NEW.tenant_id
               AND a.wave_id = NEW.id
               AND a.created_at = NOW()
               AND a.action IN ('item_removed', 'item_added')) = 2 THEN
      RETURN NEW;
    END IF;
  END IF;
  RAISE EXCEPTION '分店帳號不能新增、修改或取消撿貨單，請聯絡總部處理';
END;
$$;

-- ----------------------------------------------------------------------------
-- 9. 撿貨明細（交易結尾檢查）：只放行會員搬店造成的「A 店移出、B 店移入」。
--    每一次變動都要在同一筆交易的撿貨紀錄裡找到 店、商品、數量 都對得上的那一筆。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_picking_item()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row       picking_wave_items%ROWTYPE;
  v_out_store BIGINT;   -- 移出：哪家店、原本幾件、剩幾件
  v_out_from  NUMERIC;
  v_out_to    NUMERIC;
  v_in_store  BIGINT;   -- 移入：哪家店、幾件
  v_in_qty    NUMERIC;
  v_ok        BOOLEAN := TRUE;
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN v_row := OLD; ELSE v_row := NEW; END IF;

  IF TG_OP = 'INSERT' THEN
    v_ok := NEW.picked_qty IS NULL AND NEW.generated_transfer_id IS NULL;
    v_in_store := NEW.store_id;  v_in_qty := NEW.qty;
  ELSIF TG_OP = 'DELETE' THEN
    v_out_store := OLD.store_id; v_out_from := OLD.qty; v_out_to := 0;
  ELSE
    v_ok := (to_jsonb(NEW) - ARRAY['store_id', 'qty', 'note', 'updated_at', 'updated_by'])
          = (to_jsonb(OLD) - ARRAY['store_id', 'qty', 'note', 'updated_at', 'updated_by']);
    IF NEW.store_id <> OLD.store_id THEN
      v_ok := v_ok AND NEW.qty = OLD.qty;
      v_out_store := OLD.store_id; v_out_from := OLD.qty; v_out_to := 0;
      v_in_store  := NEW.store_id; v_in_qty := NEW.qty;
    ELSIF NEW.qty < OLD.qty THEN
      v_out_store := OLD.store_id; v_out_from := OLD.qty; v_out_to := NEW.qty;
    ELSIF NEW.qty > OLD.qty THEN
      v_in_store  := NEW.store_id; v_in_qty := NEW.qty - OLD.qty;
    ELSE
      v_ok := FALSE;
    END IF;
  END IF;

  IF v_ok AND v_out_store IS NOT NULL THEN
    v_ok := EXISTS (
      SELECT 1 FROM picking_wave_audit_log a
       WHERE a.tenant_id = v_row.tenant_id AND a.wave_id = v_row.wave_id
         AND a.created_at = NOW() AND a.action = 'item_removed'
         AND (a.before_value ->> 'store_id')::BIGINT = v_out_store
         AND (a.before_value ->> 'sku_id')::BIGINT   = v_row.sku_id
         AND (a.before_value ->> 'qty')::NUMERIC     = v_out_from
         AND (a.after_value  ->> 'qty')::NUMERIC     = v_out_to);
  END IF;
  IF v_ok AND v_in_store IS NOT NULL THEN
    v_ok := EXISTS (
      SELECT 1 FROM picking_wave_audit_log a
       WHERE a.tenant_id = v_row.tenant_id AND a.wave_id = v_row.wave_id
         AND a.created_at = NOW() AND a.action = 'item_added'
         AND (a.after_value ->> 'store_id')::BIGINT = v_in_store
         AND (a.after_value ->> 'sku_id')::BIGINT   = v_row.sku_id
         AND (a.after_value ->> 'qty')::NUMERIC     = v_in_qty);
  END IF;
  -- 有移入一定要有對應的移出（單獨「加一列」不是搬店）
  v_ok := v_ok AND EXISTS (
    SELECT 1 FROM picking_wave_audit_log a
     WHERE a.tenant_id = v_row.tenant_id AND a.wave_id = v_row.wave_id
       AND a.created_at = NOW() AND a.action = 'item_removed'
       AND (a.before_value ->> 'sku_id')::BIGINT = v_row.sku_id);

  IF v_ok IS NOT TRUE THEN
    RAISE EXCEPTION '分店帳號不能修改撿貨明細，請聯絡總部處理';
  END IF;
  RETURN NULL;
END;
$$;

-- ----------------------------------------------------------------------------
-- 10. 調撥單刪除
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._finance_scope_transfer_delete()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public._is_branch_scoped_user() THEN
    RETURN OLD;
  END IF;
  -- 轉單／會員搬店：剛建好、一件都沒出就收掉的空單（_air_ship_order_items）
  IF OLD.created_at = NOW()
     AND NOT EXISTS (SELECT 1 FROM transfer_items ti WHERE ti.transfer_id = OLD.id) THEN
    RETURN OLD;
  END IF;
  -- 內部調撥頁的「刪除自由轉貨草稿」：條件比照 rpc_delete_free_transfer
  IF OLD.status = 'draft'
     AND OLD.transfer_type = 'store_to_store'
     AND OLD.customer_order_id IS NULL
     AND OLD.next_transfer_id IS NULL
     AND (OLD.source_location = ANY (public._jwt_store_location_ids())
          OR OLD.dest_location = ANY (public._jwt_store_location_ids()))
     AND NOT EXISTS (SELECT 1 FROM picking_wave_items pwi
                      WHERE pwi.generated_transfer_id = OLD.id) THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION '分店帳號只能刪除自己店的自由轉貨草稿，其他調撥單請聯絡總部處理';
END;
$$;

REVOKE ALL ON FUNCTION
  public._finance_scope_block(),
  public._finance_scope_settlement(),
  public._finance_scope_receivable(),
  public._finance_scope_dispute(),
  public._finance_scope_wallet_ledger(),
  public._finance_scope_wallet_balance(),
  public._finance_scope_member(),
  public._finance_scope_member_merge(),
  public._finance_scope_picking_wave(),
  public._finance_scope_picking_item(),
  public._finance_scope_transfer_delete()
FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 11. 掛上觸發器
--     命名 trg_finance_scope_*：排在 trg_no_delete_* / trg_touch_* 前面執行
-- ----------------------------------------------------------------------------
-- 應收與付款
CREATE OR REPLACE TRIGGER trg_finance_scope_receivable
  BEFORE INSERT OR UPDATE OR DELETE ON public.store_receivables
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_receivable();
CREATE OR REPLACE TRIGGER trg_finance_scope_block
  BEFORE INSERT OR UPDATE OR DELETE ON public.store_receivable_payments
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block('登記或修改收款紀錄');

-- 月結
CREATE OR REPLACE TRIGGER trg_finance_scope_settlement
  BEFORE INSERT OR UPDATE OR DELETE ON public.store_monthly_settlements
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_settlement();
CREATE OR REPLACE TRIGGER trg_finance_scope_block
  BEFORE INSERT OR UPDATE OR DELETE ON public.store_monthly_settlement_items
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block('修改月結明細');
CREATE OR REPLACE TRIGGER trg_finance_scope_block
  BEFORE INSERT OR UPDATE OR DELETE ON public.store_settlement_adjustments
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block('調整月結金額');
CREATE OR REPLACE TRIGGER trg_finance_scope_dispute
  BEFORE INSERT OR UPDATE OR DELETE ON public.store_settlement_disputes
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_dispute();
CREATE OR REPLACE TRIGGER trg_finance_scope_amount
  BEFORE UPDATE OF estimated_amount ON public.transfer_items
  FOR EACH ROW WHEN (OLD.estimated_amount IS DISTINCT FROM NEW.estimated_amount)
  EXECUTE FUNCTION public._finance_scope_block('修改調撥金額');

-- 儲值金
CREATE OR REPLACE TRIGGER trg_finance_scope_wallet_ledger
  BEFORE INSERT OR UPDATE OR DELETE ON public.wallet_ledger
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_wallet_ledger();
DROP TRIGGER IF EXISTS trg_finance_scope_wallet_balance ON public.wallet_balances;
CREATE CONSTRAINT TRIGGER trg_finance_scope_wallet_balance
  AFTER INSERT OR UPDATE OR DELETE ON public.wallet_balances
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_wallet_balance();

-- 會員
CREATE OR REPLACE TRIGGER trg_finance_scope_member
  BEFORE DELETE OR UPDATE OF status ON public.members
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_member();
CREATE OR REPLACE TRIGGER trg_finance_scope_member_merge
  BEFORE INSERT OR UPDATE OR DELETE ON public.member_merges
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_member_merge();
CREATE OR REPLACE TRIGGER trg_finance_scope_block
  BEFORE DELETE ON public.member_imports
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block('清除會員匯入名單');

-- 採購與供應商（P0004：見檔頭）
DO $$
DECLARE
  v RECORD;
BEGIN
  FOR v IN SELECT * FROM (VALUES
    ('purchase_requests',                '新增或修改請購單'),
    ('purchase_request_items',           '新增或修改請購單'),
    ('purchase_request_campaigns',       '新增或修改請購單'),
    ('purchase_request_item_campaigns',  '新增或修改請購單'),
    ('purchase_request_store_additions', '新增或修改請購單'),
    ('purchase_orders',                  '新增或修改採購單'),
    ('purchase_order_items',             '新增或修改採購單'),
    ('purchase_returns',                 '新增或修改採購退貨單'),
    ('purchase_return_items',            '新增或修改採購退貨單'),
    ('goods_receipts',                   '新增或修改進貨單'),
    ('goods_receipt_items',              '新增或修改進貨單'),
    ('suppliers',                        '新增或修改供應商'),
    ('supplier_skus',                    '新增或修改供應商')
  ) AS t(tbl, label)
  LOOP
    EXECUTE format(
      'CREATE OR REPLACE TRIGGER trg_finance_scope_block
         BEFORE INSERT OR UPDATE OR DELETE ON public.%I
         FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block(%L, %L)',
      v.tbl, v.label, 'P0004');
  END LOOP;
END $$;

-- 門市
CREATE OR REPLACE TRIGGER trg_finance_scope_block
  BEFORE INSERT OR UPDATE OR DELETE ON public.stores
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block('新增或修改門市設定');
CREATE OR REPLACE TRIGGER trg_finance_scope_block
  BEFORE INSERT OR UPDATE OR DELETE ON public.locations
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_block('新增或修改倉庫設定');

-- 總倉派貨
CREATE OR REPLACE TRIGGER trg_finance_scope_picking_wave
  BEFORE INSERT OR UPDATE OR DELETE ON public.picking_waves
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_picking_wave();
DROP TRIGGER IF EXISTS trg_finance_scope_picking_item ON public.picking_wave_items;
CREATE CONSTRAINT TRIGGER trg_finance_scope_picking_item
  AFTER INSERT OR UPDATE OR DELETE ON public.picking_wave_items
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_picking_item();
CREATE OR REPLACE TRIGGER trg_finance_scope_transfer_delete
  BEFORE DELETE ON public.transfers
  FOR EACH ROW EXECUTE FUNCTION public._finance_scope_transfer_delete();

COMMIT;
