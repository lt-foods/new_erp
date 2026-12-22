#!/usr/bin/env python3
"""分店帳號「只能動自己店」（20261222000600）的本機測試。只連本機臨時庫，不連任何遠端。

  python build.py --psql <psql.exe> --port 58436 --db nerp --upto 20261222000400
  python run.py   --psql <psql.exe> --port 58436 --template nerp

template 是「已套完全部舊 migration（含第一、二批）、還沒套 20261222000600、沒有資料」的庫。
單一動作的案例：一個案例一筆交易，做完就退回；前置狀態都在 seed 先提交好。
完整流程（flows.py）：每一步各自提交，跑完比對整個資料庫每一張表。
臨時庫要關掉 autovacuum（-c autovacuum=off）：既有函式有沒寫排序的整批寫入，背景整理會讓流水號
給的先後不同，跟這支 migration 無關，但比對會出現假的差異。
"""
import argparse, json, os, pathlib, queue, re, sys
from concurrent.futures import ThreadPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
FIN = ROOT / 'scripts/branch-finance-scope/local-test'
sys.path.insert(0, str(HERE))
import importlib.util
_s = importlib.util.spec_from_file_location('fscope', FIN / 'run.py'); fin = importlib.util.module_from_spec(_s); _s.loader.exec_module(fin)
from flows import *
MIG = pathlib.Path(os.environ.get('OSCOPE_MIGRATION') or ROOT / 'supabase/migrations/20261222000600_branch_own_store_ops.sql')
ROLLBACK = HERE.parent / 'rollback.sql'; VERIFY = HERE.parent / 'verify.sql'
T = fin.T
fin.ACTORS['甲乙兩店店長'] = ('authenticated', fin.claims('store_manager', [fin.A, fin.B]))
HQ = fin.HQ

C = []
def case(name, sql, expect=None, check=None, who='甲店長'): C.append((name, who, sql, expect, check))
RCV, TRF, ORD, STK, BRD, IDN = '收貨地不是你的店', '不能這樣處理這張調撥單', '分店帳號只能處理自己店的訂單', '只能異動自己店的庫存', '只能發佈、修改或關閉自己店的互助貼文', '只能開立或修改自己店的庫存減抵單'

# ---------- 收貨 ----------
case('收貨：自己店', recv(8501), None, "SELECT status='received' FROM transfers WHERE id=8501")
case('收貨：自己店（店員）', recv(8501), who='甲店員')
case('收貨：別家店', recv(8502), RCV)
case('收貨：別家店（店員）', recv(8502), RCV, who='甲店員')
case('收貨：總倉的退貨', f"SELECT rpc_receive_transfer(8571,NULL,{OP})", RCV)
case('收貨：整批裡夾別家店，只收自己的', f"SELECT rpc_receive_transfer_batch(ARRAY[8501,8502]::bigint[],{OP},NULL,true)", None,
     "SELECT (SELECT status FROM transfers WHERE id=8501)='received' AND (SELECT status FROM transfers WHERE id=8502)='shipped' AND (SELECT on_hand FROM stock_balances WHERE location_id=902 AND sku_id=913)=110 AND NOT EXISTS(SELECT 1 FROM transfer_items WHERE transfer_id=8502 AND qty_received<>0)")
case('取消收貨：自己店', unrecv(8541))
case('取消收貨：別家店', unrecv(8522), RCV)
case('改收貨數量：自己店', f"SELECT rpc_adjust_received_transfer(8541,'[{{\"transfer_item_id\":8541,\"qty_received\":9}}]'::jsonb,{OP},'x')")
case('改收貨數量：別家店', f"SELECT rpc_adjust_received_transfer(8522,'[{{\"transfer_item_id\":8522,\"qty_received\":9}}]'::jsonb,{OP},'x')", RCV)
case('登損：自己店', f"SELECT rpc_register_damage(8541,1,'破損',{OP})")
case('登損：別家店', f"SELECT rpc_register_damage(8522,1,'破損',{OP})", RCV)
case('退回派貨：自己店', f"SELECT rpc_reject_transfer(8501,'測試原因',{OP})")
case('退回派貨：別家店', f"SELECT rpc_reject_transfer(8502,'測試原因',{OP})", TRF)
case('退回派貨：總倉才能決定的退貨', f"SELECT rpc_reject_transfer(8571,'測試原因',{OP})", TRF)
case('收貨：別家店手動分配', f"SELECT rpc_receive_transfer_manual(ARRAY[8502]::bigint[],{OP},ARRAY[]::bigint[])", RCV)
case('總倉動作：收到總倉（整批）', f"SELECT rpc_transfer_arrive_at_hq_batch(ARRAY[8571]::bigint[],900,{OP})", None, "SELECT status='shipped' FROM transfers WHERE id=8571")
case('總倉動作：分配出貨（整批）', f"UPDATE transfers SET status='draft' WHERE false; SELECT rpc_transfer_distribute_batch(ARRAY[9305]::bigint[],900,{OP})", None, "SELECT status='draft' FROM transfers WHERE id=9305")
case('總倉動作：直接改成已出貨', "RAW UPDATE transfers SET status='shipped' WHERE id=9305", TRF)
case('調撥：改收貨地成自己店', "RAW UPDATE transfers SET dest_location=901 WHERE id=8502", '不能更改調撥單的出貨地或收貨地')
case('調撥：改別家店的備註', "RAW UPDATE transfers SET notes='x' WHERE id=8502", '不是你店裡的')
case('調撥：從別家店開單', f"RAW INSERT INTO transfers(tenant_id,transfer_no,source_location,dest_location,status,transfer_type) VALUES ({T},'X',902,901,'shipped','store_to_store')", '只能從自己店出貨')
case('調撥：從總倉開單給自己', f"RAW INSERT INTO transfers(tenant_id,transfer_no,source_location,dest_location,status,transfer_type) VALUES ({T},'X',900,901,'shipped','hq_to_store')", '只能從自己店出貨')
case('調撥：憑空開一張已收的店對店', f"RAW INSERT INTO transfers(tenant_id,transfer_no,source_location,dest_location,status,transfer_type) VALUES ({T},'X',902,901,'received','store_to_store')", '只能從自己店出貨')
case('調撥：從自己店開單', f"RAW INSERT INTO transfers(tenant_id,transfer_no,source_location,dest_location,status,transfer_type) VALUES ({T},'X',901,902,'shipped','store_to_store')")
case('調撥明細：改別家店收貨量', "RAW UPDATE transfer_items SET qty_received=1 WHERE id=8502", RCV)
case('調撥明細：搬到別張單', "RAW UPDATE transfer_items SET transfer_id=8501 WHERE id=8502", '搬到別張單')

# ---------- 庫存 ----------
def inb(l, typ="'manual_adjust','x',1"): return f"SELECT rpc_inbound({T},{l},916,1,50,{typ},{OP})"
def outb(l, typ="'manual_adjust','x',1"): return f"SELECT rpc_outbound({T},{l},916,1,{typ},{OP})"
case('入庫：自己店', inb(901)); case('出庫：自己店', outb(901))
for l, n in ((902, '別家店'), (900, '總倉')):
    case(f'入庫：{n}', inb(l), STK); case(f'出庫：{n}', outb(l), STK)
    case(f'入庫：{n}、自稱是調撥', inb(l, "'transfer_in','transfer',8502"), STK)
    case(f'出庫：{n}、自稱是調撥', outb(l, "'transfer_out','transfer',8501"), STK)
case('出庫：別家店、掛已取消的調撥', f"RAW UPDATE transfers SET status='cancelled' WHERE id=8501; SELECT rpc_inbound({T},900,913,11,50,'transfer_cancel','transfer',8501,{OP})", STK)
case('庫存餘額：直接改別家店', "RAW UPDATE stock_balances SET on_hand=1 WHERE location_id=902 AND sku_id=916", STK)
case('庫存餘額：直接刪別家店', "RAW DELETE FROM stock_balances WHERE location_id=902 AND sku_id=916", STK)
case('新增庫存：別家店', f"SELECT rpc_add_stock_by_product(902,916,5,'測試原因',{OP})", '')

# ---------- 訂單 ----------
def new(m, s): return f"SELECT rpc_create_customer_orders_capped(900,{s},'[{{\"member_id\":{m},\"pickup_store_id\":{s},\"nickname\":\"x\",\"items\":[{{\"campaign_item_id\":914,\"qty\":2}}]}}]')"
case('新增訂單：自己店取貨', new(8040, 901))
case('新增訂單：自己店取貨、別家店會員', new(8120, 901))
NEWORD = '只能新增自己店取貨的訂單'
# 代客下單：取貨店＝客人現在的取貨店，只能往上加
def prox(rows): return "SELECT rpc_create_customer_orders_capped(900,902,'[" + ','.join(f'{{"member_id":{m},"pickup_store_id":{s},"nickname":"代客","items":[{{"campaign_item_id":{ci},"qty":{q}}}]}}' for m, s, ci, q in rows) + "]')"
def ordr(cols='', vals='', m=8120, s=902): return f"RAW INSERT INTO customer_orders(tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id{cols}) VALUES ({T},'X',900,902,{m},{s}{vals})"
def item(o, price=100, cols='', vals='', ci=915, sku=915): return f"RAW INSERT INTO customer_order_items(tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price{cols}) VALUES ({T},{o},{ci},{sku},1,{price}{vals})"
case('代客下單：開到客人的取貨店', prox([(8120, 902, 914, 2)]), None, "SELECT (SELECT status||pickup_store_id FROM customer_orders WHERE member_id=8120)='pending902'")
case('代客下單：開到客人的取貨店（店員）', prox([(8120, 902, 914, 2)]), who='甲店員')
case('代客下單：開到第三家店', prox([(8120, 903, 914, 2)]), NEWORD)
case('代客下單：自己店客人開到別家店', new(8040, 902), NEWORD)
case('代客下單：整批夾自己店與別家店', prox([(8040, 901, 914, 1), (8120, 902, 914, 2), (8116, 902, 911, 1)]), None, "SELECT count(*)=2 FROM customer_orders WHERE member_id IN (8040,8120)")
case('代客下單：整批裡有一位取貨店不對，整批不送', prox([(8120, 902, 914, 2), (8040, 902, 914, 1)]), NEWORD)
case('代客加單：加品項', prox([(8116, 902, 915, 1)]), None, "SELECT unit_price=100 AND qty=1 FROM customer_order_items WHERE order_id=8116 AND sku_id=915")
case('代客加單：加數量', prox([(8116, 902, 911, 3)]), None, "SELECT qty=7 FROM customer_order_items WHERE id=81161")
case('代客加單：重開已完成的單', prox([(8114, 902, 915, 1)]), None, "SELECT status='partially_completed' AND completed_at IS NULL FROM customer_orders WHERE id=8114")
case('代客加單：把客人的單改到第三家店', prox([(8116, 903, 915, 1)]), ORD)
case('代客加單：自己店客人的既有單改到別家店', prox([(8016, 902, 915, 1)]).replace('900,902', '900,901'), '不能直接改到別家店取貨')
for n, c, v in (('已確認', ',status', ",'confirmed'"), ('已完成', ',status', ",'completed'"), ('可取貨', ',status', ",'ready'"), ('帶儲值金已付', ',wallet_paid_amount', ',50'),
                ('已付款', ',payment_status', ",'paid'"), ('帶付款時間', ',paid_at', ',now()'), ('帶折扣', ',discount_amount', ',10'), ('帶完成時間', ',completed_at', ',now()'),
                ('抵減單', ',order_kind', ",'offset'"), ('帶備註', ',notes', ",'x'"), ('掛互助貼文', ',aid_board_id', f',{BOARD(902)}')):
    case(f'代客下單：直接新增、{n}', ordr(c, v), NEWORD)
case('代客下單：直接新增、一般單', ordr())
case('代客加單：直接加品項、價錢跟團不同', item(8116, 90), ORD)
case('代客加單：直接加品項、已取貨', item(8116, 100, ',status', ",'picked_up'"), ORD)
case('代客加單：直接加品項、標成贈品', item(8116, 100, ',is_gift', ',true'), ORD)
case('代客加單：直接加品項、帶折扣', item(8116, 100, ',discount_amount', ',10'), ORD)
case('代客加單：直接加品項、商品跟團品項對不上', item(8116, 100, sku=914), ORD)
case('代客下單：新單直接加別的價錢', ordr() + ';' + item('currval(\'customer_orders_id_seq\')', 1)[4:], ORD)
case('代客加單：減量', "RAW UPDATE customer_order_items SET qty=1 WHERE id=81161", ORD)
case('代客加單：加量順便改價', "RAW UPDATE customer_order_items SET qty=9,unit_price=1 WHERE id=81161", ORD)
case('代客加單：加量順便改狀態', "RAW UPDATE customer_order_items SET qty=9,status='cancelled' WHERE id=81161", ORD)
case('代客加單：沒加東西就重開已完成的單', "RAW UPDATE customer_orders SET status='partially_completed',completed_at=NULL WHERE id=8114", ORD)
case('代客加單：加了品項，重開時順便清掉備註', "RAW UPDATE customer_orders SET notes='舊備註' WHERE false;" + item(8114)[4:] + "; UPDATE customer_orders SET status='partially_completed',completed_at=NULL,notes=NULL WHERE id=8114", ORD)
case('代客加單：直接改狀態', "RAW UPDATE customer_orders SET status='cancelled' WHERE id=8116", ORD)
case('代客加單：直接改備註', "RAW UPDATE customer_orders SET notes='x' WHERE id=8116", ORD)
case('代客加單：對方的互助轉入單', "RAW UPDATE customer_order_items SET qty=9 WHERE order_id=9202", ORD, who='丙店長')
# LINE 記事本留言加單
fin.ACTORS['記事本店長'] = ('authenticated', json.dumps({**(_c := json.loads(fin.claims('store_manager', [fin.A]))), 'app_metadata': {**_c['app_metadata'], 'perms': ['line_notes_view']}}, ensure_ascii=False))
def noted(m, old=None): return f"SELECT count(*)=1 AND {f'min(o.id)={old}' if old else 'true'} AND bool_and(i.source='line_bot' AND i.status='pending' AND i.qty=2) FROM customer_order_items i JOIN customer_orders o ON o.id=i.order_id WHERE o.member_id={m} AND i.sku_id=915"
for c, m, old, n in ((9601, 8120, None, '新單'), (9602, 8109, 8109, '加品項'), (9603, 8104, 8104, '加到已完成單'), (9604, 8040, None, '自己店客人')):
    case(f'留言加單：{n}', f"SELECT rpc_line_note_apply_comment({c},true)", None, noted(m, old) + (" AND (SELECT status FROM customer_orders WHERE id=8104)='partially_completed'" if m == 8104 else ''))
case('留言加單：新單（有記事本權限的店長）', "SELECT rpc_line_note_apply_comment(9601,true)", None, noted(8120), who='記事本店長')
case('留言加單：指定會員', "SELECT rpc_line_note_assign_member(9605,8120)", None, noted(8120), who='記事本店長')
NEWITEM = "order_id=8116 AND sku_id=915"
case('留言加單：舊品項直接改來源', "RAW UPDATE customer_order_items SET source='line_bot' WHERE id=81161", ORD)
case('留言加單：新品項改來源順便改價', item(8116) + f";UPDATE customer_order_items SET source='line_bot',unit_price=1 WHERE {NEWITEM}", ORD)
case('留言加單：新品項改來源順便改數量', item(8116) + f";UPDATE customer_order_items SET source='line_bot',qty=9 WHERE {NEWITEM}", ORD)
case('留言加單：新品項改來源順便改狀態', item(8116) + f";UPDATE customer_order_items SET source='line_bot',status='ready' WHERE {NEWITEM}", ORD)
case('留言加單：新品項改成別種來源', item(8116) + f";UPDATE customer_order_items SET source='liff' WHERE {NEWITEM}", ORD)
case('現貨配單：別家店', f"SELECT rpc_create_offset_sale(900,902,902,8116,'x','[{{\"campaign_item_id\":915,\"qty\":1}}]','測試',{OP})", IDN)
case('內部叫貨：別家店已有內部單、加品項', f"SELECT rpc_create_store_internal_order(900,903,'[{{\"campaign_item_id\":914,\"qty\":5}}]',{OP},'x')", ORD)
case('加單到既有單、順便把別家店的單改到自己店', f"SELECT rpc_create_customer_orders_capped(900,902,'[{{\"member_id\":8106,\"pickup_store_id\":901,\"nickname\":\"x\",\"items\":[{{\"campaign_item_id\":914,\"qty\":2}}]}}]')", ORD)
E = lambda s: "SELECT " + s.replace('OP', OP)
for o, exp, n in ((8016, None, '自己店'), (8116, ORD, '別家店')):
    case(f'改狀態：{n}', E(f"rpc_advance_order_status({o},'shipping',OP)"), exp)
    case(f'改品項價錢：{n}', f"RAW UPDATE customer_order_items SET unit_price=90 WHERE id={o}1", exp)
    case(f'改品項數量：{n}', f"RAW UPDATE customer_order_items SET qty=3 WHERE id={o}1", exp)
    case(f'刪品項：{n}', f"RAW DELETE FROM customer_order_items WHERE id={o}1", exp)
    case(f'加品項：{n}', f"RAW INSERT INTO customer_order_items(tenant_id,order_id,campaign_item_id,sku_id,qty,unit_price) VALUES ({T},{o},915,915,1,99)", exp)
    case(f'改備註：{n}', E(f"rpc_update_order_notes({o},'x',OP,'測試原因')"), exp and '')
    case(f'取消訂單：{n}', cancel(o), exp)
    case(f'刪訂單：{n}', f"RAW DELETE FROM customer_orders WHERE id={o}", exp)
case('配貨：自己店', E("rpc_assign_stock_to_order_item(80351,1,OP,'x',true)")); case('配貨：別家店', E("rpc_assign_stock_to_order_item(81061,1,OP,'x',true)"), '')
case('取貨：別家店', pick(8111), '')
case('內部叫貨：別家店', f"SELECT rpc_create_store_internal_order(900,902,'[{{\"campaign_item_id\":914,\"qty\":5}}]',{OP},'x')", '只能新增自己店取貨的訂單')
case('抵減單：別家店', f"SELECT rpc_create_offset_order(900,902,'[{{\"campaign_item_id\":914,\"qty\":-1}}]','測試',{OP})", '')
case('訂單：直接把自己店的改到別家店', "RAW UPDATE customer_orders SET pickup_store_id=902 WHERE id=8006", '不能直接改到別家店取貨')
case('訂單：直接換別家店訂單的訂購人', "RAW UPDATE customer_orders SET member_id=8040 WHERE id=8106", '不能更換訂購人')
case('訂單：憑空開別家店的內部單', f"RAW INSERT INTO customer_orders(tenant_id,order_no,campaign_id,channel_id,member_id,pickup_store_id,status,order_kind) VALUES ({T},'X',900,902,8120,902,'ready','restock')", '只能新增自己店取貨的訂單')
case('減抵：自己店', f"SELECT rpc_create_inventory_deduction(901,900,911,'{{\"80291\":1}}'::jsonb,'測試',{OP})")
case('減抵：別家店', f"SELECT rpc_create_inventory_deduction(902,900,911,'{{\"81161\":1}}'::jsonb,'測試',{OP})", '')
case('減抵單：直接開別家店', f"RAW INSERT INTO inventory_deduction_notes(tenant_id,note_no,store_id,campaign_id,sku_id,qty,reason,created_by) VALUES ({T},'X',902,900,911,1,'x',{OP})", IDN)
case('減抵單：作廢別家店', "RAW UPDATE inventory_deduction_notes SET cancelled_at=now() WHERE store_id=902", IDN)
case('減抵單：作廢自己店', "RAW UPDATE inventory_deduction_notes SET cancelled_at=now() WHERE store_id=901")

# ---------- 轉單 ----------
case('轉單：自己店整張', whole(8006, 902)); case('轉單：自己店部分、空中轉', partial(8011, 902, 911, 1, 'true'))
FROM = '只能把自己店的訂單轉出去'
case('轉單：別家店整張轉到自己店', whole(8106, 901), FROM)
case('轉單：別家店整張轉到第三家', whole(8106, 903), FROM)
case('轉單：別家店部分轉到自己店', partial(8106, 901, 911, 1), FROM)
case('轉單：別家店部分、空中轉', partial(8111, 901, 911, 1, 'true'), FROM)
case('轉單：拿不相干的貼文轉別家店的單', partial(8106, 901, 911, 1, board=BOARD(902)), FROM)
case('轉單：拿求助貼文轉別家店的單', partial(8106, 901, 911, 1, board=BOARD(902, 'request')), FROM)

# ---------- 互助 ----------
def post(s): return f"SELECT rpc_post_manual_spot({s},912,'標題',5,now()+interval '7 day',100,p_operator=>{OP})"
case('互助：發自己店的文', post(901)); case('互助：替別家店發文', post(902), BRD)
def upd(b): return f"SELECT rpc_update_aid_board_listing({b},{OP},p_spot_price=>1)"
case('互助：改自己店的文', upd(BOARD(901, manual=True))); case('互助：改別家店的文', upd(BOARD(902, manual=True)), BRD)
def close(b): return f"SELECT rpc_close_aid_board({b},'cancelled',{OP})"
case('互助：關自己店的文', close(BOARD(901, manual=True))); case('互助：關別家店的文', close(BOARD(902, manual=True)), BRD)
case('互助：認領別家店', partial(8115, 901, 911, 2, board=BOARD(902)))
case('互助：認領超過貼文數量', partial(8115, 901, 911, 3, board=BOARD(902)), '')
case('互助：認領貼文以外的品項', partial(8115, 901, 912, 1, board=BOARD(902)), ORD)
case('互助：替第三家店認領', partial(8115, 903, 911, 1, board=BOARD(902)), FROM)
case('互助：認領手動貼文', claim(902, 901, 2, 'false')); case('互助：替第三家店認領手動貼文', claim(902, 903, 2, 'false'), FROM)
case('互助：沒認領就扣別家店數量', consume(BOARD(902), 1), BRD)
case('互助：留言', f"SELECT rpc_post_aid_reply(p_board_id=>{BOARD(902)},p_body=>'x',p_operator=>{OP})" )
case('互助取消：轉出店', cancel(9202)); case('互助取消：接收店', cancel(9202), who='乙店長')
case('互助取消：不相干的店', cancel(dest(8034)), '分店帳號', who='丙店長'); case('互助取消：不相干的店、已空中轉出', cancel(dest(8032)), '', who='丙店長')
case('互助退回：轉出店', ret(9204)); case('互助退回：接收店', ret(9204), who='乙店長')
case('互助退回：不相干的店', ret(dest(8032)), '分店帳號', who='丙店長')
case('互助出貨：轉出店', ship(9202)); case('互助出貨：不相干的店', ship(9202), '', who='丙店長')
case('互助出貨：接收店自己按', ship(9202), '只能從自己店出貨', who='乙店長')
case('互助出貨：已確認、不相干的店', f"RAW SELECT rpc_ship_aid_order(9202,{OP})", '', who='丙店長')
case('互助：別家店的互助單，拿來把來源單加量', "RAW UPDATE customer_order_items SET qty=9 WHERE id=92010", ORD, who='乙店長')
case('互助：轉出店改對方品項數量', "RAW UPDATE customer_order_items SET qty=9 WHERE id=92020", ORD)
case('互助：轉出店替對方標成已取貨', "RAW UPDATE customer_orders SET status='completed' WHERE id=9202", ORD)
case('互助：貼文數量憑空加回', f"RAW UPDATE mutual_aid_board SET qty_remaining=99 WHERE id={BOARD(902)}", BRD)
case('互助確認：不相干的店', f"SELECT rpc_advance_order_status(9202,'shipping',{OP})", ORD, who='丙店長')

# ---------- 撤銷取貨 ----------
case('撤銷取貨：自己店', undo(8014), None, "SELECT NOT EXISTS(SELECT 1 FROM customer_order_items WHERE order_id=8014 AND status='picked_up')")
case('撤銷取貨：別家店', undo(8114), '')
# ---------- 一人管兩店 ----------
two = '甲乙兩店店長'
for n, s in (('收甲', recv(8501)), ('收乙', recv(8502)), ('撤銷取貨乙', undo(8114)), ('改乙的單', cancel(8116)), ('乙轉甲', whole(8106, 901)), ('乙入庫', inb(902)), ('關乙的文', close(BOARD(902, manual=True)))):
    case(f'兩店帳號：{n}', s, who=two)
case('兩店帳號：第三家店照擋', cancel(8203), ORD, who=two); case('兩店帳號：總倉照擋', inb(900), STK, who=two)
fin.ACTORS['丙店長'] = ('authenticated', fin.claims('store_manager', ['測試丙店']))

# 整個資料庫每張表的內容（時間與隨機碼遮掉），逐表一個摘要
STATE = r"""DO $s$ DECLARE t record; h text; BEGIN CREATE TEMP TABLE _st(t text, h text);
FOR t IN SELECT c.oid::regclass::text n FROM pg_class c WHERE relkind='r' AND relnamespace='public'::regnamespace LOOP
EXECUTE format('SELECT count(*)||'':''||coalesce(md5(string_agg(x,''|'' ORDER BY x)),'''') FROM (SELECT regexp_replace(q::text,''\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d[^,")]*|[0-9a-f]{8}-[0-9a-f-]{27}|\m1[789]\d{8}\M'',''#'',''g'') x FROM %s q) z',t.n) INTO h;
INSERT INTO _st VALUES(t.n,h); END LOOP; END $s$; SELECT t||' '||h FROM _st ORDER BY 1;"""

def commit_run(pg, db, steps):
    s = []
    for i, (who, sql) in enumerate(steps):
        role, cl = fin.ACTORS[who]
        s += [f'\\echo @@STEP {i}', 'BEGIN;', f"DO $q$ BEGIN PERFORM set_config('request.jwt.claims',$j${cl}$j$,true); END $q$;", f'SET LOCAL ROLE {role};', sql + ';', 'COMMIT;']
    out = pg.script(db, '\n'.join(s) + '\n\\echo @@STATE\n' + STATE)
    body, state = out.split('@@STATE\n')
    clean = lambda x: re.sub(r'\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d[^,")]*|[0-9a-f]{8}-[0-9a-f-]{27}|\b1[789]\d{8}\b', '#', x)
    return [clean(x) for x in body.split('@@STEP ')[1:]], state

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--psql', default='psql'); ap.add_argument('--port', type=int, required=True)
    ap.add_argument('--template', required=True); ap.add_argument('--jobs', type=int, default=8)
    ap.add_argument('--keep', action='store_true')
    ap.add_argument('--only', help='小修用：只跑名稱符合的流程、略過第三與第四段')
    ap.add_argument('--trigger', default='', help='第五段只關名稱符合的觸發器')
    a = ap.parse_args(); pg = fin.Pg(a); sys.stdout.reconfigure(encoding='utf8')
    P, G = 'oscope_plain', 'oscope_guard'
    def fresh(d, tpl):
        pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}')
        _, e = pg('postgres', '-c', f'CREATE DATABASE {d} TEMPLATE {tpl}')
        if e: sys.exit('建庫失敗：' + e)
    fresh(P, a.template)
    for f in (FIN / 'seed.sql', HERE / 'seed.sql'):
        _, e = pg(P, '-v', 'ON_ERROR_STOP=1', '-f', str(f))
        if e: sys.exit(f'seed 失敗（{f}）：' + e)
    fresh(G, P)
    for _ in range(2):      # 套兩次＝可重貼
        _, e = pg(G, '-v', 'ON_ERROR_STOP=1', '-f', str(MIG))
        if e: sys.exit('migration 失敗：' + e)
    # 流程用沒跑過案例的乾淨庫（退回的案例也會用掉流水號，兩邊用掉的數量不同）
    P0, G0 = 'oscope_p0', 'oscope_g0'; fresh(P0, P); fresh(G0, G)
    bad = 0; total = 0
    def report(ok, name, detail=''):
        nonlocal bad, total
        bad += (not ok); total += 1
        print(('PASS ' if ok else 'FAIL ') + name + (('  | ' + str(detail)) if detail else ''))

    print('== 一、單一動作 ==')
    g, p = fin.run(pg, G, C), fin.run(pg, P, C)
    for (name, who, _, exp, check), (ge, gc), (pe, pc) in zip(C, g, p):
        if exp is None:
            report(ge is None and (check is None or gc == 't'), f'{name}〔{who}〕', ge or (gc if check and gc != 't' else ''))
            if '總倉動作' not in name and '夾別家店' not in name: report(pe is None, '  └ 沒裝之前也可以', pe or '')
        else:
            report(ge is not None and exp in ge, f'{name}〔{who}〕擋下', ge)
    owned = [c[0] for c, x in zip(C, p) if c[3] is not None and x[0] is None]
    other = [(c[0], x[0]) for c, x in zip(C, p) if c[3] is not None and x[0] is not None]
    print(f'  拿掉觸發器就擋不住的 {len(owned)} 個；原本就有別的檢查擋住的 {len(other)} 個：')
    for n, e in other: print('   -', n, '|', e[:80])

    print('== 二、完整流程：每一步各自提交，裝與不裝整個資料庫相同 ==')
    def flowrun(f):
        name, steps = f; k = kq.get(); fp, fg = f'oscope_fp_{k}', f'oscope_fg_{k}'
        try:
            fresh(fp, P0); fresh(fg, G0)
            rp, rg = commit_run(pg, fp, steps), commit_run(pg, fg, steps)
            # 既有函式有沒寫排序的整批寫入，流水號先後偶爾不同（沒裝也會）：不同時重跑「沒裝」的那邊，
            # 裝了的結果必須跟其中一次「沒裝」的完全相同才算過
            for _ in range(20):
                if rp == rg: break
                retried.append(name); fresh(fp, P0); rp = commit_run(pg, fp, steps)
            return name, steps, rp, rg
        finally: kq.put(k)
    kq = queue.Queue(); retried = []
    for k in range(max(1, a.jobs)): kq.put(k)
    with ThreadPoolExecutor(max(1, a.jobs)) as ex: done = list(ex.map(flowrun, [f for f in F if re.search(a.only or '', f[0])]))
    for name, steps, (rp, sp), (rg, sg) in done:
        err = [f'第{i+1}步 {who}：' + re.search(r'ERROR:\s+(.*)', x).group(1) for i, ((who, _), x) in enumerate(zip(steps, rg)) if 'ERROR:' in x]
        ep = [f'(沒裝) 第{i+1}步：' + re.search(r'ERROR:\s+(.*)', x).group(1) for i, x in enumerate(rp) if 'ERROR:' in x]
        diff = [u.split(' ')[0] for u, v in zip(sp.split('\n'), sg.split('\n')) if u != v]
        report(not err and not ep and rp == rg and sp == sg and len(rg) == len(steps), f'{name}（{len(steps)} 步）', '; '.join((err or []) + ep + (['不同的表 ' + ','.join(diff)] if diff else [])))

    n = max(1, a.jobs); pool = queue.Queue()
    for k in range(n): fresh(f'{P}_{k}', P); fresh(f'{G}_{k}', G); pool.put(k)
    def par(fn, items):
        def one(x):
            k = pool.get()
            try: return fn(x, f'{P}_{k}', f'{G}_{k}')
            finally: pool.put(k)
        with ThreadPoolExecutor(n) as ex: return list(ex.map(one, items))

    print('== 三、總部／空角色／無 JWT／service_role：裝與不裝逐案相同 ==')
    def hqrun(who, dp, dg):
        cs = [(c[0], who, c[2], None, c[4]) for c in C]
        return who, fin.run(pg, dg, cs), fin.run(pg, dp, cs)
    for who, x, y in par(hqrun, [] if a.only else HQ):
        diff = [(c[0], u, v) for c, u, v in zip(C, x, y) if (fin.norm(u[0]), u[1]) != (fin.norm(v[0]), v[1])]
        report(not diff and len(x) == len(C), f'{who}：{len(C)} 案相同（其中 {sum(1 for u in x if u[0] is None)} 案成功執行）', diff[:3] or '')
    def hqflow(who):
        return who, *flowrun((who, [(who, s) for _, st in F for _, s in st]))[1:]
    with ThreadPoolExecutor(max(1, a.jobs)) as ex: done = list(ex.map(hqflow, [] if a.only else HQ))
    for who, steps, (rp, sp), (rg, sg) in done:
        first = next((f'第{i+1}步 {u[:200]} / {v[:200]}' for i, (u, v) in enumerate(zip(rp, rg)) if u != v), '')
        first = first or [(u, v) for u, v in zip(sp.split('\n'), sg.split('\n')) if u != v] or ''
        report(rp == rg and sp == sg, f'{who}：全部流程 {len(steps)} 步逐步相同、整個資料庫相同（成功 {sum("ERROR:" not in x for x in rg)} 步）', first)

    if retried: print('  （沒裝的那邊重跑過：' + '、'.join(f'{x} {retried.count(x)} 次' for x in sorted(set(retried))) + '）')
    print('== 四、第二批的案例在三批並存時 ==')
    x, y = fin.run(pg, G, fin.C), fin.run(pg, P, fin.C)
    diff = [(c[0], u[0], v[0]) for c, u, v in zip(fin.C, x, y) if (fin.norm(u[0]), u[1]) != (fin.norm(v[0]), v[1])]
    report(all(v is not None or u is None for _, u, v in diff), f'第二批 {len(fin.C)} 案：沒有原本可以、現在不行的', diff)
    for d in diff: print('   - 結果不同：', d)

    print('== 五、逐一拿掉每個觸發器，都要有案例變紅 ==')
    trg, _ = pg(G, '-c', "SELECT t.tgrelid::regclass||' '||t.tgname FROM pg_trigger t JOIN pg_proc f ON f.oid=t.tgfoid WHERE f.proname LIKE '\\_store\\_scope\\_%' ORDER BY 1")
    def off(line, dp, dg):
        tbl, tg = line.split(' ')
        pg(dg, '-c', f'ALTER TABLE {tbl} DISABLE TRIGGER {tg}')
        r = fin.run(pg, dg, C)
        pg(dg, '-c', f'ALTER TABLE {tbl} ENABLE TRIGGER {tg}')
        return tbl, tg, r
    for tbl, tg, r in par(off, [x for x in trg.split('\n') if x.strip() and re.search(a.trigger, x)]):
        red = [c[0] for c, u, v in zip(C, r, g) if (fin.norm(u[0]), u[1]) != (fin.norm(v[0]), v[1])]
        report(bool(red), f'{tbl}.{tg}', f'{len(red)} 案變紅：{red[0]}' if red else '沒有案例變紅')

    print('== 六、驗收、退回 ==')
    if VERIFY.exists():
        v, e = pg(G, '-f', str(VERIFY)); rows = [x for x in v.split('\n') if x]
        report(not e and rows and all(x.endswith('|通過') for x in rows), f'只讀驗收 {len(rows)} 列全部通過', e or [x for x in rows if not x.endswith('|通過')] or '')
    snap = "SELECT md5(string_agg(x,'' ORDER BY x)) FROM (SELECT pg_get_triggerdef(oid) x FROM pg_trigger WHERE NOT tgisinternal UNION ALL SELECT md5(prosrc)||oid::regprocedure FROM pg_proc WHERE pronamespace='public'::regnamespace) q"
    if ROLLBACK.exists():
        for _ in range(2):
            _, e = pg(G, '-v', 'ON_ERROR_STOP=1', '-f', str(ROLLBACK))
            if e: report(False, 'rollback', e)
        report(pg(G, '-c', snap)[0] == pg(P, '-c', snap)[0], '退回後，所有觸發器與函式跟沒裝之前逐字相同')
    if not a.keep:
        for d in [P, G, P0, G0] + [f'{x}_{k}' for x in (P, G, 'oscope_fp', 'oscope_fg') for k in range(n)]: pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}')
    print(f'== 結束：{total} 項，{"全部通過" if not bad else str(bad) + " 項失敗"} ==')
    sys.exit(1 if bad else 0)

if __name__ == '__main__': main()
