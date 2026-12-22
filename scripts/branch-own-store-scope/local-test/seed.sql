-- 本機測試資料（全部虛構）。接在 branch-finance-scope/local-test/seed.sql 後面跑，只能跑在本機臨時庫。
-- 店：901 甲、902 乙、903 丙、900 總倉。
\set ON_ERROR_STOP on
SET client_min_messages = warning;
\set T '''11111111-1111-1111-1111-111111111111'''
\set OP '''22222222-2222-2222-2222-222222222222'''
BEGIN;
INSERT INTO skus(id,tenant_id,product_id,sku_code,status) OVERRIDING SYSTEM VALUE
SELECT v,:T,900,'K'||v,'active' FROM generate_series(910,916) v;
INSERT INTO prices(tenant_id,sku_id,scope,price,created_by,effective_from)
SELECT :T,k,sc,p,:OP,now()-interval '90 day' FROM (SELECT id FROM skus WHERE id >= 902) x(k), (VALUES ('retail',100),('branch',70)) v(sc,p);
INSERT INTO campaign_items(id,tenant_id,campaign_id,sku_id,unit_price) OVERRIDING SYSTEM VALUE
SELECT v,:T,900,v,100 FROM generate_series(911,916) v;
INSERT INTO members(id,tenant_id,member_no,name,phone,home_store_id) OVERRIDING SYSTEM VALUE
SELECT v,:T,'T'||v,'會員'||v,'09100'||v,CASE WHEN v<8100 THEN 901 WHEN v<8200 THEN 902 ELSE 903 END
  FROM (SELECT generate_series(8001,8040) UNION ALL SELECT generate_series(8101,8120) UNION ALL SELECT generate_series(8201,8205)) g(v);
SELECT rpc_wallet_topup(:T,m,1000,'cash','manual',NULL,:OP) FROM unnest(ARRAY[8001,8002,8003,8036,8101,8102]) m;
COMMIT;
BEGIN;
SELECT rpc_inbound(:T,l,s,100,50,'manual_adjust','seed',1,:OP)
  FROM unnest(ARRAY[900,901,902,903]) l, generate_series(911,916) s;
COMMIT;
BEGIN;
-- 80xx 甲店單（會員同號）、81xx 乙店單、82xx 丙店單；各 4 件 sku 911，另 2 件 sku 912
INSERT INTO customer_orders(id,tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,confirmed_at,ready_at) OVERRIDING SYSTEM VALUE
SELECT m.id,:T,'O'||m.id,900,m.home_store_id,m.id,m.home_store_id,
       CASE WHEN m.id%10 IN (1,2,3,4) THEN 'ready' ELSE 'confirmed' END,now(),CASE WHEN m.id%10 IN (1,2,3,4) THEN now() END
  FROM members m WHERE m.id BETWEEN 8001 AND 8300 AND m.id<>8040 AND m.id<>8120;
INSERT INTO customer_order_items(id,tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price,status) OVERRIDING SYSTEM VALUE
SELECT o.id*10+k,o.tenant_id,o.id,910+k,910+k,CASE k WHEN 1 THEN 4 ELSE 2 END,100,CASE WHEN o.status='ready' THEN 'ready' ELSE 'pending' END
  FROM customer_orders o, generate_series(1,2) k WHERE o.id BETWEEN 8001 AND 8300;
-- 團的貨已經派到三家店、也都收了（84x），取貨閘門要看得到
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE
SELECT 8400+k,:T,'T'||(8400+k),900,900+k,'shipped','hq_to_store',now() FROM generate_series(1,3) k;
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE
SELECT 84000+k*10+s,8400+k,910+s,300,300 FROM generate_series(1,3) k, generate_series(1,2) s;
INSERT INTO picking_waves(id,tenant_id,wave_code,wave_date,status,store_count,item_count,total_qty) OVERRIDING SYSTEM VALUE VALUES (8400,:T,'W8400',current_date,'shipped',3,6,1800);
INSERT INTO picking_wave_items(id,tenant_id,wave_id,sku_id,store_id,qty,picked_qty,campaign_id,generated_transfer_id) OVERRIDING SYSTEM VALUE
SELECT 84000+k*10+s,:T,8400,910+s,900+k,300,300,900,8400+k FROM generate_series(1,3) k, generate_series(1,2) s;
-- 待收的派貨單：85x1 → 甲、85x2 → 乙
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE
SELECT v,:T,'T'||v,900,CASE WHEN v%10=2 THEN 902 ELSE 901 END,'shipped','hq_to_store',now()
  FROM unnest(ARRAY[8501,8502,8511,8512,8521,8522,8531,8541,8551,8561]) v;
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE
SELECT v,v,913,10,10 FROM unnest(ARRAY[8501,8502,8511,8512,8521,8522,8531,8541,8551,8561]) v;
-- 甲店退貨回總倉，已出貨、總倉還沒收
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE VALUES
 (8571,:T,'T8571',901,900,'shipped','return_to_hq',now());
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE VALUES (8571,8571,913,2,2);
COMMIT;
BEGIN;
SELECT rpc_receive_transfer(t,(SELECT jsonb_agg(jsonb_build_object('transfer_item_id',id,'qty_received',qty_shipped)) FROM transfer_items WHERE transfer_id=t),:OP) FROM generate_series(8401,8403) t;
-- 已收的（給取消收貨、改收貨量、登損）
SELECT rpc_receive_transfer(8541,'[{"transfer_item_id":8541,"qty_received":10}]'::jsonb,:OP);
SELECT rpc_receive_transfer(8522,'[{"transfer_item_id":8522,"qty_received":10}]'::jsonb,:OP);
COMMIT;
BEGIN;
-- 貼文：甲店有來源單（8025）、甲店手動、乙店有來源單（8115）、乙店手動、乙店求助
SELECT rpc_post_aid_board(901,911,2,now()+interval '7 day','x',:OP,'offer',8025);
SELECT rpc_post_manual_spot(901,912,'手動貼文',5,now()+interval '7 day',100,p_operator=>:OP);
SELECT rpc_post_aid_board(902,911,2,now()+interval '7 day','x',:OP,'offer',8115);
SELECT rpc_post_manual_spot(902,912,'手動貼文',5,now()+interval '7 day',100,p_operator=>:OP);
SELECT rpc_post_aid_board(902,911,3,now()+interval '7 day','x',:OP,'request',NULL);
COMMIT;
BEGIN;
-- 待補貨的品項，甲、乙各先減抵一張
UPDATE customer_order_items SET backorder_at=now(),backorder_by=:OP WHERE id IN (80291,80301,80381,81161,81181);
SELECT rpc_create_inventory_deduction(901,900,911,'{"80381":1}'::jsonb,'測試',:OP);
SELECT rpc_create_inventory_deduction(902,900,911,'{"81181":1}'::jsonb,'測試',:OP);
COMMIT;
-- 已取貨的單（給撤銷取貨）
SELECT rpc_record_pickup(8014,ARRAY[80141,80142]::bigint[],:OP);
SELECT rpc_record_pickup(8114,ARRAY[81141,81142]::bigint[],:OP);
-- 還能取消的單、$0 的品項
UPDATE customer_orders SET status='confirmed' WHERE id IN (8007,8016,8116,8203);
UPDATE customer_order_items SET status='pending' WHERE order_id IN (8007,8016,8116,8203);
INSERT INTO customer_order_items(id,tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price,status) OVERRIDING SYSTEM VALUE VALUES (80393,:T,8039,913,913,1,0,'pending');
-- 沒付儲值金的互助單：8032→乙（已收，可退回）、8033→乙（已收，乙店開過減抵單、又撤銷取貨）、8034→乙（還沒出貨）
SELECT rpc_transfer_order_partial(8032,902,NULL,NULL,:OP,'測試','[{"sku_id":911,"qty":2}]'::jsonb,true,NULL);
SELECT rpc_transfer_order_partial(8033,902,8118,902,:OP,'測試','[{"sku_id":911,"qty":2}]'::jsonb,true,NULL);
SELECT rpc_receive_transfer(t.id,(SELECT jsonb_agg(jsonb_build_object('transfer_item_id',i.id,'qty_received',i.qty_shipped)) FROM transfer_items i WHERE i.transfer_id=t.id),:OP)
  FROM transfers t JOIN customer_orders o ON o.id=t.customer_order_id WHERE o.transferred_from_order_id IN (8032,8033);
SELECT rpc_transfer_order_partial(8034,902,NULL,NULL,:OP,'測試','[{"sku_id":911,"qty":2}]'::jsonb,false,NULL);
UPDATE customer_order_items SET backorder_at=now(),backorder_by=:OP WHERE order_id=(SELECT id FROM customer_orders WHERE transferred_from_order_id=8033);
SELECT rpc_create_inventory_deduction(902,900,911,(SELECT jsonb_object_agg(id::text,2) FROM customer_order_items WHERE order_id=(SELECT id FROM customer_orders WHERE transferred_from_order_id=8033)),'測試',:OP);
SELECT rpc_undo_pickup((SELECT id FROM customer_orders WHERE transferred_from_order_id=8033),:OP,'測試原因');
-- 舊的短收：總倉早已沖回庫存、沒有退回貨批次（該機制上線前的資料）
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE VALUES (8581,:T,'T8581',900,901,'shipped','hq_to_store',now());
INSERT INTO transfer_items(id,transfer_id,sku_id,qty_requested,qty_shipped) OVERRIDING SYSTEM VALUE VALUES (8581,8581,913,10,10);
SELECT rpc_receive_transfer(8581,'[{"transfer_item_id":8581,"qty_received":8}]'::jsonb,:OP);
SELECT rpc_resolve_transfer_item_shortage(8581,'restock_hq','x',:OP);
DELETE FROM hq_return_batches WHERE source_transfer_item_id=8581;
UPDATE stock_balances SET reserved=0 WHERE location_id=900 AND sku_id=913;
-- 丙店已有內部叫貨單
SELECT rpc_create_store_internal_order(900,903,'[{"campaign_item_id":916,"qty":1}]'::jsonb,:OP,'x');
-- LINE 記事本：甲店社群的一則貼文；96x1 新單、2 加品項、3 加到已完成單、4 自己店客人、5 還沒對到會員
-- 留言加單會自己挑頻道：既有單要在同一個頻道，才會加進那一張
UPDATE customer_orders SET channel_id=_line_note_pick_channel(:T,902) WHERE id IN (8104,8109);
SELECT rpc_record_pickup(8104,ARRAY[81041,81042]::bigint[],:OP);
INSERT INTO line_note_accounts(id,tenant_id,label) OVERRIDING SYSTEM VALUE VALUES (9600,:T,'測試帳號');
INSERT INTO line_note_communities(id,tenant_id,account_id,home_id,store_id) OVERRIDING SYSTEM VALUE VALUES (9600,:T,9600,'h9600',901);
INSERT INTO line_note_posts(id,tenant_id,community_id,campaign_id,status) OVERRIDING SYSTEM VALUE VALUES (9600,:T,9600,900,'posted');
INSERT INTO line_note_comments(id,tenant_id,post_id,line_comment_id,commenter_id,commenter_name,text,parsed,status) OVERRIDING SYSTEM VALUE
SELECT v.id,:T,9600,'c'||v.id,'u'||v.id,'留言者'||v.id,'+2',
       jsonb_build_array(jsonb_build_object('code',(SELECT code FROM _line_note_item_codes(900) WHERE sku_id=915),'qty',2)),'error'
  FROM generate_series(9601,9605) v(id);
SELECT _line_note_remember_commenter(:T,'u'||c,'留言者'||c,m,'manual')
  FROM (VALUES (9601,8120),(9602,8109),(9603,8104),(9604,8040)) v(c,m);
