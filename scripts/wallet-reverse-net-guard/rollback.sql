-- 退回 20261222000400：rpc_wallet_reverse 回到 20260902040000 的原文。
-- 只換回函式，不動任何資料；可重貼。

BEGIN;

DO $check$
DECLARE
  v_md5 TEXT;
BEGIN
  SELECT md5(regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '\s+', '', 'g'))
    INTO v_md5
    FROM pg_proc p
   WHERE p.oid = to_regprocedure('public.rpc_wallet_reverse(uuid,bigint,text,uuid)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('15a9f7ab5feb4bc1e1e75db02386cdf6',   -- 底版 20260902040000
                                    '415227b208d0c1535c539c07522f63e6') THEN -- 新版 20261222000400
    RAISE EXCEPTION '前置檢查未通過，本檔沒有執行：rpc_wallet_reverse 已被別的改動換過，直接退回會蓋掉它（%）',
      COALESCE(v_md5, '找不到函式');
  END IF;
END
$check$;

CREATE OR REPLACE FUNCTION public.rpc_wallet_reverse(
  p_tenant_id UUID,
  p_ledger_id BIGINT,
  p_reason    TEXT,
  p_operator  UUID
) RETURNS BIGINT AS $$
DECLARE
  v_orig wallet_ledger;
  v_cur_balance NUMERIC;
  v_new_balance NUMERIC;
  v_id BIGINT;
  v_already_reversed BOOLEAN;
  v_order_paid NUMERIC;
BEGIN
  IF p_reason IS NULL OR LENGTH(TRIM(p_reason)) < 4 THEN
    RAISE EXCEPTION 'reason required (>=4 chars)';
  END IF;

  -- 鎖原 ledger row (FOR UPDATE 只是 row-lock，不觸發 UPDATE trigger)
  SELECT * INTO v_orig FROM wallet_ledger
   WHERE id = p_ledger_id AND tenant_id = p_tenant_id FOR UPDATE;
  IF v_orig.id IS NULL THEN
    RAISE EXCEPTION 'ledger % not found', p_ledger_id;
  END IF;

  -- 拒絕反向 reversal
  IF v_orig.type = 'reversal' THEN
    RAISE EXCEPTION 'cannot reverse a reversal (id=%)', p_ledger_id;
  END IF;

  -- 拒絕重複反向 (用 reverses 反查；不寫 reversed_by 避開 append-only trigger)
  SELECT EXISTS(
    SELECT 1 FROM wallet_ledger
     WHERE tenant_id = p_tenant_id AND reverses = p_ledger_id
  ) INTO v_already_reversed;
  IF v_already_reversed THEN
    RAISE EXCEPTION 'ledger % already reversed', p_ledger_id;
  END IF;

  -- 鎖餘額 row
  SELECT balance INTO v_cur_balance FROM wallet_balances
  WHERE tenant_id = p_tenant_id AND member_id = v_orig.member_id FOR UPDATE;
  IF v_cur_balance IS NULL THEN
    RAISE EXCEPTION 'wallet_balances row missing for member %', v_orig.member_id;
  END IF;

  v_new_balance := v_cur_balance - v_orig.change;
  IF v_new_balance < 0 THEN
    RAISE EXCEPTION 'reverse would make balance negative: current=%, undoing=%',
      v_cur_balance, v_orig.change;
  END IF;

  INSERT INTO wallet_ledger (tenant_id, member_id, change, balance_after,
                             type, source_type, source_id, reverses,
                             reason, operator_id)
  VALUES (p_tenant_id, v_orig.member_id, -v_orig.change, v_new_balance,
          'reversal', v_orig.source_type, v_orig.source_id, p_ledger_id,
          p_reason, p_operator)
  RETURNING id INTO v_id;

  UPDATE wallet_balances
     SET balance = v_new_balance, version = version + 1,
         last_movement_at = NOW(), updated_at = NOW()
   WHERE tenant_id = p_tenant_id AND member_id = v_orig.member_id;

  -- 2026-09-02：掛在訂單上的 spend / refund 被沖銷時，訂單身上那本帳要跟著動，
  -- 否則錢退回會員了、訂單還記著 wallet_paid_amount / payment_status='paid'
  -- → 下次取貨扣不到款，貨白送（線上 order 61472 就是這樣）。
  --   spend.change 為負 → wallet_paid_amount 減；refund.change 為正 → 加回來。
  IF v_orig.type IN ('spend','refund')
     AND v_orig.source_type = 'customer_order'
     AND v_orig.source_id IS NOT NULL THEN
    SELECT GREATEST(0, COALESCE(co.wallet_paid_amount, 0) + v_orig.change)
      INTO v_order_paid
      FROM customer_orders co
     WHERE co.id = v_orig.source_id AND co.tenant_id = p_tenant_id
     FOR UPDATE;

    IF v_order_paid IS NOT NULL THEN
      UPDATE customer_orders
         SET wallet_paid_amount = v_order_paid,
             payment_status = CASE WHEN v_order_paid <= 0 THEN 'unpaid' ELSE payment_status END,
             paid_at        = CASE WHEN v_order_paid <= 0 THEN NULL ELSE paid_at END,
             updated_by     = p_operator,
             updated_at     = NOW()
       WHERE id = v_orig.source_id AND tenant_id = p_tenant_id;
    END IF;
  END IF;

  INSERT INTO member_audit_log (tenant_id, entity_type, entity_id, action,
                                before_value, after_value, reason, operator_id)
  VALUES (p_tenant_id, 'wallet', v_orig.member_id, 'reverse',
          jsonb_build_object('balance', v_cur_balance,
                             'reversing_ledger_id', p_ledger_id,
                             'reversing_type', v_orig.type,
                             'reversing_change', v_orig.change),
          jsonb_build_object('balance', v_new_balance,
                             'new_ledger_id', v_id,
                             'order_wallet_paid_amount', v_order_paid),
          p_reason, p_operator);

  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

COMMIT;
