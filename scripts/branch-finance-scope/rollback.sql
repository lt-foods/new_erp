-- 退回 20261222000200_branch_finance_scope.sql：只拿掉觸發器與函式，不動任何資料。可重複執行。
BEGIN;
SET LOCAL lock_timeout = '5s';
DO $$
DECLARE
  v RECORD;
BEGIN
  FOR v IN
    SELECT t.tgname, t.tgrelid::regclass AS tbl
      FROM pg_trigger t
      JOIN pg_proc p ON p.oid = t.tgfoid
     WHERE NOT t.tgisinternal
       AND p.pronamespace = 'public'::regnamespace
       AND p.proname LIKE '\_finance\_scope\_%'
  LOOP
    EXECUTE format('DROP TRIGGER %I ON %s', v.tgname, v.tbl);
  END LOOP;
END $$;
DROP FUNCTION IF EXISTS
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
  public._finance_scope_transfer_delete(),
  public._finance_scope_is_my_member(BIGINT);
COMMIT;
