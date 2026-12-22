#!/usr/bin/env python3
"""沖銷不超過淨扣款（20261222000400）的本機測試。只連本機臨時庫，不連任何遠端。

  python run.py --psql <psql.exe> --port 58437 --template nerp [--extra 另一批.sql]

template 是「已套完舊 migration、還沒套 20261222000400、沒有資料」的庫。
自己建 wrev_old（底版）、wrev_new（新版）；有 --extra 再建 wrev_ext（另一批＋新版），跑完刪掉。
單人案例每案一個交易、最後 ROLLBACK；兩人同時的案例各用自己的會員與訂單，真的提交。
"""
import argparse, json, os, pathlib, re, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent
MIG = HERE.parents[2] / 'supabase/migrations/20261222000400_wallet_reverse_net_guard.sql'
ROLLBACK, VERIFY = HERE.parent / 'rollback.sql', HERE.parent / 'verify.sql'
T, OP = "'11111111-1111-1111-1111-111111111111'", "'22222222-2222-2222-2222-222222222222'"

def jwt(role, stores=None):
    m = {'tenant_id': T.strip("'"), 'role': role}
    if stores: m['stores'] = stores
    return json.dumps({'sub': OP.strip("'"), 'role': 'authenticated', 'tenant_id': T.strip("'"), 'app_metadata': m}, ensure_ascii=False)
OWNER, STORE = jwt('owner'), jwt('store_manager', ['測試甲店'])

def blocked(x): return f'這張訂單已經退過 {x} 元，不能再整筆沖銷。要全部退回，請先沖銷那筆退款，再沖銷這筆扣款。'
def cancelled(x): return f'這張訂單已經取消，儲值金已經退過 {x} 元，不用再沖銷。'
def pay(n, amt=200): return f'SELECT rpc_wallet_pay_order({2000+n},{amt},{OP})'
def refund(n, amt=100): return f"SELECT rpc_wallet_partial_refund({2000+n},{amt},'測試退款原因',{OP})"
def rev(n, typ='spend', k=1): return f"SELECT t.rev(t.lid({2000+n},'{typ}',{k}))"
def manual(n, fn): return {'topup': f"SELECT rpc_wallet_topup({T},{1000+n},50,'cash','manual',NULL,{OP})",
                           'spend': f"SELECT rpc_wallet_spend({T},{1000+n},50,'manual',NULL,{OP})",
                           'refund': f"SELECT rpc_wallet_refund({T},{1000+n},50,'manual',NULL,'測試退款原因',{OP})",
                           'adjust': f"SELECT rpc_wallet_adjust({T},{1000+n},-50,'測試調整原因',{OP})"}[fn]
REVLAST = "SELECT t.rev((SELECT max(id) FROM wallet_ledger WHERE member_id=%d))"

# (名稱, 編號, [(動作, 預期 'OK' 或訊息)], 最後的 淨扣款|訂單已付|付款狀態 (None=不看), 最後餘額, 底版結果是否不同, 查餘額的會員)
CASES = []
def case(name, n, steps, final, bal, old_red=False, member=None): CASES.append((name, n, steps, final, bal, old_red, member or 1000 + n))
OK = 'OK'
case('付200、退100、沖銷扣款→擋', 1, [(pay(1), OK), (refund(1), OK), (rev(1), blocked(100))], '100|100|paid', 900, True)
case('退款有小數→訊息不帶多餘的零', 1, [(pay(1), OK), (refund(1, 50.5), OK), (rev(1), blocked('50.5'))], '149.5|149.5|paid', 850.5, True)
case('分兩次退→訊息是合計', 1, [(pay(1), OK), (refund(1, 30), OK), (refund(1, 20), OK), (rev(1), blocked(50))], '150|150|paid', 850, True)
case('沒退過→沖銷照過', 2, [(pay(2), OK), (rev(2), OK)], '0|0|unpaid', 1000)
case('沖銷過再沖銷一次→照舊擋', 2, [(pay(2), OK), (rev(2), OK), (rev(2), 'ledger # already reversed')], '0|0|unpaid', 1000)
case('全額退款後沖銷→擋', 3, [(pay(3), OK), (refund(3, 200), OK), (rev(3), blocked(200))], '0|0|unpaid', 1000, True)
case('先沖銷退款、再沖銷扣款→剛好全退', 4, [(pay(4), OK), (refund(4), OK), (rev(4), blocked(100)), (rev(4, 'refund'), OK), (rev(4), OK)], '0|0|unpaid', 1000)
case('同單兩筆扣款各自沖銷→都過', 5, [(pay(5, 120), OK), (pay(5, 80), OK), (rev(5, k=2), OK), (rev(5), OK)], '0|0|unpaid', 1000)
case('同單兩筆扣款、退過50→沖銷一筆過、另一筆擋', 5, [(pay(5, 120), OK), (pay(5, 80), OK), (refund(5, 50), OK), (rev(5), OK), (rev(5, k=2), blocked(50))], '30|30|paid', 970, True)
case('撤銷取貨自動退款後沖銷→擋', 6, [(f"SELECT rpc_undo_pickup(2006,{OP},'測試')", OK), (rev(6), blocked(200))], '0|0|unpaid', 1000, True)
case('取消訂單自動退款後沖銷→擋', 7, [(pay(7), OK), (f"SELECT rpc_cancel_aid_order(2007,'測試',{OP})", OK), (rev(7), cancelled(200))], None, 1000, True)
case('部分退款後取消、沖銷→擋，金額是合計', 7, [(pay(7), OK), (refund(7, 50), OK), (f"SELECT rpc_cancel_aid_order(2007,'測試',{OP})", OK), (rev(7), cancelled(200))], None, 1000, True)
case('已取消但沒退過→沖銷照過', 13, [(rev(13), OK)], '0|0|unpaid', 1000)
case('已取消→沖銷退款照舊不擋', 7, [(pay(7), OK), (f"SELECT rpc_cancel_aid_order(2007,'測試',{OP})", OK), (rev(7, 'refund'), OK)], '200|400|paid', 800)
case('取消後復原（重新扣款）→沖銷新的那筆過', 7, [(pay(7), OK), (f"SELECT rpc_cancel_aid_order(2007,'測試',{OP})", OK), (f"SELECT rpc_restore_cancelled_order(2007,{OP},'測試復原')", OK), (rev(7, k=-1), OK)], '0|0|unpaid', 1000)
case('互助單退回自動退款後沖銷→擋', 8, [(f"SELECT rpc_return_aid_order(2008,'測試原因',{OP})", OK), (rev(8), cancelled(200))], None, 1000, True)
case('整筆退完又重新付款→沖銷新的那筆過', 9, [(pay(9), OK), (refund(9, 200), OK), (pay(9), OK), (rev(9, k=2), OK)], '0|0|unpaid', 1000)
case('整筆退完又重新付款→沖銷新的之後，舊的那筆擋', 9, [(pay(9), OK), (refund(9, 200), OK), (pay(9), OK), (rev(9, k=2), OK), (rev(9), blocked(200))], '0|0|unpaid', 1000, True)
case('會員合併後、退過→沖銷擋', 10, [(pay(10), OK), (refund(10), OK), (f"SELECT rpc_merge_member(1010,1910,{OP},'測試合併')", OK), (rev(10), blocked(100))], '100|100|paid', 1900, True, 1910)
case('會員合併後、合併後才退→沖銷擋', 10, [(pay(10), OK), (f"SELECT rpc_merge_member(1010,1910,{OP},'測試合併')", OK), (refund(10), OK), (rev(10), blocked(100))], '100|100|paid', 1900, True, 1910)
case('會員合併後、沒退過→沖銷過', 10, [(pay(10), OK), (f"SELECT rpc_merge_member(1010,1910,{OP},'測試合併')", OK), (rev(10), OK)], '0|0|unpaid', 2000, False, 1910)
case('沒掛訂單：沖銷加值', 11, [(manual(11, 'topup'), OK), (REVLAST % 1011, OK)], None, 1000)
case('沒掛訂單：沖銷扣款', 11, [(manual(11, 'spend'), OK), (REVLAST % 1011, OK)], None, 1000)
case('沒掛訂單：沖銷退款', 11, [(manual(11, 'refund'), OK), (REVLAST % 1011, OK)], None, 1000)
case('沒掛訂單：沖銷調整', 11, [(manual(11, 'adjust'), OK), (REVLAST % 1011, OK)], None, 1000)
case('沖銷會變負數→照舊擋', 11, [(f"SELECT rpc_wallet_spend({T},1011,980,'manual',NULL,{OP})", OK), ("SELECT t.rev((SELECT min(id) FROM wallet_ledger WHERE member_id=1011))", 'reverse would make balance negative: current=#, undoing=#')], None, 20)
case('原因太短→照舊擋', 11, [(pay(11), OK), (f"SELECT rpc_wallet_reverse({T},t.lid(2011,'spend',1),'短',{OP})", 'reason required (>=# chars)')], '200|200|paid', 800)
case('沖銷一筆沖銷→照舊擋', 11, [(pay(11), OK), (rev(11), OK), (rev(11, 'reversal'), 'cannot reverse a reversal (id=#)')], '0|0|unpaid', 1000)
# 淨扣款為負的單（見 main）
OVER = ('淨扣款為負的單→沖銷退款照過', 12, [(rev(12, 'refund'), OK)], '0|100|unpaid', 1000, False, 1012)
CROSS = ('別家會員在自己店的單：退過→擋', 50, [(pay(50), OK), (refund(50), OK), (rev(50), blocked(100))], '100|100|paid', 900, True, 1050)
CROSS2 = ('別家會員在自己店的單：先沖銷退款再沖銷扣款→過', 51, [(pay(51), OK), (refund(51), OK), (rev(51, 'refund'), OK), (rev(51), OK)], '0|0|unpaid', 1000, False, 1051)

class Pg:
    def __init__(s, a):
        s.a, s.env = a, {**os.environ, 'PGCLIENTENCODING': 'UTF8', 'PGOPTIONS': '-c client_min_messages=error -c search_path=public,extensions'}
    def cmd(s, db, *x): return [s.a.psql, '-X', '-q', '-At', '-h', '127.0.0.1', '-p', str(s.a.port), '-U', 'postgres', '-d', db, *x]
    def __call__(s, db, *x, stdin=None):    # -c 的內容改走 stdin：Windows 命令列會把中文轉壞
        x = list(x); q = []
        while '-c' in x: i = x.index('-c'); q.append(x[i + 1]); del x[i:i + 2]
        if q: stdin = ';\n'.join(q) + ';\n'
        r = subprocess.run(s.cmd(db, *x), input=stdin, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding='utf8', errors='replace', env=s.env)
        return r.stdout.strip()
    def file(s, db, p, *x): return s(db, *x, '-f', str(p))
    def clone(s, db, tpl):
        s('postgres', '-c', f'DROP DATABASE IF EXISTS {db}')
        o = s('postgres', '-c', f'CREATE DATABASE {db} TEMPLATE {tpl}')
        if o: sys.exit('建庫失敗：' + o)

def mask(x): return x if x.startswith('這張訂單') else re.sub(r'\d+(\.\d+)?', '#', x)

def solo(pg, db, cases, claims):
    s = []
    for c in cases:
        s += ['\\echo @@CASE', 'BEGIN;', f"DO $q$ BEGIN PERFORM set_config('request.jwt.claims',$j${claims}$j$,true); END $q$;", 'SET LOCAL ROLE authenticated;']
        for sql, _ in c[2]:
            s += [f'SELECT t.dump({c[6]},{2000+c[1]}) AS d \\gset b_', f'SELECT t.try($s${sql}$s$) AS r \\gset',
                  '\\echo @@R :r', f"SELECT '@@SAME '||(t.dump({c[6]},{2000+c[1]}) = :'b_d');"]
        s += ['SET CONSTRAINTS ALL IMMEDIATE;', f"SELECT '@@SUM '||t.sum({2000+c[1]});", f"SELECT '@@BAL '||trim_scale(balance) FROM wallet_balances WHERE member_id={c[6]};",
              f"SELECT '@@DUMP '||t.dump({c[6]},{2000+c[1]});", 'ROLLBACK;']
    res = []
    for blk in pg(db, stdin='\n'.join(s)).split('@@CASE')[1:]:
        g = lambda k: re.findall(rf'^@@{k} (.*)$', blk, re.M)
        res.append(dict(r=g('R'), same=g('SAME'), sum=(g('SUM') or [''])[0], bal=(g('BAL') or [''])[0], dump=g('DUMP'), raw=blk))
    return res

def good(c, x):
    want = [e for _, e in c[2]]
    ok = [mask(r) for r in x['r']] == want and (c[3] is None or x['sum'] == c[3]) and x['bal'] == str(c[4]) and 'ERROR' not in x['raw']
    return ok and all(same == 'true' for same, e in zip(x['same'], want) if e != OK)   # 擋下時一個字都沒動

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--psql', default='psql'); ap.add_argument('--port', type=int, required=True)
    ap.add_argument('--template', required=True); ap.add_argument('--extra')
    a = ap.parse_args(); pg = Pg(a); sys.stdout.reconfigure(encoding='utf8'); bad = 0
    def report(ok, name, detail=''):
        nonlocal bad
        bad += (not ok); print(('PASS ' if ok else 'FAIL ') + name + (f'  | {detail}' if detail else ''))
    STOP = ('-v', 'ON_ERROR_STOP=1')
    META = "SELECT pg_get_functiondef(oid)||COALESCE(proacl::text,'-')||COALESCE(obj_description(oid),'-')||proowner FROM pg_proc WHERE oid='rpc_wallet_reverse(uuid,bigint,text,uuid)'::regprocedure"
    ACL = "SELECT proacl::text||obj_description(oid)||proowner||prosecdef||COALESCE(proconfig::text,'-')||pg_get_function_arguments(oid)||pg_get_function_result(oid) FROM pg_proc WHERE oid='rpc_wallet_reverse(uuid,bigint,text,uuid)'::regprocedure"

    O, N, X = 'wrev_old', 'wrev_new', 'wrev_ext'
    pg.clone(O, a.template)
    e = pg.file(O, HERE / 'seed.sql', *STOP)
    if 'ERROR' in e: sys.exit('seed 失敗：' + e)
    # 造一張淨扣款為負的單
    e = pg(O, *STOP, '-c', pay(12), '-c', refund(12), '-c', rev(12))
    if 'ERROR' in e: sys.exit('造單失敗：' + e)
    pg.clone(N, O)

    print('== 一、套用、重貼、退回、底版不符 ==')
    old_meta, old_acl = pg(O, '-c', META), pg(O, '-c', ACL)
    for i in (1, 2): report(not (e := pg.file(N, MIG, *STOP)), f'第 {i} 次貼', e)
    v = [l for l in pg.file(N, VERIFY).split('\n')]
    report(sum('|通過' in l for l in v) == 4 and '不通過' not in ''.join(v), '只讀驗收 4 項通過', v[-1])
    v = pg.file(O, VERIFY); report('1|沖銷功能是新版|不通過' in v, '沒套之前，驗收會說不通過')
    report(pg(N, '-c', ACL) == old_acl, '簽名、權限、說明、擁有者跟底版相同')
    new_meta = pg(N, '-c', META)
    for i in (1, 2): report(not (e := pg.file(N, ROLLBACK, *STOP)), f'第 {i} 次退回', e)
    crlf = lambda s: s.replace('\r', '')
    report(crlf(pg(N, '-c', META)) == crlf(old_meta), '退回後，函式全文跟底版逐字相同')
    pg.file(N, MIG, *STOP); report(pg(N, '-c', META) == new_meta, '退回後可以再套回新版')
    pg.clone('wrev_bad', N)
    pg('wrev_bad', '-c', "DO $x$ BEGIN EXECUTE replace(pg_get_functiondef('rpc_wallet_reverse(uuid,bigint,text,uuid)'::regprocedure),'>=4 chars','>=5 chars'); END $x$")
    m = pg('wrev_bad', '-c', META)
    for p, nm in ((MIG, '套用'), (ROLLBACK, '退回')):
        e = pg.file('wrev_bad', p)      # 刻意不開 ON_ERROR_STOP：中止後也不能有任何一句生效
        report('前置檢查未通過' in e and pg('wrev_bad', '-c', META) == m, f'線上不是預期版本時{nm}會中止、函式沒動')
    pg('wrev_bad', '-c', 'DROP FUNCTION rpc_wallet_reverse(uuid,bigint,text,uuid)')
    report('找不到函式' in pg.file('wrev_bad', MIG) and pg('wrev_bad', '-c', "SELECT count(*) FROM pg_proc WHERE proname='rpc_wallet_reverse'") == '0', '函式不存在時中止、不會自己建')
    pg('postgres', '-c', 'DROP DATABASE wrev_bad')

    print('== 二、單人案例（總部帳號、店長帳號；舊版對照）==')
    dbs = [(O, '舊版'), (N, '新版')]
    if a.extra:
        pg.clone(X, O)
        for p in (a.extra, MIG):
            e = pg.file(X, p, *STOP)
            if 'ERROR' in e: sys.exit('套用失敗：' + e)
        dbs.append((X, '新版＋另一批'))
    cs = CASES + [OVER, CROSS, CROSS2]
    jobs = {(l, w): (d, cl) for d, l in dbs for w, cl in (('總部', OWNER), ('店長', STORE))}
    with ThreadPoolExecutor(6) as ex: R = dict(zip(jobs, ex.map(lambda j: solo(pg, j[0], cs, j[1]), jobs.values())))
    for i, c in enumerate(cs):
        for (l, w), r in R.items():
            if len(r) != len(cs): sys.exit(f'{l}{w} 案例數不對：' + r[-1]['raw'])
            x = r[i]
            if l != '舊版': report(good(c, x), f'{c[0]}〔{l}・{w}〕', '' if good(c, x) else (x['r'], x['sum'], x['bal'], x['raw'][-300:]))
            elif c[5]: report(not good(c, x) and x['r'][-1] == OK, f'  └ 底版對照：結果不同〔{w}〕', f"底版餘額 {x['bal']}")
        if not c[5] and all(e == OK for _, e in c[2]):
            report(R[('舊版', '總部')][i]['dump'] == R[('新版', '總部')][i]['dump'] != [], '  └ 流水、餘額、訂單、操作紀錄跟舊版逐字相同')

    print('== 三、兩人同時（真的提交）==')
    def bg(db, sql):
        p = subprocess.Popen(pg.cmd(db), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding='utf8', errors='replace', env=pg.env)
        p.stdin.write(';\n'.join(sql) + ';\n'); p.stdin.close(); p.stdin = None
        return p
    def two(db, n, first, second, setup=(), gap=0.6):
        for q in (pay(n), *setup):
            if q and 'ERROR' in (e := pg(db, '-c', q)): return 'SETUP ' + e, '', '', ''
        p1 = bg(db, ['BEGIN', *first, 'COMMIT']); time.sleep(gap); p2 = bg(db, [second])
        o1, o2 = p1.communicate()[0], p2.communicate()[0]
        tot = pg(db, '-c', f"SELECT trim_scale(sum(balance)) FROM wallet_balances WHERE member_id IN ({1000+n},{1900+n})")
        return o1, o2, pg(db, '-c', f'SELECT t.sum({2000+n})'), tot
    Z = 'SELECT pg_sleep(1.5)'
    lock = lambda n: f'SELECT 1 FROM customer_orders WHERE id={2000+n} FOR UPDATE'
    def conc(db):
        with ThreadPoolExecutor(6) as ex:
            f = dict(refund_first=ex.submit(two, db, 30, [refund(30), Z], rev(30)),
                     reverse_first=ex.submit(two, db, 31, [rev(31), Z], refund(31)),
                     cross=ex.submit(two, db, 32, [lock(32), Z, refund(32)], rev(32)),
                     two_spends=ex.submit(conc_two_spends, db),
                     owner_changed=ex.submit(conc_owner_changed, db),
                     burst=ex.submit(burst, db))
            return {k: v.result() for k, v in f.items()}
    def conc_two_spends(db):    # 付 120＋80、退 100：兩筆扣款同時被沖銷，只能過一筆
        for q in (pay(34, 120), pay(34, 80), refund(34, 100)): pg(db, '-c', q)
        ps = [bg(db, ['BEGIN', rev(34, k=k), 'SELECT pg_sleep(0.5)', 'COMMIT']) for k in (2, 1)]
        return [p.communicate()[0] for p in ps], pg(db, '-c', 'SELECT t.sum(2034)')
    def conc_owner_changed(db): # 合併後付款、再復原合併：訂單回到原會員，扣款留在本尊 → 兩邊鎖的是不同人的餘額
        for q in (f"SELECT rpc_merge_member(1033,1933,{OP},'測試合併')", pay(33),
                  f"DO $q$ BEGIN PERFORM set_config('request.jwt.claims',$j${OWNER}$j$,true); PERFORM rpc_unmerge_member((SELECT max(id) FROM member_merges WHERE merged_member_id=1033),{OP},'測試復原'); END $q$"):
            if 'ERROR' in (e := pg(db, '-c', q)): return 'SETUP ' + e, '', '', ''
        p1 = bg(db, ['BEGIN', refund(33), Z, 'COMMIT']); time.sleep(0.6); p2 = bg(db, [rev(33)])
        return p1.communicate()[0], p2.communicate()[0], pg(db, '-c', 'SELECT t.sum(2033)'), pg(db, '-c', 'SELECT member_id FROM wallet_ledger WHERE source_id=2033 ORDER BY id LIMIT 1')
    def burst(db):              # 8 張單，每張同時丟 2 個退款＋1 個沖銷，不刻意安排先後
        for n in range(40, 48): pg(db, '-c', pay(n))
        ps = [bg(db, [q]) for n in range(40, 48) for q in (refund(n, 100), rev(n), refund(n, 60))]
        outs = [p.communicate()[0] for p in ps]
        return outs, [pg(db, '-c', f'SELECT t.sum({2000+n})') for n in range(40, 48)]
    todo = [d for d, _ in dbs]
    with ThreadPoolExecutor(3) as ex: CR = dict(zip(todo, ex.map(conc, todo)))
    DL = 'deadlock detected'
    for db, l in dbs[1:]:
        r = CR[db]
        a1 = r['refund_first']; report(blocked(100) in a1[1] and a1[2:] == ('100|100|paid', '1900'), f'退款先、沖銷後→沖銷擋〔{l}〕', a1[2:])
        a1 = r['reverse_first']; report('no wallet payment to refund' in a1[1] and a1[2:] == ('0|0|unpaid', '2000'), f'沖銷先、退款後→退款擋〔{l}〕', a1[2:])
        a1 = r['cross']; report(DL not in a1[0] + a1[1] and blocked(100) in a1[1] and a1[2:] == ('100|100|paid', '1900'), f'退款已鎖訂單、還沒動餘額時沖銷→不互卡、沖銷擋〔{l}〕', a1[2:])
        o, sm = r['two_spends']; report(sum('已經退過 100 元' in x for x in o) >= 1 and float(sm.split('|')[0]) >= 0, f'兩筆扣款同時沖銷→淨扣款不為負〔{l}〕', sm)
        a1 = r['owner_changed']; report(blocked(100) in a1[1] and a1[2].startswith('100|') and a1[3] == '1933', f'訂單與扣款分屬兩位會員時同時退款＋沖銷→擋〔{l}〕', a1[2:] if 'SETUP' not in a1[0] else a1[0])
        o, sm = r['burst']; report(all(float(x.split('|')[0]) >= 0 and x.split('|')[0] == x.split('|')[1] for x in sm) and not any(DL in x for x in o), f'8 張單各 3 人同時→淨扣款都沒變負、跟訂單已付一致〔{l}〕', ' '.join(sm))
        report(pg(db, '-c', "SELECT count(*) FROM wallet_balances b WHERE b.balance<>(SELECT COALESCE(sum(change),0) FROM wallet_ledger l WHERE l.member_id=b.member_id)") == '0', f'全庫餘額＝流水加總〔{l}〕')
    r = CR[O]
    report(r['refund_first'][2].startswith('-100|'), '  └ 底版對照：退款先、沖銷後', r['refund_first'][2:])
    report(DL in r['cross'][0] + r['cross'][1], '  └ 底版對照：互卡，其中一人被系統中斷', r['cross'][2:])
    report(r['owner_changed'][2].startswith('-100|'), '  └ 底版對照：訂單與扣款分屬兩位會員', r['owner_changed'][2:])

    print('== 四、把新加的每一段弄壞，都要有案例變紅 ==')
    src = MIG.read_text(encoding='utf8'); body = src[src.index('CREATE OR REPLACE FUNCTION'):src.index('COMMIT;')]
    def mut(x):
        k, (name, o, n, where) = x
        if o not in body: return False, name, '找不到要改的字'
        db = f'wrev_m{k}'; pg.clone(db, O)
        with tempfile.NamedTemporaryFile('w', suffix='.sql', delete=False, encoding='utf8') as f: f.write(body.replace(o, n, 1))
        e = pg.file(db, f.name, *STOP); os.unlink(f.name)
        if e: return False, name, e
        if where == 'solo': red = [c[0] for c, y in zip(cs, solo(pg, db, cs, OWNER)) if not good(c, y)]
        else:
            y = conc_owner_changed(db); red = ['訂單與扣款分屬兩位會員'] if blocked(100) not in y[1] else []
        pg('postgres', '-c', f'DROP DATABASE {db}')
        return bool(red), name, (f'{len(red)} 案變紅：{red[0]}' if red else '沒有案例變紅')
    M = [('不鎖訂單', "SELECT status INTO v_order_status FROM customer_orders\n     WHERE id = v_orig.source_id AND tenant_id = p_tenant_id FOR UPDATE;", 'NULL;', 'conc'),
         ('不算沖銷列', 'COALESCE(w.reverses, w.id)', 'w.id', 'solo'),
         ('不算退款', "o.type        IN ('spend','refund')", "o.type        IN ('spend')", 'solo'),
         ('剛好等於也擋', 'v_order_net < -v_orig.change', 'v_order_net <= -v_orig.change', 'solo'),
         ('不分訂單', 'AND o.source_id   = v_orig.source_id;', ';', 'solo'),
         ('不分已取消', "v_order_status = 'cancelled'", 'FALSE', 'solo'),
         ('金額不去零', "再沖銷這筆扣款。',\n        trim_scale(v_order_refunded)", "再沖銷這筆扣款。',\n        v_order_refunded", 'solo')]
    for ok, name, d in map(mut, enumerate(M)): report(ok, name, d)

    for d, _ in dbs: pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}')
    print(f'== 結束：{"全部通過" if not bad else str(bad) + " 項失敗"} ==')
    sys.exit(1 if bad else 0)

if __name__ == '__main__': main()
