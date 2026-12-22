#!/usr/bin/env python3
"""分店帳號寫入範圍（20261222000200）的本機測試。只連本機臨時庫，不連任何遠端。

  python run.py --psql <psql.exe> --port 58433 --template nerp

template 是「已套完全部舊 migration、還沒套 20261222000200、沒有資料」的庫。
本程式會自己建 fscope_plain（沒有觸發器）與 fscope_guard（有觸發器），跑完刪掉。

每個案例都是獨立交易：設身分 → 執行 → SET CONSTRAINTS ALL IMMEDIATE（等同提交時檢查）
→ 驗證 → ROLLBACK，所以案例之間互不影響。
"""
import argparse, json, os, pathlib, queue, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
MIG = pathlib.Path(os.environ.get('FSCOPE_MIGRATION') or ROOT / 'supabase/migrations/20261222000200_branch_finance_scope.sql')
ROLLBACK = HERE.parent / 'rollback.sql'
T = "'11111111-1111-1111-1111-111111111111'"
OP = "'33333333-3333-3333-3333-333333333333'"

def claims(role, stores):
    meta = {'tenant_id': T.strip("'")}
    if role is not None: meta['role'] = role
    if stores is not None: meta['stores'] = stores
    return json.dumps({'sub': OP.strip("'"), 'role': 'authenticated', 'tenant_id': T.strip("'"),
                       'app_metadata': meta}, ensure_ascii=False)

A, B = '測試甲店', '測試乙店'
ACTORS = {
    '甲店長': ('authenticated', claims('store_manager', [A])),
    '甲店員': ('authenticated', claims('store_staff', [A])),
    '乙店長': ('authenticated', claims('store_manager', [B])),
    'owner': ('authenticated', claims('owner', None)),
    'admin': ('authenticated', claims('admin', None)),
    'hq_manager': ('authenticated', claims('hq_manager', None)),
    'hq_accountant': ('authenticated', claims('hq_accountant', None)),
    '空角色': ('authenticated', claims('', None)),
    '沒寫角色': ('authenticated', claims(None, None)),
    '店長含總倉': ('authenticated', claims('store_manager', ['總倉', A])),
    '店長沒綁店': ('authenticated', claims('store_manager', [])),
    '無JWT': ('postgres', ''),
    'service_role': ('service_role', '{"role":"service_role"}'),
}
HQ = [a for a in ACTORS if a not in ('甲店長', '甲店員', '乙店長')]

# (名稱, 身分, SQL, 期望, 驗證SQL)
#   期望：None＝要過；字串＝要被擋、訊息含這段
#   SQL 開頭 'RAW ' ＝ 以資料庫擁有者執行（等同走 SECURITY DEFINER 函式，繞過 RLS，只剩觸發器）
C = []
def case(name, who, sql, expect=None, check=None): C.append((name, who, sql, expect, check))

# ---------- 應收與付款 ----------
AR = '應收帳款'
case('應收：直接新增', '甲店長', f"INSERT INTO store_receivables(tenant_id,receivable_no,store_id,source_type,bill_date,due_date,amount) VALUES ({T},'X1',901,'manual',current_date,current_date,1)", AR)
case('應收：沒有同意動作就用月結來源新增', '甲店長', f"INSERT INTO store_receivables(tenant_id,receivable_no,store_id,source_type,source_id,bill_date,due_date,amount) VALUES ({T},'X1',901,'store_monthly_settlement',9501,current_date,current_date,5000)", AR)
case('應收：直接改金額', '甲店長', "UPDATE store_receivables SET amount=1 WHERE id=9550", AR)
case('應收：直接改成已付', '甲店員', "UPDATE store_receivables SET paid_amount=777,status='paid' WHERE id=9550", AR)
case('應收：直接刪除', '甲店長', "RAW DELETE FROM store_receivables WHERE id=9550", AR)
case('收款：函式登記', '甲店長', f"SELECT rpc_record_store_receivable_payment(9550,777,'cash',current_date,{OP})", '分店帳號不能')
case('收款：直接新增', '甲店長', f"INSERT INTO store_receivable_payments(tenant_id,payment_no,receivable_id,amount,paid_at) VALUES ({T},'P1',9550,777,current_date)", '登記或修改收款紀錄')

# ---------- 月結 ----------
SM = '分店帳號只能對自己店的月結'
case('月結：同意自己店', '甲店長', f"SELECT rpc_store_review_settlement(9501,{OP},true)", None,
     "SELECT s.status='confirmed' AND r.amount=5000 AND r.store_id=901 AND r.status='pending' AND r.paid_amount=0 AND (SELECT count(*) FROM store_receivables WHERE source_id=9501 AND source_type='store_monthly_settlement')=1 FROM store_monthly_settlements s JOIN store_receivables r ON r.id=s.generated_receivable_id WHERE s.id=9501")
case('月結：店員同意自己店', '甲店員', f"SELECT rpc_store_review_settlement(9501,{OP},true)")
case('月結：爭議自己店', '甲店長', f"SELECT rpc_store_review_settlement(9501,{OP},false,'[{{\"transfer_item_id\":9301,\"reason\":\"少一件\"}}]')", None,
     "SELECT status='disputed' AND EXISTS(SELECT 1 FROM store_settlement_disputes WHERE settlement_id=9501) FROM store_monthly_settlements WHERE id=9501")
case('月結：回報自己店已匯款', '甲店長', f"SELECT rpc_mark_settlement_remitted(9503,{OP},'末五碼')", None, "SELECT status='remitted' AND remit_note='末五碼' FROM store_monthly_settlements WHERE id=9503")
case('月結：同意別家店', '甲店長', f"SELECT rpc_store_review_settlement(9502,{OP},true)", '')
case('月結：回報別家店已匯款', '甲店長', f"SELECT rpc_mark_settlement_remitted(9504,{OP})", '')
case('月結：函式確認自己店', '甲店長', f"SELECT rpc_confirm_store_monthly_settlement(9501,{OP})", AR)
case('月結：函式確認別家店', '甲店長', f"SELECT rpc_confirm_store_monthly_settlement(9502,{OP})", AR)
case('月結：函式確認草稿', '甲店長', f"SELECT rpc_confirm_store_monthly_settlement(9505,{OP})", AR)
case('月結：產生', '甲店長', f"SELECT rpc_generate_hq_to_store_settlement('2026-12-01',{OP})", '分店帳號不能')
case('月結：重算已存在的月份', '甲店長', f"SELECT rpc_generate_hq_to_store_settlement('2026-09-01',{OP})", '分店帳號')
case('月結：改金額', '甲店長', "RAW UPDATE store_monthly_settlements SET payable_amount=1 WHERE id=9501", SM)
case('月結：同意時順便改金額', '甲店長', "RAW UPDATE store_monthly_settlements SET store_agreed_at=now(),payable_amount=1 WHERE id=9501", SM)
case('月結：爭議時順便改金額', '甲店長', f"RAW INSERT INTO store_settlement_disputes(tenant_id,settlement_id,transfer_item_id,item_snapshot,reason,raised_by) VALUES ({T},9501,9301,'{{}}','x',{OP}); UPDATE store_monthly_settlements SET status='disputed',payable_amount=1 WHERE id=9501", SM)
case('月結：回報匯款時順便改金額', '甲店長', "RAW UPDATE store_monthly_settlements SET status='remitted',payable_amount=1 WHERE id=9503", SM)
case('月結：自行退回送核對', '甲店長', "RAW UPDATE store_monthly_settlements SET status='sent',generated_receivable_id=NULL WHERE id=9503", SM)
case('月結：自行結清', '甲店長', "RAW UPDATE store_monthly_settlements SET status='settled' WHERE id=9503", SM)
case('月結：沒有爭議紀錄就改爭議', '甲店長', "RAW UPDATE store_monthly_settlements SET status='disputed' WHERE id=9501", SM)
case('月結：改別家店', '甲店長', "RAW UPDATE store_monthly_settlements SET store_agreed_at=now() WHERE id=9502", '只能處理自己店')
case('月結：新增', '甲店長', f"RAW INSERT INTO store_monthly_settlements(tenant_id,settlement_month,store_id) VALUES ({T},'2026-08-01',901)", '不能產生或刪除月結')
case('月結：刪除', '甲店長', "RAW DELETE FROM store_monthly_settlements WHERE id=9505", '不能產生或刪除月結')
case('月結明細：改', '甲店長', "RAW UPDATE store_monthly_settlement_items SET qty_received=1 WHERE id=9501", '修改月結明細')
case('月結明細：刪', '甲店長', "RAW DELETE FROM store_monthly_settlement_items WHERE id=9501", '修改月結明細')
case('月結調整：函式', '甲店長', f"SELECT rpc_add_settlement_adjustment(9501,-100,{OP},'x')", '')
case('月結調整：直接新增', '甲店長', f"RAW INSERT INTO store_settlement_adjustments(tenant_id,settlement_month,store_id,amount,reason,created_by) VALUES ({T},'2026-11-01',901,-100,'x',{OP})", '調整月結金額')
case('月結爭議：對別家店', '甲店長', f"RAW INSERT INTO store_settlement_disputes(tenant_id,settlement_id,transfer_item_id,item_snapshot,reason,raised_by) VALUES ({T},9502,9302,'{{}}','x',{OP})", '只能對自己店')
case('調撥金額：函式改', '甲店長', f"SELECT rpc_update_free_transfer_amount(9303,1,{OP},'x')", '修改調撥金額')
case('調撥金額：直接改', '甲店長', "RAW UPDATE transfer_items SET estimated_amount=1 WHERE id=9303", '修改調撥金額')
case('調撥明細：改別的欄位照舊', '甲店長', "RAW UPDATE transfer_items SET notes='x' WHERE id=9303")

# ---------- 儲值金 ----------
NW = '不是你的店'
def bal(m, v): return f"SELECT balance={v} AND balance=(SELECT sum(change) FROM wallet_ledger WHERE member_id={m}) AND balance=(SELECT balance_after FROM wallet_ledger WHERE member_id={m} ORDER BY id DESC LIMIT 1) FROM wallet_balances WHERE member_id={m}"
for who in ('甲店長', '甲店員'):
    case(f'儲值：自己店會員加值（{who}）', who, f"SELECT rpc_wallet_topup({T},9011,500,'cash','manual',NULL,{OP})", None, bal(9011, 1500))
    case(f'儲值：別家會員加值（{who}）', who, f"SELECT rpc_wallet_topup({T},9021,500,'cash','manual',NULL,{OP})", NW)
case('儲值：自己店會員扣款', '甲店長', f"SELECT rpc_wallet_spend({T},9011,300,'manual',NULL,{OP})", None, bal(9011, 700))
case('儲值：自己店會員退款', '甲店長', f"SELECT rpc_wallet_refund({T},9011,300,'manual',NULL,'測試原因',{OP})", None, bal(9011, 1300))
case('儲值：自己店會員調整', '甲店長', f"SELECT rpc_wallet_adjust({T},9011,-50,'測試原因',{OP})", None, bal(9011, 950))
case('儲值：自己店會員沖銷', '甲店長', f"SELECT rpc_wallet_reverse({T},1,'測試原因',{OP})", None, bal(9011, 0))
case('儲值：別家會員扣款', '甲店長', f"SELECT rpc_wallet_spend({T},9021,300,'manual',NULL,{OP})", NW)
case('儲值：別家會員退款', '甲店長', f"SELECT rpc_wallet_refund({T},9021,300,'manual',NULL,'測試原因',{OP})", NW)
case('儲值：別家會員調整', '甲店長', f"SELECT rpc_wallet_adjust({T},9021,5000,'測試原因',{OP})", NW)
case('儲值：別家會員沖銷加值', '甲店長', f"SELECT rpc_wallet_reverse({T},7,'測試原因',{OP})", NW)
case('儲值：沒設取貨店的會員加值', '甲店長', f"SELECT rpc_wallet_topup({T},9090,500,'cash','manual',NULL,{OP})", NW)
case('儲值：訂單不是這位會員的', '甲店長', f"SELECT rpc_wallet_refund({T},9022,5000,'customer_order',9102,'測試原因',{OP})", NW)
case('儲值：自己店訂單沒付過卻退款', '甲店長', f"SELECT rpc_wallet_refund({T},9021,5000,'customer_order',9102,'測試原因',{OP})", '超過這張訂單付過')
case('儲值：自己店訂單退款超過付過的', '甲店長', f"SELECT rpc_wallet_refund({T},9022,201,'customer_order',9105,'測試原因',{OP})", '超過這張訂單付過')
case('儲值：自己店訂單重複退款', '甲店長', f"SELECT rpc_wallet_refund({T},9022,200,'customer_order',9105,'測試原因',{OP}); SELECT rpc_wallet_refund({T},9022,200,'customer_order',9105,'測試原因',{OP})", '超過這張訂單付過')
case('儲值：自己店訂單扣超過訂單金額', '甲店長', f"SELECT rpc_wallet_spend({T},9021,201,'customer_order',9102,{OP})", '超過這張訂單的金額')
case('儲值：用自己店訂單替別家會員加值', '甲店長', f"SELECT rpc_wallet_topup({T},9022,100,'cash','customer_order',9105,{OP})", NW)
case('付單：自己店單、自己店會員', '甲店長', f"SELECT rpc_wallet_pay_order(9101,200,{OP})", None, bal(9011, 800))
case('付單：自己店單、別家會員', '甲店長', f"SELECT rpc_wallet_pay_order(9102,200,{OP})", None, bal(9021, 600))
case('付單：自己店單、別家會員、分兩次付', '甲店長', f"SELECT rpc_wallet_pay_order(9102,50,{OP}); SELECT rpc_wallet_pay_order(9102,150,{OP})", None, bal(9021, 600))
case('付單：別家店單、自己店會員', '甲店長', f"SELECT rpc_wallet_pay_order(9104,200,{OP})", None, bal(9011, 800))
case('付單：別家店單、別家會員', '乙店長', f"SELECT rpc_wallet_pay_order(9102,200,{OP}) WHERE false; SELECT rpc_wallet_pay_order(9101,200,{OP})", NW)
case('部分退款：自己店單、別家會員', '甲店長', f"SELECT rpc_wallet_partial_refund(9105,50,'測試原因',{OP})", None, bal(9022, 650))
case('部分退款：別家店單、別家會員', '甲店長', f"SELECT rpc_wallet_partial_refund(9103,50,'測試原因',{OP})", NW)
case('沖銷：自己店單付款、別家會員', '甲店長', f"SELECT rpc_wallet_pay_order(9102,200,{OP}); SELECT rpc_wallet_reverse({T},(SELECT max(id) FROM wallet_ledger),'測試原因',{OP})", None, bal(9021, 800))
case('沖銷：別家店單付款、別家會員', '甲店長', f"SELECT rpc_wallet_reverse({T},9,'測試原因',{OP})", NW)
PAY = f"RAW SELECT rpc_wallet_pay_order(9102,200,{OP})"
def REV(typ): return f"SELECT rpc_wallet_reverse({T},(SELECT max(id) FROM wallet_ledger WHERE source_type='customer_order' AND source_id=9102 AND type='{typ}'),'測試原因',{OP})"
def REF(n): return f"SELECT rpc_wallet_refund({T},9021,{n},'customer_order',9102,'測試原因',{OP})"
GONE = '已經退過'
case('沖銷：付 200、退 200、再沖銷扣款', '甲店長', f"{PAY}; {REF(200)}; {REV('spend')}", GONE)
case('沖銷：付 200、部分退 100、再沖銷扣款', '甲店長', f"{PAY}; SELECT rpc_wallet_partial_refund(9102,100,'測試原因',{OP}); {REV('spend')}", GONE)
case('沖銷：分兩次付、退 100、沖銷後一筆 150', '甲店長', f"RAW SELECT rpc_wallet_pay_order(9102,50,{OP}); SELECT rpc_wallet_pay_order(9102,150,{OP}); {REF(100)}; {REV('spend')}", GONE)
case('沖銷：分兩次付、沖銷其中一筆', '甲店長', f"RAW SELECT rpc_wallet_pay_order(9102,50,{OP}); SELECT rpc_wallet_pay_order(9102,150,{OP}); {REV('spend')}", None, bal(9021, 750))
case('沖銷：分兩次付、退 50、沖銷後一筆 150 剛好歸零', '甲店長', f"RAW SELECT rpc_wallet_pay_order(9102,50,{OP}); SELECT rpc_wallet_pay_order(9102,150,{OP}); {REF(50)}; {REV('spend')}", None, bal(9021, 800))
case('沖銷：部分退款按錯、沖銷那筆退款', '甲店長', f"{PAY}; SELECT rpc_wallet_partial_refund(9102,100,'測試原因',{OP}); {REV('refund')}", None, bal(9021, 600))
case('沖銷：沖銷退款後會超過訂單金額', '甲店長', f"{PAY}; {REF(200)}; SELECT rpc_wallet_spend({T},9021,200,'customer_order',9102,{OP}); {REV('refund')}", '超過這張訂單的金額')
AID = '只有取消或退回互助單'
case('互助單：沒有取消就直接整筆退', '甲店長', f"SELECT rpc_wallet_refund({T},9021,200,'customer_order',9202,'測試原因',{OP})", AID)
case('互助單：已收到、沒有退回就直接整筆退', '甲店長', f"SELECT rpc_wallet_refund({T},9023,200,'customer_order',9204,'測試原因',{OP})", AID)
case('互助單：取消後再直接退一次', '甲店長', f"SELECT rpc_cancel_aid_order(9202,'測試原因',{OP}); SELECT rpc_wallet_refund({T},9021,200,'customer_order',9202,'測試原因',{OP})", '超過這張訂單付過')
case('互助單：接收店自己退回', '乙店長', f"SELECT rpc_return_aid_order(9204,'測試原因',{OP})", None, bal(9023, 1000))
case('撤銷取貨：自己店單、別家會員', '甲店長', f"SELECT rpc_undo_pickup(9105,{OP},'測試原因')", None, bal(9022, 800))
case('復原取消單：自己店單、別家會員', '甲店長', f"SELECT rpc_restore_cancelled_order(9106,{OP},'測試原因')", None, bal(9023, 600))
case('互助取消：轉出店取消、退接收店會員', '甲店長', f"SELECT rpc_cancel_aid_order(9202,'測試原因',{OP})", None, bal(9021, 1000))
case('互助退回：轉出店退回、退接收店會員', '甲店長', f"SELECT rpc_return_aid_order(9204,'測試原因',{OP})", None, bal(9023, 1000))
case('互助取消：接收店自己取消', '乙店長', f"SELECT rpc_cancel_aid_order(9202,'測試原因',{OP})", None, bal(9021, 1000))
case('餘額：直接改別家會員', '甲店長', "RAW UPDATE wallet_balances SET balance=9999 WHERE member_id=9021", NW)
case('餘額：直接新增別家會員有錢', '甲店長', "RAW DELETE FROM wallet_balances WHERE member_id=9031", NW)
case('流水：直接刪除', '甲店長', "RAW DELETE FROM wallet_ledger WHERE id=1", '不能刪除儲值金紀錄')
case('流水：搬別家會員的紀錄', '甲店長', "RAW SET LOCAL app.allow_ledger_member_repoint='1'; UPDATE wallet_ledger SET member_id=9022 WHERE id=4", '')

def swallow(call, m): return (f"DO $t$ DECLARE b0 numeric; n0 int; BEGIN SELECT balance INTO b0 FROM wallet_balances WHERE member_id={m}; SELECT count(*) INTO n0 FROM wallet_ledger; "
    f"BEGIN PERFORM {call}; RAISE EXCEPTION 'NOT_BLOCKED' USING ERRCODE='P0004'; EXCEPTION WHEN raise_exception THEN NULL; END; "
    f"IF b0 IS DISTINCT FROM (SELECT balance FROM wallet_balances WHERE member_id={m}) OR n0<>(SELECT count(*) FROM wallet_ledger) THEN RAISE EXCEPTION 'CHANGED' USING ERRCODE='P0004'; END IF; END $t$")
case('擋下後餘額與流水都沒動：加值', '甲店長', 'RAW '+swallow(f"rpc_wallet_topup({T},9021,500,'cash','manual',NULL,{OP})", 9021), None, bal(9021, 800))
case('擋下後餘額與流水都沒動：扣款', '甲店長', 'RAW '+swallow(f"rpc_wallet_spend({T},9021,500,'manual',NULL,{OP})", 9021), None, bal(9021, 800))
case('擋下後餘額與流水都沒動：沖銷', '甲店長', 'RAW '+swallow(f"rpc_wallet_reverse({T},9,'測試原因',{OP})", 9022), None, bal(9022, 600))

# ---------- 會員 ----------
DM = '分店帳號不能刪除會員'
case('會員：清個資', '甲店長', f"SELECT rpc_member_gdpr_delete(9011,'測試原因',{OP})", DM)
case('會員：批次清個資', '甲店長', "SELECT rpc_member_gdpr_delete_bulk(ARRAY[9011]::bigint[],'測試原因')", '')
case('會員：永久刪除', '甲店長', "SELECT rpc_member_purge(9090,'測試原因')", '')
case('會員：批次永久刪除', '甲店長', "SELECT rpc_member_purge_bulk(ARRAY[9090]::bigint[],'測試原因')", '')
case('會員：清匯入名單', '甲店長', "SELECT rpc_admin_purge_lele_imports(500)", '')
case('會員：直接刪除', '甲店長', "RAW DELETE FROM members WHERE id=9031", DM)
case('會員：匯入列直接刪除', '甲店長', "RAW DELETE FROM member_imports WHERE id=9701", '清除會員匯入名單')
case('會員：編輯時改成已刪除', '甲店長', "SELECT rpc_upsert_member(9011,'T9011','090009011','會員9011',NULL,NULL,NULL,NULL,901,'deleted')", DM)
case('會員：新增', '甲店長', "SELECT rpc_upsert_member(NULL,'TNEW','0911000111','新會員',NULL,NULL,NULL,NULL,901,'active')")
case('會員：改名', '甲店長', "SELECT rpc_upsert_member(9011,'T9011','090009011','改名',NULL,NULL,NULL,NULL,901,'active')", None, "SELECT name='改名' FROM members WHERE id=9011")
case('會員：停用自己店的', '甲店長', "SELECT rpc_upsert_member(9011,'T9011','090009011','會員9011',NULL,NULL,NULL,NULL,901,'inactive')")
case('合併：兩邊都是自己店', '甲店長', f"SELECT rpc_merge_member(9013,9011,{OP},'測試原因')", None, "SELECT balance=2000 AND balance=(SELECT sum(change) FROM wallet_ledger WHERE member_id=9011) FROM wallet_balances WHERE member_id=9011")
case('合併：別家併進自己店', '甲店長', f"SELECT rpc_merge_member(9021,9011,{OP},'測試原因')", None, bal(9011, 1800).replace('AND balance=(SELECT balance_after FROM wallet_ledger WHERE member_id=9011 ORDER BY id DESC LIMIT 1)', ''))
case('合併：自己店併進別家', '甲店長', f"SELECT rpc_merge_member(9011,9021,{OP},'測試原因')", None, "SELECT balance=1800 FROM wallet_balances WHERE member_id=9021")
case('合併：兩邊都是別家', '甲店長', f"SELECT rpc_merge_member(9031,9021,{OP},'測試原因')", '至少要有一位是自己店')
case('合併：別家與沒設取貨店', '甲店長', f"SELECT rpc_merge_member(9090,9031,{OP},'測試原因')", '至少要有一位是自己店')
case('合併：直接把別家改成已合併', '甲店長', "RAW UPDATE members SET status='merged',merged_into_member_id=9022 WHERE id=9021", '至少要有一位是自己店')
case('合併紀錄：直接新增別家', '甲店長', f"RAW INSERT INTO member_merges(tenant_id,primary_member_id,merged_member_id,operator_id) VALUES ({T},9021,9022,{OP})", '至少要有一位是自己店')
case('還原：自己店', '甲店長', f"SELECT rpc_merge_member(9013,9011,{OP},'x'); SELECT rpc_unmerge_member((SELECT max(id) FROM member_merges),{OP},'測試原因')", None, bal(9011, 1000))

# ---------- 採購／門市 ----------
for tbl, setter, label in [
    ('purchase_requests', "notes='x'", '請購單'), ('purchase_request_items', 'qty_requested=9', '請購單'),
    ('purchase_orders', "notes='x'", '採購單'), ('purchase_order_items', 'qty_ordered=9', '採購單'),
    ('goods_receipts', "notes='x'", '進貨單'), ('goods_receipt_items', 'qty_received=9', '進貨單')]:
    case(f'{tbl}：改', '甲店長', f"RAW UPDATE {tbl} SET {setter} WHERE id=9601", f'新增或修改{label}')
    case(f'{tbl}：刪', '甲店長', f"RAW DELETE FROM {tbl} WHERE id=9601", f'新增或修改{label}')
case('purchase_requests：新增', '甲店長', f"RAW INSERT INTO purchase_requests(tenant_id,pr_no,created_by) VALUES ({T},'X',{OP})", '請購單')
case('請購：函式開空白單', '甲店長', f"SELECT rpc_create_pr_blank({OP})", '請購單')
case('purchase_request_campaigns：直接新增', '甲店長', f"INSERT INTO purchase_request_campaigns(pr_id,campaign_id,tenant_id) VALUES (9601,900,{T})", '請購單')
case('purchase_request_item_campaigns：直接新增', '甲店長', f"INSERT INTO purchase_request_item_campaigns(pr_item_id,campaign_id,tenant_id,qty_requested) VALUES (9601,900,{T},1)", '請購單')
case('purchase_request_store_additions：新增', '甲店長', f"RAW INSERT INTO purchase_request_store_additions(tenant_id,campaign_id,store_id,sku_id,qty_added,request_key) VALUES ({T},900,901,900,1,gen_random_uuid())", '請購單')
case('purchase_returns：新增', '甲店長', f"RAW INSERT INTO purchase_returns(tenant_id,return_no,supplier_id,source_location_id,reason,created_by) VALUES ({T},'X',900,900,'測試原因',{OP})", '採購退貨單')
case('purchase_return_items：新增', '甲店長', "RAW INSERT INTO purchase_return_items(return_id,sku_id,qty,unit_cost) VALUES (1,900,1,1)", '採購退貨單')
case('供應商：函式新增', '甲店長', "SELECT rpc_upsert_supplier(NULL,'VX','測試原因')", '供應商')
case('供應商：直接改', '甲店長', "RAW UPDATE suppliers SET name='x' WHERE id=900", '供應商')
case('供應商品項：直接改', '甲店長', "RAW UPDATE supplier_skus SET default_unit_cost=1 WHERE sku_id=900", '供應商')
case('總倉團結單：整筆退回、不會只結團', '甲店長', f"SELECT rpc_close_campaign(900,{OP})", '')
case('門市：函式改', '甲店長', "SELECT rpc_upsert_store(901,'SA','測試甲店',901,9)", '門市設定')
case('門市：函式新增', '甲店長', "SELECT rpc_upsert_store(NULL,'SX','新店')", '')
case('門市：直接改', '甲店長', "RAW UPDATE stores SET pickup_window_days=9 WHERE id=901", '門市設定')
case('倉庫：直接改', '甲店長', "RAW UPDATE locations SET name='x' WHERE id=901", '倉庫設定')

# ---------- 總倉派貨 ----------
PW, PI = '撿貨單', '撿貨明細'
case('撿貨單：新增', '甲店長', f"RAW INSERT INTO picking_waves(tenant_id,wave_code,wave_date) VALUES ({T},'X',current_date)", PW)
case('撿貨單：取消', '甲店長', "RAW UPDATE picking_waves SET status='cancelled' WHERE id=9401", PW)
case('撿貨單：沒收回就取消重派單', '甲店長', "RAW UPDATE picking_waves SET status='cancelled' WHERE id=9402", PW)
case('撿貨單：改合計', '甲店長', "RAW UPDATE picking_waves SET total_qty=99 WHERE id=9401", PW)
case('撿貨單：刪除', '甲店長', "RAW DELETE FROM picking_waves WHERE id=9401", PW)
case('撿貨明細：加一列', '甲店長', f"RAW INSERT INTO picking_wave_items(tenant_id,wave_id,sku_id,store_id,qty) VALUES ({T},9401,901,901,1)", PI)
case('撿貨明細：改數量', '甲店長', "RAW UPDATE picking_wave_items SET qty=99 WHERE id=9401", PI)
case('撿貨明細：減數量', '甲店長', "RAW UPDATE picking_wave_items SET qty=1 WHERE id=9402", PI)
case('撿貨明細：換店', '甲店長', "RAW UPDATE picking_wave_items SET store_id=903 WHERE id=9402", PI)
case('撿貨明細：填已撿', '甲店長', "RAW UPDATE picking_wave_items SET picked_qty=1 WHERE id=9401", PI)
case('撿貨明細：刪', '甲店長', "RAW DELETE FROM picking_wave_items WHERE id=9402", PI)
case('撿貨明細：函式加列', '甲店長', f"SELECT rpc_add_wave_item(9401,901,901,1,{OP})", '')
case('撿貨明細：函式改已撿', '甲店長', f"SELECT rpc_set_picked_qty(9401,900,901,1,{OP})", '')
case('撿貨明細：只有移入、沒有移出', '甲店長', f"RAW INSERT INTO picking_wave_audit_log(tenant_id,wave_id,action,before_value,after_value,created_by) VALUES ({T},9401,'item_added','{{}}','{{\"store_id\":901,\"sku_id\":901,\"qty\":1}}',{OP}); INSERT INTO picking_wave_items(tenant_id,wave_id,sku_id,store_id,qty) VALUES ({T},9401,901,901,1)", PI)
case('會員搬店：撿貨單跟著換店', '甲店長', f"SELECT rpc_move_member_to_store(9012,902,{OP},true)", None,
     "SELECT (SELECT home_store_id FROM members WHERE id=9012)=902 AND (SELECT sum(qty) FROM picking_wave_items WHERE wave_id=9401 AND store_id=901)=2 AND (SELECT sum(qty) FROM picking_wave_items WHERE wave_id=9401 AND store_id=902)=4 AND (SELECT total_qty FROM picking_waves WHERE id=9401)=6")
case('會員搬店：從別家搬進來', '甲店長', f"SELECT rpc_move_member_to_store(9021,901,{OP},true)", None, "SELECT home_store_id=901 FROM members WHERE id=9021")
case('收貨：自己店', '甲店長', f"SELECT rpc_receive_transfer(9301,'[{{\"transfer_item_id\":9301,\"qty_received\":10}}]',{OP})", None, "SELECT status='received' FROM transfers WHERE id=9301")
case('取消收貨：連帶撤回重派草稿', '甲店長', f"SELECT rpc_unreceive_transfer(9306,{OP},'測試原因')", None, "SELECT (SELECT status FROM transfers WHERE id=9306)='shipped' AND (SELECT status FROM picking_waves WHERE id=9402)='cancelled'")
W = "(SELECT coalesce(string_agg(sku_id||':'||store_id||':'||qty::int,',' ORDER BY sku_id,store_id),'') FROM picking_wave_items WHERE wave_id=9403)"
W0 = {902: '902:901:3', 903: '903:901:3,903:902:1', 904: '904:901:5'}
def moved(sku, to): return "SELECT " + W + "='" + ','.join(to if k == sku else v for k, v in W0.items()) + "'"
case('會員搬店：整列換店', '甲店長', f"SELECT rpc_move_member_to_store(9014,902,{OP},true)", None, moved(902, '902:902:3'))
case('會員搬店：併進對方已有的列、原列刪除', '甲店長', f"SELECT rpc_move_member_to_store(9015,902,{OP},true)", None, moved(903, '903:902:4'))
case('會員搬店：對方另開一列', '甲店長', f"SELECT rpc_move_member_to_store(9016,902,{OP},true)", None, moved(904, '904:901:2,904:902:3'))
case('會員搬店：貨在店、走空中轉', '甲店長', f"SELECT rpc_move_member_to_store(9017,902,{OP},true)", None, "SELECT EXISTS(SELECT 1 FROM transfers WHERE customer_order_id=9114 AND source_location=901 AND dest_location=902)")
case('空中轉建單', '甲店長', f"SELECT rpc_transfer_order_to_store(9114,902,NULL,NULL,{OP},'x',true)")
case('空中轉：沒有貨、空單自動收掉', '甲店長', "RAW WITH x AS (INSERT INTO transfers(tenant_id,transfer_no,source_location,dest_location,status,transfer_type,customer_order_id) VALUES (%s,'TE',901,902,'draft','store_to_store',9114) RETURNING id) SELECT 1 FROM x; DELETE FROM transfers WHERE transfer_no='TE'" % T)
case('自開團結單', '甲店長', f"SELECT rpc_close_campaign(901,{OP})", None, "SELECT status<>'open' FROM group_buy_campaigns WHERE id=901")
def imp(label): return f"SELECT rpc_stage_member_import('BX','lele','[{{\"external_id\":\"E1\",\"name_raw\":\"匯入人\",\"label\":\"{label}\",\"wallet_balance\":\"300\"}}]'); SELECT rpc_commit_member_import('BX',500)"
case('匯入會員：自己店、帶儲值金', '甲店長', imp(A), None, "SELECT b.balance=300 FROM members m JOIN wallet_balances b ON b.member_id=m.id WHERE m.external_id='E1'")
case('匯入會員：別家店、帶儲值金', '甲店長', imp(B), NW)
case('匯入會員：店名對不到、會自動開新門市', '甲店長', imp('沒這家店'), '分店帳號不能新增或修改')
case('門市合併：函式', '甲店長', f"SELECT rpc_merge_stores(903,902,{OP},true)", '')
TD = '只能刪除自己店的自由轉貨草稿'
case('調撥刪除：自己店自由轉貨草稿', '甲店長', "SELECT rpc_delete_free_transfer(9303)", None, "SELECT NOT EXISTS(SELECT 1 FROM transfers WHERE id=9303)")
case('調撥刪除：別家店草稿', '甲店長', "RAW DELETE FROM transfers WHERE id=9304", TD)
case('調撥刪除：總倉派貨草稿', '甲店長', "RAW DELETE FROM transfers WHERE id=9305", TD)
case('調撥刪除：已出貨', '甲店長', "RAW DELETE FROM transfers WHERE id=9301", TD)

# ---------------------------------------------------------------------------
class Pg:
    def __init__(s, a):
        s.a = a
        s.env = {**os.environ, 'PGCLIENTENCODING': 'UTF8', 'PGOPTIONS': '-c client_min_messages=error -c search_path=public,extensions'}
    def _go(s, db, args, stdin, err):
        return subprocess.run([s.a.psql, '-X', '-q', '-At', '-h', '127.0.0.1', '-p', str(s.a.port), '-U', 'postgres', '-d', db, *args],
                              input=stdin, stdout=subprocess.PIPE, stderr=err, encoding='utf8', errors='replace', env=s.env)
    def __call__(s, db, *args):
        r = s._go(db, args, None, subprocess.PIPE)
        return r.stdout, r.stderr
    def script(s, db, text):    # 錯誤訊息跟輸出照順序排在一起
        return s._go(db, [], text, subprocess.STDOUT).stdout

def run(pg, db, cases):
    s = []
    for i, (name, who, sql, _, check) in enumerate(cases):
        dbrole, cl = ACTORS[who]
        raw = sql.startswith('RAW ')
        sql = sql[4:] if raw else sql
        s += [f'\\echo @@CASE {i}', 'BEGIN;', f"DO $q$ BEGIN PERFORM set_config('request.jwt.claims',$j${cl}$j$,true); END $q$;"]
        if not raw: s.append(f'SET LOCAL ROLE {dbrole};')
        s += [sql + ';', 'RESET ROLE;', 'SET CONSTRAINTS ALL IMMEDIATE;']
        if check: s += ['\\echo @@CHECK', check + ';', '\\echo @@END']
        s.append('ROLLBACK;')
    out = pg.script(db, '\n'.join(s))
    res = []
    for blk in out.split('@@CASE ')[1:]:
        err = re.search(r'ERROR:\s+(.*)', blk)
        chk = re.search(r'@@CHECK\n(.*?)\n?@@END', blk, re.S)
        res.append((err.group(1).strip() if err else None, chk.group(1).strip() if chk else None))
    return res

def norm(x):
    return None if x is None else re.sub(r'\d+', '#', x)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--psql', default='psql'); ap.add_argument('--port', type=int, required=True)
    ap.add_argument('--template', required=True); ap.add_argument('--keep', action='store_true')
    ap.add_argument('--jobs', type=int, default=8)
    a = ap.parse_args(); pg = Pg(a); sys.stdout.reconfigure(encoding='utf8')
    P, G = 'fscope_plain', 'fscope_guard'
    for d in (P, G):
        pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}')
        pg('postgres', '-c', f'CREATE DATABASE {d} TEMPLATE {a.template}')
        _, e = pg(d, '-v', 'ON_ERROR_STOP=1', '-f', str(HERE / 'seed.sql'))
        if e: sys.exit('seed 失敗：' + e)
    for _ in range(2):      # 套兩次＝可重貼
        _, e = pg(G, '-v', 'ON_ERROR_STOP=1', '-f', str(MIG))
        if e: sys.exit('migration 失敗：' + e)
    # 第三、四段平行跑：每條線各用一份複製庫，才不會互相等鎖
    n = max(1, a.jobs); pool = queue.Queue()
    for k in range(n):
        for d in (P, G):
            pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}_{k}')
            _, e = pg('postgres', '-c', f'CREATE DATABASE {d}_{k} TEMPLATE {d}')
            if e: sys.exit('複製庫失敗：' + e)
        pool.put(k)
    def par(fn, items):
        def one(x):
            k = pool.get()
            try: return fn(x, f'{P}_{k}', f'{G}_{k}')
            finally: pool.put(k)
        with ThreadPoolExecutor(n) as ex: return list(ex.map(one, items))
    bad = 0
    def report(ok, name, detail=''):
        nonlocal bad
        bad += (not ok)
        print(('PASS ' if ok else 'FAIL ') + name + (('  | ' + str(detail)) if detail else ''))

    print('== 一、分店帳號 ==')
    g, p = run(pg, G, C), run(pg, P, C)
    for c, (ge, gc), (pe, pc) in zip(C, g, p):
        name, who, _, exp, check = c
        if exp is None:
            report(ge is None and (check is None or gc == 't'), f'{name}〔{who}〕可以做', ge or (gc if check and gc != 't' else ''))
            if not name.startswith('擋下後'):
                report(pe is None and pc == gc, f'  └ 跟沒裝之前結果相同', pe or '')
        else:
            report(ge is not None and exp in ge, f'{name}〔{who}〕擋下', ge)

    print('== 二、拿掉全部觸發器：靠觸發器擋的案例要變成擋不住 ==')
    owned = [i for i, c in enumerate(C) if c[3] is not None and p[i][0] is None]
    other = [i for i, c in enumerate(C) if c[3] is not None and p[i][0] is not None]
    print(f'  靠觸發器擋的 {len(owned)} 個；原本就有別的檢查擋住的 {len(other)} 個：')
    for i in other: print('   -', C[i][0], '|', p[i][0][:70])

    print('== 三、總部／空角色／無 JWT／service_role：有裝沒裝結果逐案相同 ==')
    def hq(who, dp, dg):
        cs = [(c[0], who, c[2], None, c[4]) for c in C if not c[0].startswith('擋下後')]
        return who, cs, run(pg, dg, cs), run(pg, dp, cs)
    for who, cs, x, y in par(hq, HQ):
        diff = [(c[0], u, v) for c, u, v in zip(cs, x, y) if (norm(u[0]), u[1]) != (norm(v[0]), v[1])]
        ok = sum(1 for u in x if u[0] is None)
        report(not diff and len(x) == len(cs), f'{who}：{len(cs)} 案相同（其中 {ok} 案成功執行）', diff[:3] or '')

    print('== 四、逐一拿掉每個觸發器，都要有案例變紅 ==')
    trg, _ = pg(G, '-c', "SELECT t.tgrelid::regclass||' '||t.tgname FROM pg_trigger t JOIN pg_proc f ON f.oid=t.tgfoid WHERE f.proname LIKE '\\_finance\\_scope\\_%' ORDER BY 1")
    def off(line, dp, dg):
        tbl, tg = line.split(' ')
        pg(dg, '-c', f'ALTER TABLE {tbl} DISABLE TRIGGER {tg}')
        r = run(pg, dg, C)
        pg(dg, '-c', f'ALTER TABLE {tbl} ENABLE TRIGGER {tg}')
        return tbl, tg, r
    for tbl, tg, r in par(off, [x for x in trg.split('\n') if x.strip()]):
        red = [c[0] for c, (e, k), (e0, _) in zip(C, r, g) if norm(e) != norm(e0)]
        report(bool(red), f'{tbl}.{tg}', f'{len(red)} 案變紅：{red[0]}' if red else '沒有案例變紅')

    print('== 五、總部整批作業需要的 ALTER TABLE、退回、餘額 ==')
    o, _ = pg(G, '-c', "SELECT count(*) FROM wallet_balances b WHERE b.balance<>(SELECT COALESCE(sum(change),0) FROM wallet_ledger l WHERE l.member_id=b.member_id)")
    report(o.strip() == '0', '全庫餘額＝流水加總')
    snap = "SELECT md5(string_agg(x,'' ORDER BY x)) FROM (SELECT pg_get_triggerdef(oid) x FROM pg_trigger WHERE NOT tgisinternal UNION ALL SELECT md5(prosrc)||oid::regprocedure FROM pg_proc WHERE pronamespace='public'::regnamespace) q"
    for _ in range(2):
        _, e = pg(G, '-v', 'ON_ERROR_STOP=1', '-f', str(ROLLBACK))
        if e: report(False, 'rollback', e)
    report(pg(G, '-c', snap)[0] == pg(P, '-c', snap)[0], '退回後，所有觸發器與函式跟沒裝之前逐字相同')
    for k in range(n):
        for d in (P, G): pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}_{k}')
    if not a.keep:
        for d in (P, G): pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}')
    print(f'== 結束：{"全部通過" if not bad else str(bad) + " 項失敗"} ==')
    sys.exit(1 if bad else 0)

if __name__ == '__main__': main()
