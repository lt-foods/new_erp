-- 只讀驗收：每一列都要是「通過」
WITH want(tbl, tg) AS (VALUES
  ('store_receivables', 'trg_finance_scope_receivable'),
  ('store_receivable_payments', 'trg_finance_scope_block'),
  ('store_monthly_settlements', 'trg_finance_scope_settlement'),
  ('store_monthly_settlement_items', 'trg_finance_scope_block'),
  ('store_settlement_adjustments', 'trg_finance_scope_block'),
  ('store_settlement_disputes', 'trg_finance_scope_dispute'),
  ('transfer_items', 'trg_finance_scope_amount'),
  ('wallet_ledger', 'trg_finance_scope_wallet_ledger'),
  ('wallet_balances', 'trg_finance_scope_wallet_balance'),
  ('members', 'trg_finance_scope_member'),
  ('member_merges', 'trg_finance_scope_member_merge'),
  ('member_imports', 'trg_finance_scope_block'),
  ('purchase_requests', 'trg_finance_scope_block'),
  ('purchase_request_items', 'trg_finance_scope_block'),
  ('purchase_request_campaigns', 'trg_finance_scope_block'),
  ('purchase_request_item_campaigns', 'trg_finance_scope_block'),
  ('purchase_request_store_additions', 'trg_finance_scope_block'),
  ('purchase_orders', 'trg_finance_scope_block'),
  ('purchase_order_items', 'trg_finance_scope_block'),
  ('purchase_returns', 'trg_finance_scope_block'),
  ('purchase_return_items', 'trg_finance_scope_block'),
  ('goods_receipts', 'trg_finance_scope_block'),
  ('goods_receipt_items', 'trg_finance_scope_block'),
  ('suppliers', 'trg_finance_scope_block'),
  ('supplier_skus', 'trg_finance_scope_block'),
  ('stores', 'trg_finance_scope_block'),
  ('locations', 'trg_finance_scope_block'),
  ('picking_waves', 'trg_finance_scope_picking_wave'),
  ('picking_wave_items', 'trg_finance_scope_picking_item'),
  ('transfers', 'trg_finance_scope_transfer_delete')
)
SELECT w.tbl AS "資料表",
       CASE WHEN t.oid IS NULL THEN '沒裝到' WHEN t.tgenabled <> 'O' THEN '裝了但沒開' ELSE '通過' END AS "結果"
  FROM want w
  LEFT JOIN pg_trigger t ON t.tgname = w.tg AND t.tgrelid = to_regclass('public.' || w.tbl)
UNION ALL
SELECT '函式 12 支、外部不能直接叫',
       CASE WHEN count(*) = 12 AND bool_and(p.prosecdef)
             AND NOT bool_or(has_function_privilege('authenticated', p.oid, 'EXECUTE'))
             AND NOT bool_or(has_function_privilege('anon', p.oid, 'EXECUTE'))
            THEN '通過' ELSE '不對' END
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE '\_finance\_scope\_%'
 ORDER BY 2, 1;
