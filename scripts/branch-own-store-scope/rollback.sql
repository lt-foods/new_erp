-- 退回 20261222000600_branch_own_store_ops.sql：只拿掉觸發器與函式，不動任何資料。可重複執行。
BEGIN;
SET LOCAL lock_timeout = '5s';
DO $$
DECLARE
  v RECORD;
BEGIN
  FOR v IN
    SELECT t.tgname, t.tgrelid::regclass AS tbl
      FROM pg_trigger t
     WHERE NOT t.tgisinternal
       AND t.tgname LIKE 'trg\_store\_scope\_%'
  LOOP
    EXECUTE format('DROP TRIGGER %I ON %s', v.tgname, v.tbl);
  END LOOP;
END $$;
DROP FUNCTION IF EXISTS
  public._store_scope_stock_movement(),
  public._store_scope_stock_balance(),
  public._store_scope_transfer(),
  public._store_scope_transfer_late(),
  public._store_scope_transfer_item(),
  public._store_scope_order(),
  public._store_scope_order_late(),
  public._store_scope_order_item(),
  public._store_scope_aid_board(),
  public._store_scope_deduction_note(),
  public._store_scope_only(JSONB, JSONB, TEXT[]),
  public._store_scope_from_mine(BIGINT, BIGINT),
  public._store_scope_my_campaign(BIGINT),
  public._store_scope_proxy_order(customer_orders),
  public._store_scope_other_location(BIGINT),
  public._store_scope_other_store(BIGINT);
COMMIT;
