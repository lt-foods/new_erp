"""店家正常流程：每一步都是獨立、真的提交的交易（不能包在同一筆，否則「同一筆交易」的判斷會失真）。"""
OP = "'33333333-3333-3333-3333-333333333333'"
LT = '(SELECT id FROM transfers ORDER BY created_at DESC, id DESC LIMIT 1)'
LO = '(SELECT id FROM customer_orders ORDER BY created_at DESC, id DESC LIMIT 1)'
def dest(src): return f'(SELECT max(id) FROM customer_orders WHERE transferred_from_order_id={src})'
def tr(o): return f'(SELECT max(id) FROM transfers WHERE customer_order_id={o})'
def leg1(o): return f'(SELECT p.id FROM transfers p JOIN transfers n ON n.id=p.next_transfer_id WHERE n.customer_order_id={o} ORDER BY p.id DESC LIMIT 1)'
def full(t): return f"(SELECT jsonb_agg(jsonb_build_object('transfer_item_id',id,'qty_received',qty_shipped)) FROM transfer_items WHERE transfer_id={t})"
def recv(t, q=None):
    lines = full(t) if q is None else f"(SELECT jsonb_agg(jsonb_build_object('transfer_item_id',id,'qty_received',{q})) FROM transfer_items WHERE transfer_id={t})"
    return f'SELECT rpc_receive_transfer({t},{lines},{OP})'
def unrecv(t): return f"SELECT rpc_unreceive_transfer({t},{OP},'測試原因')"
def pick(o): return f"SELECT rpc_record_pickup({o},(SELECT array_agg(id) FROM customer_order_items WHERE order_id={o} AND status NOT IN ('cancelled','expired','picked_up')),{OP})"
def undo(o): return f"SELECT rpc_undo_pickup({o},{OP},'測試原因')"
def partial(o, to, sku, q, air='false', board='NULL', member='NULL', ch='NULL'):
    return f"SELECT rpc_transfer_order_partial({o},{to},{member},{ch},{OP},'測試原因','[{{\"sku_id\":{sku},\"qty\":{q}}}]'::jsonb,{air},{board})"
def whole(o, to, air='false', member='NULL', ch='NULL'): return f"SELECT rpc_transfer_order_to_store({o},{to},{member},{ch},{OP},'測試原因',{air})"
def consume(b, q): return f'SELECT rpc_consume_aid_board({b},{q},{OP})'
def ship(o): return f'SELECT rpc_ship_aid_order({o},{OP})'
def cancel(o): return f"SELECT rpc_cancel_aid_order({o},'測試原因',{OP})"
def ret(o): return f"SELECT rpc_return_aid_order({o},'測試原因',{OP})"
def arrive(t): return f'SELECT rpc_transfer_arrive_at_hq_batch(ARRAY[{t}]::bigint[],900,{OP})'
def distr(t): return f'SELECT rpc_transfer_distribute_batch(ARRAY[{t}]::bigint[],900,{OP})'
HQRECV = f'SELECT rpc_receive_transfer({LT},NULL,{OP})'
def conf(o): return f'SELECT rpc_store_confirm_aid_order({o},{OP})'
BOARD = lambda store, typ='offer', manual=False: f"(SELECT id FROM mutual_aid_board WHERE offering_store_id={store} AND post_type='{typ}' AND (source_customer_order_id IS NULL)={'true' if manual or typ=='request' else 'false'} ORDER BY id LIMIT 1)"
a, b, hq, ab = '甲店長', '乙店長', 'owner', '甲乙兩店店長'
F = []
def flow(name, *steps): F.append((name, steps))

flow('收貨、取消收貨、再收', (a, recv(8501)), (a, unrecv(8501)), (a, recv(8501)))
flow('短收、總倉沖回、取消收貨、重收足', (a, recv(8511, 8)),
     (hq, f"SELECT rpc_resolve_transfer_item_shortage(8511,'restock_hq','x',{OP})"),
     (hq, f"SELECT rpc_undo_transfer_item_shortage(8511,{OP},'測試原因')"), (a, unrecv(8511)), (a, recv(8511)))
flow('舊短收（總倉已沖回）、取消收貨連帶撤回、重收足', (a, unrecv(8581)), (a, recv(8581)))
flow('改收貨數量', (a, recv(8521, 9)), (a, f"SELECT rpc_adjust_received_transfer(8521,'[{{\"transfer_item_id\":8521,\"qty_received\":10}}]'::jsonb,{OP},'x')"))
flow('整批收貨', (a, f"SELECT rpc_receive_transfer_batch(ARRAY[8531,8551]::bigint[],{OP},NULL,true)"))
flow('登損', (a, recv(8501)), (a, f"SELECT rpc_register_damage(8501,1,'破損',{OP})"))
flow('退回（拒收）派貨', (a, f"SELECT rpc_reject_transfer(8561,'測試原因',{OP})"), (hq, f"SELECT rpc_unreject_transfer(8561,{OP},'x')"), (a, recv(8561)))
flow('退貨回總倉：散貨、總倉收', (a, f"SELECT rpc_create_store_return(901,'[{{\"sku_id\":913,\"qty\":3}}]','破損',{OP})"), (hq, HQRECV))
flow('退貨回總倉：未取貨的訂單', (a, f"SELECT rpc_create_order_return(8001,'[{{\"sku_id\":911,\"qty\":1}}]','測試原因',{OP})"), (hq, HQRECV))
flow('取貨、取貨後退回', (a, pick(8002)), (a, f"SELECT rpc_create_order_return(8002,'[{{\"sku_id\":911,\"qty\":1}}]','測試原因',{OP},'customer_return',true)"))
flow('取貨、撤銷取貨、再取', (a, pick(8003)), (a, undo(8003)), (a, pick(8003)))
flow('整張轉單、空中轉、對方收貨取貨撤銷', (a, whole(8004, 902, 'true')), (b, recv(tr(dest(8004)))), (b, pick(dest(8004))), (b, undo(dest(8004))), (b, pick(dest(8004))))
flow('整張轉單、經總倉', (a, whole(8005, 902)), (b, f'SELECT rpc_store_confirm_aid_order({dest(8005)},{OP})'), (a, ship(dest(8005))),
     (hq, arrive(leg1(dest(8005)))), (hq, distr(tr(dest(8005)))), (b, recv(tr(dest(8005)))), (b, pick(dest(8005))))
flow('部分轉單、空中轉、對方收貨、退回', (a, partial(8011, 902, 911, 2, 'true')), (b, recv(tr(dest(8011)))), (b, ret(dest(8011))))
flow('部分轉單、對方收貨、取消收貨、再收、轉出店按退回', (a, partial(8012, 902, 911, 2, 'true')), (b, recv(tr(dest(8012)))), (b, unrecv(tr(dest(8012)))), (b, recv(tr(dest(8012)))), (a, ret(dest(8012))))
flow('部分轉單、對方拒收', (a, partial(8013, 902, 911, 2, 'true')), (b, f"SELECT rpc_reject_transfer({tr(dest(8013))},'測試原因',{OP})"))
flow('部分轉單、轉出店出貨前取消', (a, partial(8015, 902, 911, 2)), (a, cancel(dest(8015))))
flow('整張轉單、接收店出貨前取消', (a, whole(8022, 902)), (b, cancel(dest(8022))))
flow('整張轉單、經總倉出貨後轉出店取消', (a, whole(8017, 902)), (b, conf(dest(8017))), (a, ship(dest(8017))), (a, cancel(dest(8017))))
flow('整張轉單、空中轉出貨後接收店取消', (a, whole(8018, 902, 'true')), (b, cancel(dest(8018))))
flow('經總倉、第二段接收店拒收', (a, whole(8019, 902)), (b, conf(dest(8019))), (a, ship(dest(8019))), (hq, arrive(leg1(dest(8019)))), (hq, distr(tr(dest(8019)))),
     (b, f"SELECT rpc_reject_transfer({tr(dest(8019))},'測試原因',{OP})"), (a, recv(LT)))
flow('轉給指定客人', (a, whole(8006, 902, 'false', 8120, 902)), (a, conf(dest(8006))), (a, ship(dest(8006))))
flow('互助：發文、對方認領、扣數量、經總倉出貨、收貨、退回',
     (a, f"SELECT rpc_post_aid_board(901,911,2,now()+interval '7 day','x',{OP},'offer',8026)"),
     (b, partial(8026, 902, 911, 2, board='(SELECT max(id) FROM mutual_aid_board)')), (b, consume('(SELECT max(id) FROM mutual_aid_board)', 2)),
     (b, conf(dest(8026))), (a, ship(dest(8026))), (hq, arrive(leg1(dest(8026)))), (hq, distr(tr(dest(8026)))), (b, recv(tr(dest(8026)))), (b, ret(dest(8026))))
flow('互助：別家認領、空中轉、收貨、取貨', (b, partial(8025, 902, 911, 2, 'true', BOARD(901))), (b, consume(BOARD(901), 2)), (b, recv(tr(dest(8025)))), (b, pick(dest(8025))))
flow('互助：認領乙店的、認領店取消', (a, partial(8115, 901, 911, 1, board=BOARD(902))), (a, consume(BOARD(902), 1)), (a, cancel(dest(8115))))
flow('互助：認領乙店的、釋出店取消', (a, partial(8115, 901, 911, 1, board=BOARD(902))), (a, consume(BOARD(902), 1)), (b, cancel(dest(8115))))
def claim(store, to, q, air): return f"SELECT rpc_claim_manual_spot({BOARD(store, manual=True)},{to},{q},{OP},'測試原因',{air})"
flow('互助：認領手動貼文、空中轉、收貨、退回', (a, claim(902, 901, 2, 'true')), (a, recv(tr(LO))), (a, ret(LO)))
flow('互助：認領手動貼文、釋出店出貨、認領店取消', (a, claim(902, 901, 2, 'false')), (a, conf(LO)), (b, ship(LO)), (a, cancel(LO)))
flow('互助：認領手動貼文、釋出店取消', (b, claim(901, 902, 1, 'false')), (a, cancel(LO)))
flow('互助：回應求助、提供貨、扣數量、出貨、收貨', (a, partial(8027, 902, 911, 3, board=BOARD(902, 'request'))), (a, consume(BOARD(902, 'request'), 3)), (b, conf(dest(8027))), (a, ship(dest(8027))),
     (hq, arrive(leg1(dest(8027)))), (hq, distr(tr(dest(8027)))), (b, recv(tr(dest(8027)))))
flow('互助：回應求助後取消、數量加回', (b, f"SELECT rpc_post_aid_board(902,911,3,now()+interval '7 day','x',{OP},'request',NULL)"), (a, partial(8028, 902, 911, 3, board='(SELECT max(id) FROM mutual_aid_board)')),
     (a, consume('(SELECT max(id) FROM mutual_aid_board)', 3)), (a, cancel(dest(8028))))
flow('互助：手動發文、修改、關閉', (a, f"SELECT rpc_post_manual_spot(901,912,'標題',5,now()+interval '7 day',100,p_operator=>{OP})"),
     (a, f"SELECT rpc_update_aid_board_listing((SELECT max(id) FROM mutual_aid_board),{OP},p_spot_price=>90,p_qty_available=>4)"), (a, f"SELECT rpc_close_aid_board((SELECT max(id) FROM mutual_aid_board),'cancelled',{OP})"))
flow('新增訂單、加單、改量價備註折扣、贈品、刪品項', (a, f"SELECT rpc_create_customer_orders_capped(900,901,'[{{\"member_id\":8040,\"pickup_store_id\":901,\"nickname\":\"x\",\"items\":[{{\"campaign_item_id\":914,\"qty\":2}},{{\"campaign_item_id\":915,\"qty\":1}}]}}]')"),
     (a, f"SELECT rpc_update_order_item_qty(order_id,id,3,{OP},'測試原因') FROM customer_order_items WHERE sku_id=914 AND order_id={LO}"),
     (a, f"SELECT rpc_update_order_notes({LO},'備註',{OP},'測試原因')"),
     (a, f"SELECT rpc_mark_order_item_gift(8039,80393,true,{OP},'測試原因')"),
     (a, f"SELECT rpc_delete_order_item(order_id,id,{OP},'測試原因') FROM customer_order_items WHERE sku_id=915 AND order_id={LO}"))
def cap(m, s, ci, q, nick='代客'): return f"SELECT rpc_create_customer_orders_capped(900,{s},'[{{\"member_id\":{m},\"pickup_store_id\":{s},\"nickname\":\"{nick}\",\"items\":[{{\"campaign_item_id\":{ci},\"qty\":{q}}}]}}]')"
flow('代客下單：新單、加品項、加數量、對方改量、取消', (a, cap(8120, 902, 914, 2)), (a, cap(8120, 902, 915, 1)), (a, cap(8120, 902, 914, 3)),
     (b, f"SELECT rpc_update_order_item_qty(order_id,id,1,{OP},'測試原因') FROM customer_order_items WHERE sku_id=914 AND order_id={LO}"), (b, cancel(LO)))
flow('代客加單：已取貨完成的單重開、對方再取貨', (a, cap(8114, 902, 912, 1)), (a, cap(8114, 902, 915, 1)), (b, f'SELECT rpc_undo_pickup(8114,{OP},\'測試原因\')'))
flow('代客下單：整批多位、自己店與別家店混在一起', (a, f"SELECT rpc_create_customer_orders_capped(900,901,'[{{\"member_id\":8040,\"pickup_store_id\":901,\"nickname\":\"x\",\"items\":[{{\"campaign_item_id\":914,\"qty\":2}}]}},{{\"member_id\":8120,\"pickup_store_id\":902,\"nickname\":\"y\",\"items\":[{{\"campaign_item_id\":914,\"qty\":1}},{{\"campaign_item_id\":915,\"qty\":1}}]}},{{\"member_id\":8205,\"pickup_store_id\":903,\"nickname\":\"z\",\"items\":[{{\"campaign_item_id\":914,\"qty\":1}}]}}]')"))
flow('代客下單：補同商品規格進總倉團再下單', (a, "SELECT rpc_upsert_campaign_item(NULL,900,910,100,NULL,0,NULL)"),
     (a, "SELECT rpc_create_customer_orders_capped(900,902,jsonb_build_array(jsonb_build_object('member_id',8120,'pickup_store_id',902,'nickname','x','items',jsonb_build_array(jsonb_build_object('campaign_item_id',(SELECT max(id) FROM campaign_items),'qty',2)))))"),
     (a, "SELECT rpc_create_customer_orders_capped(900,902,jsonb_build_array(jsonb_build_object('member_id',8116,'pickup_store_id',902,'nickname','x','items',jsonb_build_array(jsonb_build_object('campaign_item_id',(SELECT max(id) FROM campaign_items),'qty',2)))))"))
NOTE = lambda c: f"SELECT rpc_line_note_apply_comment({c},true)"
flow('代客下單：LINE 留言加單，新單、加品項、加到已完成單、自己店客人', (a, NOTE(9601)), (a, NOTE(9602)), (a, NOTE(9603)), (a, NOTE(9604)), (a, cap(8120, 902, 915, 1)))
flow('取消訂單、復原、確認', (a, cancel(8016)), (a, f"SELECT rpc_restore_cancelled_order(8016,{OP},'測試原因')"))
flow('減抵、撤銷取貨、取消訂單', (a, f"SELECT rpc_create_inventory_deduction(901,900,911,'{{\"80291\":2}}'::jsonb,'測試',{OP})"), (a, undo(8029)), (a, cancel(8029)))
flow('轉出店退回對方已開減抵的單、減抵自動釋放', (a, ret(dest(8033))))
flow('抵減單', (a, f"SELECT rpc_create_offset_order(900,901,'[{{\"campaign_item_id\":914,\"qty\":-1}}]','測試',{OP})"))
flow('內部叫貨、現貨直售', (a, f"SELECT rpc_create_store_internal_order(900,901,'[{{\"campaign_item_id\":914,\"qty\":5}}]',{OP},'x')"),
     (a, f"SELECT rpc_create_offset_sale(900,901,901,8039,'x','[{{\"campaign_item_id\":914,\"qty\":1,\"unit_price\":100}}]','測試',{OP})"))
flow('店內配貨、收回、直配、現場銷售', (a, f"SELECT rpc_assign_stock_to_order_item(80351,2,{OP},'x',true)"), (a, f"SELECT rpc_unassign_stock_from_order_item(80351,1,{OP},'x')"),
     (a, f"SELECT rpc_unallocate_order_item(80352,{OP},'x')"), (a, f"SELECT rpc_create_spot_sale(901,916,1,100,8037,{OP},NULL,'x',true)"),
     (a, f"SELECT rpc_create_walkin_sale(901,'[{{\"sku_id\":916,\"qty\":1,\"unit_price\":100,\"add_stock_qty\":1}}]',{OP})"))
flow('新增庫存、反向、盤點', (a, f"SELECT rpc_add_stock_by_product(901,916,5,'測試原因',{OP})"), (a, f"SELECT rpc_reverse_stock_adjust((SELECT max(id) FROM stock_movements),{OP},'測試原因')"),
     (a, f"SELECT rpc_create_stocktake(901,'partial',ARRAY[916]::bigint[],'x',{OP})"),
     (a, f"SELECT rpc_save_stocktake_counts((SELECT max(id) FROM stocktakes),(SELECT jsonb_agg(jsonb_build_object('item_id',id,'counted_qty',97)) FROM stocktake_items WHERE stocktake_id=(SELECT max(id) FROM stocktakes)),{OP})"),
     (a, f"SELECT rpc_submit_stocktake((SELECT max(id) FROM stocktakes),{OP})"), (a, f"SELECT rpc_apply_stocktake((SELECT max(id) FROM stocktakes),{OP})"))
SC = "(SELECT id FROM group_buy_campaigns WHERE name LIKE '自開%')"
def screate(name): return f"SELECT rpc_store_create_campaign(901,'{name}','[{{\"sku_id\":916,\"unit_price\":100}}]'::jsonb,now()+interval '3 day',NULL,NULL,NULL,'regular',NULL,'open')"
def sorder(m, s): return f"SELECT rpc_create_customer_orders_capped({SC},{s},jsonb_build_array(jsonb_build_object('member_id',{m},'pickup_store_id',{s},'nickname','x','items',jsonb_build_array(jsonb_build_object('campaign_item_id',(SELECT id FROM campaign_items WHERE campaign_id={SC}),'qty',2)))))"
flow('自開團：開團、自己店與別家店客人下單、結單、收貨', (a, screate('自開一')), (a, sorder(8037, 901)), (hq, sorder(8119, 902)), (a, f'SELECT rpc_close_campaign({SC},{OP})'),
     (a, f"SELECT rpc_receive_store_campaign({SC},'[{{\"sku_id\":916,\"qty\":4}}]',{OP},'x')"))
flow('自開團：刪除', (a, screate('自開二')), (a, sorder(8037, 901)), (a, f'SELECT rpc_delete_store_campaign({SC},{OP})'))
flow('叫貨單：開、刪', (a, f"SELECT rpc_create_restock_request(901,'[{{\"sku_id\":916,\"qty\":3}}]','x',NULL)"), (a, 'SELECT rpc_delete_restock_request((SELECT max(id) FROM restock_requests))'))
flow('會員搬店：搬出去、再搬回來', (a, f'SELECT rpc_move_member_to_store(8008,902,{OP},true)'), (b, f'SELECT rpc_move_member_to_store(8008,901,{OP},true)'))
flow('會員搬店：從丙店搬進甲店、貨在店走空中轉', (a, f'SELECT rpc_move_member_to_store(8201,901,{OP},true)'), (a, recv(tr(8201))))
flow('會員合併、還原', (a, f"SELECT rpc_merge_member(8105,8009,{OP},'測試原因')"), (a, f"SELECT rpc_unmerge_member((SELECT max(id) FROM member_merges),{OP},'測試原因')"))
flow('儲值金付單、部分退、沖銷', (a, f'SELECT rpc_wallet_pay_order(8036,100,{OP})'), (a, f"SELECT rpc_wallet_partial_refund(8036,50,'測試原因',{OP})") )
flow('兩家店一個帳號：兩邊都收、互轉、都取貨', (ab, recv(8502)), (ab, unrecv(8502)), (ab, recv(8502)), (ab, whole(8031, 902, 'true')), (ab, recv(tr(dest(8031)))), (ab, pick(dest(8031))), (ab, pick(8111)), (ab, undo(8111)),
     (ab, whole(8112, 901, 'true')), (ab, recv(tr(dest(8112)))), (ab, ret(dest(8112))))
flow('只有乙店的帳號接手', (b, pick(8113)), (b, undo(8113)), (b, recv(8512, 9)))
