-- 本機測試資料（全部虛構）。只能跑在本機臨時庫。
\set ON_ERROR_STOP on
SET client_min_messages = warning;
BEGIN;
INSERT INTO tenants(id,name) VALUES ('11111111-1111-1111-1111-111111111111','測試商戶');
INSERT INTO locations(id,tenant_id,code,name,type) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111',v.c,v.c,v.t FROM (VALUES
 (900,'WH','central_warehouse'),(901,'LA','store'),(902,'LB','store'),(903,'LC','store')) v(id,c,t);
INSERT INTO stores(id,tenant_id,code,name,location_id) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111',v.c,v.n,v.l FROM (VALUES
 (901,'SA','測試甲店',901),(902,'SB','測試乙店',902),(903,'SC','測試丙店',903)) v(id,c,n,l);
INSERT INTO line_channels(id,tenant_id,code,name,home_store_id) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111',v.c,v.c,v.s FROM (VALUES (901,'CA',901),(902,'CB',902),(903,'CC',903)) v(id,c,s);
-- 會員：a* 甲店、b* 乙店、c 丙店、n 沒設取貨店
INSERT INTO members(id,tenant_id,member_no,name,phone,home_store_id) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111','T'||v.id,'會員'||v.id,'09000'||v.id,v.s FROM (VALUES
 (9011,901),(9012,901),(9013,901),(9021,902),(9022,902),(9023,902),(9031,903),(9090,NULL)) v(id,s);
INSERT INTO products(id,tenant_id,product_code,name,status) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111','P9','測試品','active');
INSERT INTO skus(id,tenant_id,product_id,sku_code,status) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111',900,'K9','active'),(901,'11111111-1111-1111-1111-111111111111',900,'K91','active');
INSERT INTO suppliers(id,tenant_id,code,name) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111','V9','測試供應商');
INSERT INTO supplier_skus(tenant_id,supplier_id,sku_id,default_unit_cost,is_preferred) VALUES ('11111111-1111-1111-1111-111111111111',900,900,50,true);
INSERT INTO prices(tenant_id,sku_id,scope,price,created_by,effective_from)
SELECT '11111111-1111-1111-1111-111111111111',k,sc,p,'22222222-2222-2222-2222-222222222222',now()-interval '90 day' FROM unnest(ARRAY[900,901]) k, (VALUES ('retail',100),('branch',70)) v(sc,p);
INSERT INTO group_buy_campaigns(id,tenant_id,campaign_no,name,status,start_at,end_at,created_at) OVERRIDING SYSTEM VALUE VALUES
 (900,'11111111-1111-1111-1111-111111111111','G900','測試團','open',now()-interval '3 day',now()+interval '3 day',now()-interval '3 day');
INSERT INTO campaign_items(id,tenant_id,campaign_id,sku_id,unit_price) OVERRIDING SYSTEM VALUE VALUES (900,'11111111-1111-1111-1111-111111111111',900,900,100);
-- 儲值金：每人先存 1000
SELECT rpc_wallet_topup('11111111-1111-1111-1111-111111111111',m,1000,'cash','manual',NULL,'22222222-2222-2222-2222-222222222222')
  FROM unnest(ARRAY[9011,9012,9013,9021,9022,9023,9031,9090]) m;
COMMIT;

BEGIN;
-- 訂單：id、取貨店、會員、狀態
INSERT INTO customer_orders(id,tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,confirmed_at) OVERRIDING SYSTEM VALUE
SELECT v.id,'11111111-1111-1111-1111-111111111111','O'||v.id,CASE WHEN v.id=9101 THEN 900 ELSE 900 END,900+v.ch,v.m,v.s,'confirmed',now() FROM (VALUES
 (9101,1,9011,901),   -- 甲店單、甲店會員
 (9102,2,9021,901),   -- 甲店單、乙店會員
 (9103,2,9022,902),   -- 乙店單、乙店會員
 (9104,3,9011,902),   -- 乙店單、甲店會員
 (9105,3,9022,901),   -- 甲店單、乙店會員（要撤銷取貨）
 (9106,2,9023,901),   -- 甲店單、乙店會員（要取消再復原）
 (9107,3,9012,901)    -- 甲店單、甲店會員（會跟著搬店）
 ) v(id,ch,m,s);
INSERT INTO customer_order_items(id,tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price) OVERRIDING SYSTEM VALUE
SELECT o.id*10,o.tenant_id,o.id,900,900,2,100 FROM customer_orders o WHERE o.id BETWEEN 9101 AND 9107;
COMMIT;

BEGIN;
-- 庫存
SELECT rpc_inbound('11111111-1111-1111-1111-111111111111',l,900,100,50,'manual_adjust','seed',1,'22222222-2222-2222-2222-222222222222')
  FROM unnest(ARRAY[900,901,902]) l;
-- 已付款的單
SELECT rpc_wallet_pay_order(o,200,'22222222-2222-2222-2222-222222222222') FROM unnest(ARRAY[9103,9105,9106]) o;
COMMIT;

BEGIN;
-- 互助：甲店的單轉給乙店。9201＝甲店原單 → 9202（乙店客人、還沒到、已付 200）；9203 → 9204（已收到、可退回）
INSERT INTO customer_orders(id,tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,confirmed_at) OVERRIDING SYSTEM VALUE VALUES
 (9201,'11111111-1111-1111-1111-111111111111','O9201',900,901,9012,901,'transferred_out',now()),
 (9203,'11111111-1111-1111-1111-111111111111','O9203',900,901,9013,901,'transferred_out',now());
INSERT INTO customer_orders(id,tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,confirmed_at,transferred_from_order_id) OVERRIDING SYSTEM VALUE VALUES
 (9202,'11111111-1111-1111-1111-111111111111','G900-TF0001',900,902,9021,902,'confirmed',now(),9201),
 (9204,'11111111-1111-1111-1111-111111111111','G900-TF0002',900,902,9023,902,'confirmed',now(),9203);
UPDATE customer_orders SET transferred_to_order_id=9202 WHERE id=9201;
UPDATE customer_orders SET transferred_to_order_id=9204 WHERE id=9203;
INSERT INTO customer_order_items(id,tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price,source,status) OVERRIDING SYSTEM VALUE VALUES
 (92010,'11111111-1111-1111-1111-111111111111',9201,900,900,2,100,'manual','pending'),
 (92030,'11111111-1111-1111-1111-111111111111',9203,900,900,2,100,'manual','pending'),
 (92020,'11111111-1111-1111-1111-111111111111',9202,900,900,2,100,'aid_transfer','pending'),
 (92040,'11111111-1111-1111-1111-111111111111',9204,900,900,2,100,'aid_transfer','pending');
SELECT rpc_wallet_pay_order(o,200,'22222222-2222-2222-2222-222222222222') FROM unnest(ARRAY[9202,9204]) o;
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,customer_order_id,received_at,shipped_at) OVERRIDING SYSTEM VALUE VALUES
 (9204,'11111111-1111-1111-1111-111111111111','T9204',901,902,'received','store_to_store',9204,now(),now());
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped,qty_received) OVERRIDING SYSTEM VALUE VALUES (9204,9204,900,2,2,2);
UPDATE customer_orders SET status='ready' WHERE id=9204;
COMMIT;

BEGIN;
-- 總倉→甲店／乙店 的派貨單（已出貨）；內部調撥草稿
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE VALUES
 (9301,'11111111-1111-1111-1111-111111111111','T9301',900,901,'shipped','hq_to_store',now()),
 (9302,'11111111-1111-1111-1111-111111111111','T9302',900,902,'shipped','hq_to_store',now()),
 (9303,'11111111-1111-1111-1111-111111111111','T9303',901,902,'draft','store_to_store',NULL),
 (9304,'11111111-1111-1111-1111-111111111111','T9304',902,903,'draft','store_to_store',NULL),
 (9305,'11111111-1111-1111-1111-111111111111','T9305',900,901,'draft','hq_to_store',NULL);
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped,description,estimated_amount) OVERRIDING SYSTEM VALUE VALUES
 (9301,9301,900,10,10,NULL,NULL),(9302,9302,900,10,10,NULL,NULL),(9303,9303,900,1,0,'測試物',100),(9304,9304,900,1,0,'測試物',100),(9305,9305,900,1,0,NULL,NULL);
-- 撿貨單：9401 草稿（甲店 4 件＝9101+9107、乙店 2 件）；9402 短收重派草稿
INSERT INTO picking_waves(id,tenant_id,wave_code,wave_date,status,store_count,item_count,total_qty) OVERRIDING SYSTEM VALUE VALUES
 (9401,'11111111-1111-1111-1111-111111111111','W9401',current_date,'draft',2,2,6),
 (9402,'11111111-1111-1111-1111-111111111111','W9402',current_date,'draft',1,1,1);
INSERT INTO picking_wave_items(id,tenant_id,wave_id,sku_id,store_id,qty,campaign_id) OVERRIDING SYSTEM VALUE VALUES
 (9401,'11111111-1111-1111-1111-111111111111',9401,900,901,4,900),
 (9402,'11111111-1111-1111-1111-111111111111',9401,900,902,2,900),
 (9403,'11111111-1111-1111-1111-111111111111',9402,900,901,1,NULL);
COMMIT;

BEGIN;
-- 月結：甲店 sent／confirmed、乙店 sent
INSERT INTO store_monthly_settlements(id,tenant_id,settlement_month,store_id,payable_amount,status,sent_at) OVERRIDING SYSTEM VALUE VALUES
 (9501,'11111111-1111-1111-1111-111111111111','2026-11-01',901,5000,'sent',now()),
 (9502,'11111111-1111-1111-1111-111111111111','2026-11-01',902,6000,'sent',now()),
 (9503,'11111111-1111-1111-1111-111111111111','2026-10-01',901,4000,'sent',now()),
 (9504,'11111111-1111-1111-1111-111111111111','2026-10-01',902,4500,'sent',now()),
 (9505,'11111111-1111-1111-1111-111111111111','2026-09-01',901,3000,'draft',NULL);
INSERT INTO store_monthly_settlement_items(id,tenant_id,settlement_id,transfer_id,transfer_item_id,sku_id,qty_received,received_at) OVERRIDING SYSTEM VALUE VALUES
 (9501,'11111111-1111-1111-1111-111111111111',9501,9301,9301,900,10,now()),
 (9502,'11111111-1111-1111-1111-111111111111',9502,9302,9302,900,10,now());
SELECT rpc_confirm_store_monthly_settlement(9503,'22222222-2222-2222-2222-222222222222'), rpc_confirm_store_monthly_settlement(9504,'22222222-2222-2222-2222-222222222222');
INSERT INTO store_receivables(id,tenant_id,receivable_no,store_id,source_type,bill_date,due_date,amount) OVERRIDING SYSTEM VALUE VALUES
 (9550,'11111111-1111-1111-1111-111111111111','AR9550',901,'manual',current_date,current_date,777);
-- 採購
INSERT INTO purchase_requests(id,tenant_id,pr_no,created_by,status) OVERRIDING SYSTEM VALUE VALUES (9601,'11111111-1111-1111-1111-111111111111','PR9601','22222222-2222-2222-2222-222222222222','draft');
INSERT INTO purchase_request_items(id,pr_id,sku_id,qty_requested) OVERRIDING SYSTEM VALUE VALUES (9601,9601,900,1);
INSERT INTO purchase_orders(id,tenant_id,po_no,supplier_id,dest_location_id,created_by,status) OVERRIDING SYSTEM VALUE VALUES (9601,'11111111-1111-1111-1111-111111111111','PO9601',900,900,'22222222-2222-2222-2222-222222222222','draft');
INSERT INTO purchase_order_items(id,po_id,sku_id,qty_ordered,unit_cost) OVERRIDING SYSTEM VALUE VALUES (9601,9601,900,1,50);
INSERT INTO goods_receipts(id,tenant_id,gr_no,po_id,supplier_id,dest_location_id,received_by) OVERRIDING SYSTEM VALUE VALUES (9601,'11111111-1111-1111-1111-111111111111','GR9601',9601,900,900,'22222222-2222-2222-2222-222222222222');
INSERT INTO goods_receipt_items(id,gr_id,sku_id,qty_received,unit_cost) OVERRIDING SYSTEM VALUE VALUES (9601,9601,900,1,50);
INSERT INTO member_imports(id,tenant_id,batch_id,row_index,raw_data,source,resolved_member_id) OVERRIDING SYSTEM VALUE VALUES (9701,'11111111-1111-1111-1111-111111111111','B1',1,'{}','lele',9011);
COMMIT;

BEGIN;
-- 9306：甲店已收貨、有短少、總倉已開重派草稿（取消收貨時要連帶作廢 9402）
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE VALUES
 (9306,'11111111-1111-1111-1111-111111111111','T9306',900,901,'shipped','hq_to_store',now()),
 (9307,'11111111-1111-1111-1111-111111111111','T9307',900,901,'shipped','hq_to_store',now());
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE VALUES (9306,9306,901,5,5),(9307,9307,900,2,2);
UPDATE transfers SET customer_order_id=9105 WHERE id=9307;
COMMIT;
SELECT rpc_receive_transfer(9306,'[{"transfer_item_id":9306,"qty_received":4}]'::jsonb,'22222222-2222-2222-2222-222222222222');
SELECT rpc_receive_transfer(9307,'[{"transfer_item_id":9307,"qty_received":2}]'::jsonb,'22222222-2222-2222-2222-222222222222');
UPDATE transfer_items SET shortage_resolution='redispatch',shortage_redispatch_wave_id=9402 WHERE id=9306;
SELECT rpc_record_pickup(9105,ARRAY[91050]::bigint[],'22222222-2222-2222-2222-222222222222');
-- 9106：付過款後取消（儲值金已退），等著復原
SELECT rpc_cancel_aid_order(9106,'測試','22222222-2222-2222-2222-222222222222');

BEGIN;
-- 會員搬店的其他三種走法：9014 整列換店、9015 併進對方已有的那一列、9016 另開一列；9017 貨已在店、走空中轉
INSERT INTO members(id,tenant_id,member_no,name,phone,home_store_id) OVERRIDING SYSTEM VALUE
SELECT v,'11111111-1111-1111-1111-111111111111','T'||v,'會員'||v,'09000'||v,901 FROM unnest(ARRAY[9014,9015,9016,9017]) v;
INSERT INTO skus(id,tenant_id,product_id,sku_code,status) OVERRIDING SYSTEM VALUE
SELECT v,'11111111-1111-1111-1111-111111111111',900,'K'||v,'active' FROM unnest(ARRAY[902,903,904,905]) v;
INSERT INTO campaign_items(id,tenant_id,campaign_id,sku_id,unit_price) OVERRIDING SYSTEM VALUE
SELECT v,'11111111-1111-1111-1111-111111111111',900,v,100 FROM unnest(ARRAY[902,903,904,905]) v;
INSERT INTO customer_orders(id,tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,confirmed_at) OVERRIDING SYSTEM VALUE
SELECT v+97,'11111111-1111-1111-1111-111111111111','O'||(v+97),900,901,v,901,'confirmed',now() FROM unnest(ARRAY[9014,9015,9016,9017]) v;
INSERT INTO customer_order_items(id,tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price) OVERRIDING SYSTEM VALUE
SELECT (v+97)*10,'11111111-1111-1111-1111-111111111111',v+97,v-8112,v-8112,3,100 FROM unnest(ARRAY[9014,9015,9016,9017]) v;
INSERT INTO picking_waves(id,tenant_id,wave_code,wave_date,status,store_count,item_count,total_qty) OVERRIDING SYSTEM VALUE VALUES
 (9403,'11111111-1111-1111-1111-111111111111','W9403',current_date,'draft',2,4,12);
INSERT INTO picking_wave_items(id,tenant_id,wave_id,sku_id,store_id,qty,campaign_id) OVERRIDING SYSTEM VALUE VALUES
 (9411,'11111111-1111-1111-1111-111111111111',9403,902,901,3,900),
 (9412,'11111111-1111-1111-1111-111111111111',9403,903,901,3,900),
 (9413,'11111111-1111-1111-1111-111111111111',9403,903,902,1,900),
 (9414,'11111111-1111-1111-1111-111111111111',9403,904,901,5,900);
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at,customer_order_id) OVERRIDING SYSTEM VALUE VALUES
 (9308,'11111111-1111-1111-1111-111111111111','T9308',900,901,'shipped','hq_to_store',now(),9114);
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE VALUES (9308,9308,905,3,3);
-- 甲店自己開的團
INSERT INTO group_buy_campaigns(id,tenant_id,campaign_no,name,status,start_at,end_at,owner_store_id) OVERRIDING SYSTEM VALUE VALUES
 (901,'11111111-1111-1111-1111-111111111111','G901','甲店自開團','open',now()-interval '1 day',now()+interval '1 day',901);
INSERT INTO campaign_items(id,tenant_id,campaign_id,sku_id,unit_price) OVERRIDING SYSTEM VALUE VALUES (910,'11111111-1111-1111-1111-111111111111',901,905,100);
COMMIT;
UPDATE customer_orders SET status='shipping' WHERE id=9114;
SELECT rpc_receive_transfer(9308,'[{"transfer_item_id":9308,"qty_received":3}]'::jsonb,'22222222-2222-2222-2222-222222222222');
