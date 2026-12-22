#!/usr/bin/env python3
"""速度：裝與不裝輪流各跑 5 次取中位數。要先用 run.py --keep 留下 oscope_g0。
兩個庫都從同一份複製（一個再退回），才不會量到資料檔鬆緊的差別。

  python perf.py --psql <psql.exe> --port 58436
"""
import argparse, re, statistics, sys
import run
from flows import OP
T = run.T
BIG = f"""INSERT INTO products(id,tenant_id,product_code,name,status) OVERRIDING SYSTEM VALUE VALUES (7000,{T},'PF','速度','active') ON CONFLICT DO NOTHING;
INSERT INTO skus(id,tenant_id,product_id,sku_code,status) OVERRIDING SYSTEM VALUE SELECT 700000+g,{T},7000,'PF'||g,'active' FROM generate_series(1,5000) g ON CONFLICT DO NOTHING;
INSERT INTO transfers(id,tenant_id,transfer_no,source_location,dest_location,status,transfer_type,shipped_at) OVERRIDING SYSTEM VALUE
 VALUES (700001,{T},'PF1',900,901,'shipped','hq_to_store',now()),(700002,{T},'PF2',900,901,'shipped','hq_to_store',now()),(700003,{T},'PF3',900,901,'draft','hq_to_store',NULL);
SELECT setval(pg_get_serial_sequence(t,'id'),9000000) FROM unnest(ARRAY['transfer_items','campaign_items','customer_orders','customer_order_items']) t;
INSERT INTO transfer_items(transfer_id,sku_id,qty_requested,qty_shipped) SELECT 700001,700000+g,1,1 FROM generate_series(1,500) g;
INSERT INTO transfer_items(transfer_id,sku_id,qty_requested,qty_shipped) SELECT 700002,700000+g,1,1 FROM generate_series(1,200) g;"""
R = lambda t: f"SELECT count(*) FROM (SELECT rpc_receive_transfer({t},(SELECT jsonb_agg(jsonb_build_object('transfer_item_id',id,'qty_received',1)) FROM transfer_items WHERE transfer_id={t}),{OP})) q"
CASES = [
    ('總部派貨：一次寫 10,000 筆出庫＋明細', 'hq_manager', f"""WITH m AS (INSERT INTO stock_movements(tenant_id,location_id,sku_id,quantity,movement_type,source_doc_type,source_doc_id,operator_id)
      SELECT {T},900,700000+(g%5000)+1,1,'manual_adjust','x',1,{OP} FROM generate_series(1,10000) g RETURNING 1), i AS (INSERT INTO transfer_items(transfer_id,sku_id,qty_requested,qty_shipped) SELECT 700003,700000+(g%5000)+1,1,1 FROM generate_series(1,10000) g RETURNING 1) SELECT (SELECT count(*) FROM m)+(SELECT count(*) FROM i)"""),
    ('總部收貨：500 個品項一張單', 'hq_manager', R(700001)),
    ('店家收貨：200 個品項一張單', '甲店長', R(700002)),
    ('店家收貨：500 個品項一張單', '甲店長', R(700001)),
]
ap = argparse.ArgumentParser(); ap.add_argument('--psql', default='psql'); ap.add_argument('--port', type=int, required=True)
pg = run.fin.Pg(ap.parse_args()); pg.env['LC_MESSAGES'] = 'C'; sys.stdout.reconfigure(encoding='utf8')
A, B = 'oscope_perf_off', 'oscope_perf_on'
for d in (A, B):
    pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}'); pg('postgres', '-c', f'CREATE DATABASE {d} TEMPLATE oscope_g0')
pg(A, '-f', str(run.ROLLBACK))
def ms(db, who, sql):
    r = pg.script(db, f"BEGIN;\n{BIG}\nSELECT set_config('request.jwt.claims',$j${run.fin.ACTORS[who][1]}$j$,true);\n\\timing on\n{sql};\nSET CONSTRAINTS ALL IMMEDIATE;\n\\timing off\nROLLBACK;")
    if 'ERROR' in r: sys.exit(r)
    return sum(float(x) for x in re.findall(r'Time: ([\d.]+) ms', r))
for name, who, sql in CASES:
    x = [(ms(A, who, sql), ms(B, who, sql)) for _ in range(5)]
    p, g = (statistics.median(v) for v in zip(*x))
    print(f'{name}〔{who}〕：沒裝 {p:.0f} 毫秒、裝了 {g:.0f} 毫秒，差 {g-p:+.0f} 毫秒')
for d in (A, B): pg('postgres', '-c', f'DROP DATABASE IF EXISTS {d}')
