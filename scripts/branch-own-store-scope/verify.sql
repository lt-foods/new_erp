-- 只讀驗收：每一列都要是「通過」
WITH want(tbl, tg) AS (VALUES
  ('stock_movements', 'trg_store_scope_movement'),
  ('stock_balances', 'trg_store_scope_balance'),
  ('stock_balances', 'trg_store_scope_balance_delete'),
  ('transfers', 'trg_store_scope_transfer'),
  ('transfers', 'trg_store_scope_transfer_late'),
  ('transfer_items', 'trg_store_scope_transfer_item'),
  ('customer_orders', 'trg_store_scope_order'),
  ('customer_orders', 'trg_store_scope_order_carrier'),
  ('customer_orders', 'trg_store_scope_order_move'),
  ('customer_order_items', 'trg_store_scope_order_item'),
  ('mutual_aid_board', 'trg_store_scope_aid_board'),
  ('inventory_deduction_notes', 'trg_store_scope_deduction_note')
)
SELECT w.tbl || '.' || w.tg AS "項目",
       CASE WHEN t.oid IS NULL THEN '沒裝到' WHEN t.tgenabled <> 'O' THEN '裝了但沒開' ELSE '通過' END AS "結果"
  FROM want w
  LEFT JOIN pg_trigger t ON t.tgname = w.tg AND t.tgrelid = to_regclass('public.' || w.tbl)
UNION ALL
SELECT '內部函式 13 支、外部不能直接叫',
       CASE WHEN count(*) = 13
             AND NOT bool_or(has_function_privilege('authenticated', p.oid, 'EXECUTE'))
             AND NOT bool_or(has_function_privilege('anon', p.oid, 'EXECUTE'))
            THEN '通過' ELSE '不對' END
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE '\_store\_scope\_%'
   AND p.proname NOT LIKE '\_store\_scope\_other\_%'
UNION ALL
SELECT '篩選函式 2 支、寫入的人都能執行',
       CASE WHEN count(*) = 2
             AND bool_and(has_function_privilege('authenticated', p.oid, 'EXECUTE'))
             AND bool_and(has_function_privilege('anon', p.oid, 'EXECUTE'))
             AND bool_and(has_function_privilege('service_role', p.oid, 'EXECUTE'))
            THEN '通過' ELSE '不對' END
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE '\_store\_scope\_other\_%'
 ORDER BY 2, 1;
