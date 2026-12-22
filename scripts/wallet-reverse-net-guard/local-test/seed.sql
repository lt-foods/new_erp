-- 本機測試資料（全部虛構）。只能跑在本機臨時庫。
\set ON_ERROR_STOP on
SET client_min_messages = warning;
BEGIN;
INSERT INTO tenants(id,name) VALUES ('11111111-1111-1111-1111-111111111111','測試商戶');
INSERT INTO locations(id,tenant_id,code,name,type) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111',v.c,v.c,v.t FROM (VALUES
 (900,'WH','central_warehouse'),(901,'LA','store'),(902,'LB','store')) v(id,c,t);
INSERT INTO stores(id,tenant_id,code,name,location_id) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111',v.c,v.n,v.l FROM (VALUES
 (901,'SA','測試甲店',901),(902,'SB','測試乙店',902)) v(id,c,n,l);
INSERT INTO line_channels(id,tenant_id,code,name,home_store_id) OVERRIDING SYSTEM VALUE
 VALUES (901,'11111111-1111-1111-1111-111111111111','CA','CA',901);
-- 訂單 2001～2060 各配一位會員 1001～1060（1050 以後的會員是乙店，訂單仍在甲店）
INSERT INTO members(id,tenant_id,member_no,name,phone,home_store_id) OVERRIDING SYSTEM VALUE
SELECT 1000+i,'11111111-1111-1111-1111-111111111111','T'||i,'會員'||i,'09000'||(1000+i),CASE WHEN i>=50 THEN 902 ELSE 901 END
  FROM generate_series(1,60) i;
-- 合併目標
INSERT INTO members(id,tenant_id,member_no,name,phone,home_store_id) OVERRIDING SYSTEM VALUE
SELECT 1900+i,'11111111-1111-1111-1111-111111111111','R'||i,'本尊'||i,'09001'||(1000+i),901 FROM generate_series(1,60) i;
INSERT INTO products(id,tenant_id,product_code,name,status) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111','P9','測試品','active');
INSERT INTO skus(id,tenant_id,product_id,sku_code,status) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111',900,'K9','active');
INSERT INTO group_buy_campaigns(id,tenant_id,campaign_no,name,status,start_at,end_at) OVERRIDING SYSTEM VALUE VALUES
 (900,'11111111-1111-1111-1111-111111111111','G900','測試團','open',now()-interval '3 day',now()+interval '3 day');
INSERT INTO campaign_items(id,tenant_id,campaign_id,sku_id,unit_price) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111',900,900,100);
SELECT rpc_wallet_topup('11111111-1111-1111-1111-111111111111',id,1000,'cash','manual',NULL,'22222222-2222-2222-2222-222222222222') FROM members;
INSERT INTO customer_orders(id,tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,confirmed_at) OVERRIDING SYSTEM VALUE
SELECT 2000+i,'11111111-1111-1111-1111-111111111111','O'||i,900,901,1000+i,901,'confirmed',now() FROM generate_series(1,60) i;
INSERT INTO customer_order_items(id,tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price) OVERRIDING SYSTEM VALUE
SELECT 20000+i,'11111111-1111-1111-1111-111111111111',2000+i,900,900,2,100 FROM generate_series(1,60) i;
SELECT rpc_inbound('11111111-1111-1111-1111-111111111111',901,900,100,50,'manual_adjust','seed',1,'22222222-2222-2222-2222-222222222222');
COMMIT;
BEGIN;
-- 2006：貨到店、付款、取貨完成（給撤銷取貨用）
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at,customer_order_id) OVERRIDING SYSTEM VALUE VALUES
 (9001,'11111111-1111-1111-1111-111111111111','T9001',900,901,'shipped','hq_to_store',now(),2006);
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE VALUES (9001,9001,900,2,2);
-- 2008：由 2060 轉出、貨已到店的互助單（給退回用）
UPDATE customer_orders SET status='transferred_out', pickup_store_id=902, transferred_to_order_id=2008 WHERE id=2060;
UPDATE customer_orders SET transferred_from_order_id=2060, order_no='G900-TF0001' WHERE id=2008;
UPDATE customer_order_items SET source='aid_transfer' WHERE order_id=2008;
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,customer_order_id,received_at,shipped_at) OVERRIDING SYSTEM VALUE VALUES
 (9002,'11111111-1111-1111-1111-111111111111','T9002',902,901,'received','store_to_store',2008,now(),now());
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped,qty_received) OVERRIDING SYSTEM VALUE VALUES (9002,9002,900,2,2,2);
COMMIT;
SELECT rpc_wallet_pay_order(o,200,'22222222-2222-2222-2222-222222222222') FROM unnest(ARRAY[2006,2008]) o;
SELECT rpc_receive_transfer(9001,'[{"transfer_item_id":9001,"qty_received":2}]'::jsonb,'22222222-2222-2222-2222-222222222222');
SELECT rpc_record_pickup(2006,ARRAY[20006]::bigint[],'22222222-2222-2222-2222-222222222222');
UPDATE customer_orders SET status='ready' WHERE id=2008;
-- 2013：付過款、狀態是已取消、沒有退款紀錄
SELECT rpc_wallet_pay_order(2013,200,'22222222-2222-2222-2222-222222222222');
UPDATE customer_orders SET status='cancelled', cancelled_at=now() WHERE id=2013;

-- ---------- 測試小工具 ----------
CREATE SCHEMA t;
-- 執行一句；成功回 OK，被擋回錯誤訊息
CREATE FUNCTION t.try(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLERRM; END $$;
-- 這張訂單第 n 筆某類型流水的 id（負數＝倒數第 n 筆）
CREATE FUNCTION t.lid(p_order bigint, p_type text, n int) RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
  SELECT id FROM (SELECT id, row_number() OVER (ORDER BY id) a, row_number() OVER (ORDER BY id DESC) d
                    FROM wallet_ledger WHERE source_type='customer_order' AND source_id=p_order AND type=p_type) x
   WHERE (n>0 AND a=n) OR (n<0 AND d=-n) $$;
CREATE FUNCTION t.rev(p_id bigint) RETURNS bigint LANGUAGE sql AS $$
  SELECT rpc_wallet_reverse('11111111-1111-1111-1111-111111111111',p_id,'測試沖銷原因','22222222-2222-2222-2222-222222222222') $$;
-- 訂單淨扣款｜訂單已付｜付款狀態
CREATE FUNCTION t.sum(p_order bigint) RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
  SELECT trim_scale(COALESCE((SELECT -SUM(w.change) FROM wallet_ledger w JOIN wallet_ledger o ON o.id=COALESCE(w.reverses,w.id)
           WHERE o.source_type='customer_order' AND o.source_id=p_order AND o.type IN ('spend','refund')),0))
         ||'|'||trim_scale(wallet_paid_amount)||'|'||payment_status FROM customer_orders WHERE id=p_order $$;
-- 全部相關紀錄（id 換成順位、不含時間），用來比舊版新版逐字相同、以及擋下後沒動
CREATE FUNCTION t.dump(p_member bigint, p_order bigint) RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
  WITH l AS (SELECT w.*, row_number() OVER (ORDER BY id) n FROM wallet_ledger w WHERE member_id=p_member)
  SELECT concat_ws(' # ',
    (SELECT balance||'/'||version FROM wallet_balances WHERE member_id=p_member),
    (SELECT string_agg(concat_ws(',',n,change,balance_after,type,source_type,source_id,(SELECT x.n FROM l x WHERE x.id=l.reverses),reason,operator_id),';' ORDER BY n) FROM l),
    (SELECT concat_ws(',',status,wallet_paid_amount,payment_status,paid_at IS NOT NULL,updated_by) FROM customer_orders WHERE id=p_order),
    (SELECT string_agg(concat_ws(',',action,before_value-'reversing_ledger_id',after_value-'new_ledger_id',
              (SELECT x.n FROM l x WHERE x.id=(before_value->>'reversing_ledger_id')::bigint),
              (SELECT x.n FROM l x WHERE x.id=(after_value->>'new_ledger_id')::bigint),reason,operator_id),';' ORDER BY id)
       FROM member_audit_log WHERE entity_type='wallet' AND entity_id=p_member)) $$;
GRANT USAGE ON SCHEMA t TO authenticated;
