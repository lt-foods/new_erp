-- 本機臨時庫實跑：20261219000100_line_todo_notify.sql
-- 由 run.sh 呼叫（psql -v ON_ERROR_STOP=1）；任何一個 ASSERT 失敗就整支停下。
-- 全部假資料：門市甲／門市乙、客人甲乙丙…，不含任何真實資料。
\set QUIET on
SET client_min_messages = warning;

-- 台北時間字串 → timestamptz
CREATE FUNCTION pg_temp.tpe(t TEXT) RETURNS TIMESTAMPTZ LANGUAGE sql AS $$ SELECT t::timestamp AT TIME ZONE 'Asia/Taipei' $$;
-- 某批次列了哪些留言（用 line_comment_id 標籤，排序後串起來）
CREATE FUNCTION pg_temp.batch_items(p_batch BIGINT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT string_agg(c.line_comment_id || '/' || i.slot_kind || '/' || i.kind, ',' ORDER BY c.line_comment_id, i.slot_kind)
    FROM line_todo_notify_items i JOIN line_note_comments c ON c.id = i.comment_id WHERE i.batch_id = p_batch $$;
CREATE FUNCTION pg_temp.last_batch() RETURNS BIGINT LANGUAGE sql AS $$ SELECT max(id) FROM line_todo_notify_batches $$;
-- _line_todo_notify_tick 帶測試時間（正式排程不帶參數＝NOW()）
CREATE FUNCTION pg_temp.tick(t TEXT) RETURNS VOID LANGUAGE sql AS $$ SELECT public._line_todo_notify_tick(pg_temp.tpe(t)) $$;
CREATE FUNCTION pg_temp.item_id(p_batch BIGINT, p TEXT) RETURNS BIGINT LANGUAGE sql AS $$
  SELECT i.id FROM line_todo_notify_items i JOIN line_note_comments c ON c.id = i.comment_id
   WHERE i.batch_id = p_batch AND c.line_comment_id = p $$;
CREATE FUNCTION pg_temp.cid(p TEXT) RETURNS BIGINT LANGUAGE sql AS $$ SELECT id FROM line_note_comments WHERE line_comment_id = p $$;

\echo '== 0. 「可能是要下單」判斷'
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('我要那個雞腿兩包', TRUE), ('幫我留2', TRUE), ('兩份', TRUE), ('我要訂一盒', TRUE),
    ('好吃嗎', FALSE), ('請問什麼時候到貨', FALSE), ('謝謝', FALSE), ('不要了', FALSE),
    ('雞腿兩包，不要辣', TRUE), ('我要2包 不用袋子', TRUE), ('幫我留兩份，不需要收據', TRUE),
    ('取消', FALSE), ('我不要了', FALSE), ('不要了，謝謝', FALSE), ('不要辣', FALSE), ('不用了！', FALSE),
    ('', FALSE)) v(t, want)
  LOOP
    ASSERT public._line_todo_notify_looks_like_order(r.t) = r.want, format('判斷錯：%s 應為 %s', r.t, r.want);
  END LOOP;
  ASSERT public._line_todo_notify_looks_like_order(NULL) = FALSE, 'NULL 應為 FALSE';
END $$;

\echo '== 1. 假資料'
INSERT INTO stores (id, tenant_id, code, name) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 'S1', '門市甲'),
  (2, '00000000-0000-0000-0000-000000000001', 'S2', '門市乙');
INSERT INTO members (id, tenant_id, member_no, name, home_store_id) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 'M000001', '客人甲', 1),
  (2, '00000000-0000-0000-0000-000000000001', 'M000002', '客人乙', 1),
  (3, '00000000-0000-0000-0000-000000000001', 'M000003', '客人丙123456', 1);
INSERT INTO group_buy_campaigns (id, tenant_id, campaign_no, name, status, end_at, customer_end_at) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 'G1', '測試團一（今晚收）', 'open',   pg_temp.tpe('2026-12-19 22:00'), pg_temp.tpe('2026-12-19 20:00')),
  (2, '00000000-0000-0000-0000-000000000001', 'G2', '測試團二（早上收）', 'open',   pg_temp.tpe('2026-12-19 12:00'), pg_temp.tpe('2026-12-19 10:00')),
  (3, '00000000-0000-0000-0000-000000000001', 'G3', '測試團三（已收單）', 'closed', pg_temp.tpe('2026-12-19 12:00'), NULL),
  (4, '00000000-0000-0000-0000-000000000001', 'G4', '測試團四（明天收）', 'open',   pg_temp.tpe('2026-12-20 20:00'), NULL),
  (5, '00000000-0000-0000-0000-000000000002', 'G5', '別租戶的團',         'open',   pg_temp.tpe('2026-12-19 20:00'), NULL);
INSERT INTO line_note_communities (id, tenant_id, home_id, home_name, store_id) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 'h1', '甲店社群', 1),
  (2, '00000000-0000-0000-0000-000000000001', 'h2', '乙店社群', 2),
  (3, '00000000-0000-0000-0000-000000000001', 'h3', '沒綁店社群', NULL),
  (4, '00000000-0000-0000-0000-000000000002', 'h4', '別租戶社群', 1);
INSERT INTO line_note_posts (id, tenant_id, community_id, campaign_id) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 1, 1),
  (2, '00000000-0000-0000-0000-000000000001', 1, 2),
  (3, '00000000-0000-0000-0000-000000000001', 1, 3),
  (4, '00000000-0000-0000-0000-000000000001', 2, 1),
  (5, '00000000-0000-0000-0000-000000000001', 3, 1),
  (6, '00000000-0000-0000-0000-000000000001', 1, 4),
  (7, '00000000-0000-0000-0000-000000000002', 4, 5);

-- 留言：line_comment_id 當標籤；created_at / commented_at 都設在 07:00（08:00 時已超過 30 分）
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, member_id, member_no_hint,
                                resolution_note, is_closing_notice, commented_at, created_at)
SELECT '00000000-0000-0000-0000-000000000001', v.post, v.k, v.who, v.txt, v.st, v.mid, v.hint, v.note, v.closing,
       pg_temp.tpe(v.at), pg_temp.tpe(v.at)
  FROM (VALUES
    (1, 'k01', '客人甲', '看不懂的留言',       'unmatched', NULL::BIGINT, NULL, NULL, NULL::BOOLEAN, '2026-12-19 07:00'),
    (1, 'k02', '客人乙', 'XYZ 兩包',           'error',     NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k03', '客人丁', 'A+1',                'pending',   NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k04', '客人戊', 'B+1',                'pending',   NULL, NULL, NULL, NULL, '2026-12-19 07:50'),
    (1, 'k05', '客人己', 'ABC+1',              'no_order',  NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k06', '客人庚', '我要那個雞腿兩包',   'no_order',  NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k07', '客人辛', '好吃嗎',             'no_order',  NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k08', '客人壬', 'A+5',                'ordered',   NULL, NULL, '限量已滿，只加部分：A 2/5', NULL, '2026-12-19 07:00'),
    (1, 'k09', '小幫手', '結單囉',             'unmatched', NULL, NULL, NULL, TRUE, '2026-12-19 07:00'),
    (1, 'k10', '客人甲', '甲已被人工加單',     'unmatched', 1,    NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k11', '客人乙', '乙早就有單又追加',   'unmatched', 2,    NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k12', '客人癸', '已解決',             'resolved',  NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k13', '客人子', '幫我留2',            'no_order',  NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (1, 'k15', '客人丙', '123456 C+1',         'unmatched', NULL, '123456', NULL, NULL, '2026-12-19 07:00'),
    (2, 'k20', '客人丑', '早上團 A+1',         'unmatched', NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (3, 'k30', '客人寅', '已收單的團',         'unmatched', NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (4, 'k40', '客人卯', '別店社群',           'unmatched', NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (5, 'k50', '客人辰', '沒綁店社群',         'unmatched', NULL, NULL, NULL, NULL, '2026-12-19 07:00'),
    (6, 'k60', '客人巳', '兩份',               'no_order',  NULL, NULL, NULL, NULL, '2026-12-19 07:00')
  ) v(post, k, who, txt, st, mid, hint, note, closing, at);
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
VALUES ('00000000-0000-0000-0000-000000000002', 7, 'k70', '客人午', '別租戶', 'unmatched', pg_temp.tpe('2026-12-19 07:00'), pg_temp.tpe('2026-12-19 07:00'));

-- 已加過單：客人甲（k10）在團一有留言後建的品項 → 排除
-- 客人乙（k11）的單是留言前建的 → 不排除
-- 客人丙（k15，沒 member_id，靠 _line_note_find_member 用 6 碼找到）留言後有品項 → 排除
INSERT INTO customer_orders (id, tenant_id, order_no, campaign_id, member_id, status) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 'O1', 1, 1, 'pending'),
  (2, '00000000-0000-0000-0000-000000000001', 'O2', 1, 2, 'pending'),
  (3, '00000000-0000-0000-0000-000000000001', 'O3', 1, 3, 'pending');
INSERT INTO customer_order_items (order_id, status, created_at) VALUES
  (1, 'pending', pg_temp.tpe('2026-12-19 07:30')),
  (2, 'pending', pg_temp.tpe('2026-12-19 06:00')),
  (3, 'pending', pg_temp.tpe('2026-12-19 07:30'));

-- 設定：甲店（要發）、乙店（沒人綁）
INSERT INTO line_todo_notify_settings (id, tenant_id, store_id) VALUES
  (1, '00000000-0000-0000-0000-000000000001', 1),
  (2, '00000000-0000-0000-0000-000000000001', 2);

\echo '== 2. 沒綁定 → 完全不評估、不發'
DO $$ BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 08:00')) = 0, '沒綁定不該有批次';
  ASSERT (SELECT count(*) FROM line_todo_notify_slots) = 0, '沒綁定不該記時段';
  ASSERT (SELECT count(*) FROM line_todo_notify_batches) = 0, '沒綁定不該有批次';
END $$;
DELETE FROM net.calls;
DO $$ BEGIN PERFORM pg_temp.tick('2026-12-19 08:00'); END $$;
DO $$ BEGIN ASSERT (SELECT count(*) FROM net.calls) = 0, '沒東西要送不該叫雲端函式'; END $$;

\echo '== 3. 綁定代碼'
DO $$
DECLARE
  v_code TEXT; v_code2 TEXT;
  u1 CONSTANT TEXT := 'U' || repeat('a1', 16);
  u2 CONSTANT TEXT := 'U' || repeat('b2', 16);
BEGIN
  v_code := public.line_todo_notify_new_bind_code(1);
  ASSERT v_code ~ '^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$', '代碼格式不對：' || v_code;
  ASSERT NOT EXISTS (SELECT 1 FROM line_todo_notify_bind_codes WHERE code_hash = convert_to(replace(v_code, '-', ''), 'UTF8')),
         '表裡不該有明碼';
  ASSERT EXISTS (SELECT 1 FROM line_todo_notify_bind_codes WHERE code_hash = sha256(convert_to(replace(v_code, '-', ''), 'UTF8'))),
         '應存雜湊';
  ASSERT public.line_todo_notify_bind(u1, 'ZZZZ-ZZZZ-ZZZZ') = FALSE, '錯代碼不該綁得到';
  ASSERT public.line_todo_notify_bind('not-a-line-id', v_code) = FALSE, '怪 userId 不該綁得到';
  ASSERT public.line_todo_notify_bind(u1, '我要兩包') = FALSE, '一般文字不該綁得到';
  ASSERT (SELECT count(*) FROM line_todo_notify_recipients) = 0, '失敗不該留紀錄';
  -- 小寫、不加連字號也認
  ASSERT public.line_todo_notify_bind(u1, lower(replace(v_code, '-', ''))) = TRUE, '對的代碼要綁得到';
  ASSERT public.line_todo_notify_bind(u2, v_code) = FALSE, '代碼用過要作廢';
  ASSERT (SELECT count(*) FROM line_todo_notify_recipients WHERE setting_id = 1 AND active) = 1, '應有 1 位收件人';
  -- 過期的代碼
  v_code2 := public.line_todo_notify_new_bind_code(1, INTERVAL '1 second');
  UPDATE line_todo_notify_bind_codes SET expires_at = NOW() - INTERVAL '1 minute' WHERE used_at IS NULL;
  ASSERT public.line_todo_notify_bind(u2, v_code2) = FALSE, '過期代碼不該綁得到';
  ASSERT (SELECT count(*) FROM line_todo_notify_recipients) = 1, '仍只有 1 位收件人';
  -- 代碼夠亂：連產 200 組不重複
  ASSERT (SELECT count(DISTINCT public.line_todo_notify_new_bind_code(1)) FROM generate_series(1, 200)) = 200, '代碼重複';
  -- 產新代碼時，舊的沒用掉的代碼立刻作廢（舊收件人不能拿舊代碼綁回來）
  v_code  := public.line_todo_notify_new_bind_code(1);
  v_code2 := public.line_todo_notify_new_bind_code(1);
  ASSERT (SELECT count(*) FROM line_todo_notify_bind_codes
           WHERE setting_id = 1 AND used_at IS NULL AND expires_at > NOW()) = 1, '同時只能有 1 組有效代碼';
  ASSERT public.line_todo_notify_bind(u1, v_code) = FALSE, '被新代碼取代的舊代碼不該綁得到';
  ASSERT (SELECT line_user_id FROM line_todo_notify_recipients WHERE setting_id = 1 AND active) = u1, '綁失敗不該動到收件人';
  ASSERT public.line_todo_notify_bind(u2, v_code2) = TRUE, '最新那組要綁得到';
  ASSERT public.line_todo_notify_bind(u1, v_code) = FALSE, '舊代碼事後也不能把舊的人綁回來';
  ASSERT (SELECT line_user_id FROM line_todo_notify_recipients WHERE setting_id = 1 AND active) = u2, '收件人應是新的人';
  -- 換回原收件人，後面的段落照舊
  ASSERT public.line_todo_notify_bind(u1, public.line_todo_notify_new_bind_code(1)) = TRUE, '換回要綁得到';
  DELETE FROM line_todo_notify_bind_codes WHERE used_at IS NULL;
END $$;

\echo '== 4. 08:00：收單前 2 小時（團二 10:00 收）＋早上 8 點'
DO $$
DECLARE v_b BIGINT;
BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 08:00')) = 1, '08:00 應有 1 批';
  v_b := pg_temp.last_batch();
  ASSERT pg_temp.batch_items(v_b) =
    'k01/daily/A,k02/daily/A,k03/daily/A,k05/daily/A,k06/daily/B,k11/daily/A,k13/daily/B,k20/pre2h/A,k60/daily/B',
    '08:00 內容不對：' || COALESCE(pg_temp.batch_items(v_b), '(空)');
  ASSERT (SELECT count(*) FROM line_todo_notify_deliveries WHERE batch_id = v_b AND status = 'pending') = 1, '應有 1 筆待送';
  ASSERT (SELECT count(*) FROM line_todo_notify_slots WHERE setting_id = 1) = 2, '應記 2 個時段';
  ASSERT (SELECT count(*) FROM line_todo_notify_slots WHERE setting_id = 2) = 0, '乙店沒人綁不該評估';
  -- 同一時段再跑、5 分鐘後再跑：不重發
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 08:00')) = 0, '同時段不可重發';
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 08:05')) = 0, '08:05 不可重發';
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 08:55')) = 0, '08:55 不可重發';
END $$;

\echo '== 5. 排程叫函式：vault 沒設 → 不叫；設了 → 叫 line-todo-notify、帶密鑰'
DELETE FROM net.calls;
DO $$ BEGIN PERFORM pg_temp.tick('2026-12-19 08:00'); END $$;
DO $$ BEGIN ASSERT (SELECT count(*) FROM net.calls) = 0, 'vault 沒設不該叫'; END $$;
INSERT INTO vault.decrypted_secrets VALUES
  ('line_note_worker_url', 'https://example-ref.functions.supabase.co/line-note-worker'),
  ('line_note_cron_secret', 'local-test-secret');
DO $$ BEGIN PERFORM pg_temp.tick('2026-12-19 08:00'); END $$;
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM net.calls) = 1, '有待送應叫 1 次';
  ASSERT (SELECT url FROM net.calls) = 'https://example-ref.functions.supabase.co/line-todo-notify', '網址不對';
  ASSERT (SELECT headers ->> 'x-line-note-secret' FROM net.calls) = 'local-test-secret', '密鑰沒帶';
  ASSERT (SELECT body ->> 'action' FROM net.calls) = 'tick', 'body 不對';
END $$;

\echo '== 6. 領取（claim）→ 送成功（mark）'
DO $$
DECLARE r RECORD; n INT := 0;
BEGIN
  FOR r IN SELECT * FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 08:00')) LOOP
    n := n + 1;
    ASSERT jsonb_array_length(r.items) = 9, '應列 9 則';
    ASSERT r.line_user_id = 'U' || repeat('a1', 16), '收件人不對';
    ASSERT r.admin_base_url = 'https://lt-foods.github.io/new_erp', '後台網址預設不對';
    ASSERT (r.items -> 0 ->> 'campaign_id')::BIGINT = 2, '收單早的團要排前面';
    ASSERT r.items -> 0 ? 'commenter_name' AND r.items -> 0 ? 'text' AND r.items -> 0 ? 'close_at', '欄位不齊';
    ASSERT NOT (r.items::text LIKE '%member%'), '不該帶會員資料';
    PERFORM public.line_todo_notify_mark(r.delivery_id, TRUE);
  END LOOP;
  ASSERT n = 1, '應領到 1 筆';
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 08:01'))) = 0, '送完不可再領';
  ASSERT (SELECT status FROM line_todo_notify_deliveries ORDER BY id DESC LIMIT 1) = 'sent', '應為 sent';
END $$;
DELETE FROM net.calls;
DO $$ BEGIN PERFORM pg_temp.tick('2026-12-19 08:01'); END $$;
DO $$ BEGIN ASSERT (SELECT count(*) FROM net.calls) = 0, '都送完了不該叫'; END $$;

\echo '== 7. 08:30 新留言：不是時段，不發'
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
VALUES ('00000000-0000-0000-0000-000000000001', 1, 'k16', '客人未', '08:30 新留言', 'unmatched', pg_temp.tpe('2026-12-19 08:30'), pg_temp.tpe('2026-12-19 08:30')),
       ('00000000-0000-0000-0000-000000000001', 2, 'k21', '客人申', '09:00 早上團新留言', 'unmatched', pg_temp.tpe('2026-12-19 09:00'), pg_temp.tpe('2026-12-19 09:00'));
DO $$ BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 08:30')) = 0, '08:30 不是時段';
END $$;

\echo '== 8. 09:30：團二客人收單前 30 分鐘，只發沒通知過的（k21）；失敗重試 3 次後放棄'
DO $$
DECLARE r RECORD; v_key UUID; v_id BIGINT;
BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 09:30')) = 1, '09:30 應有 1 批';
  ASSERT pg_temp.batch_items(pg_temp.last_batch()) = 'k21/pre30m/A', '09:30 內容不對：' || COALESCE(pg_temp.batch_items(pg_temp.last_batch()), '(空)');
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 09:35')) = 0, '09:35 不可重發';

  SELECT * INTO r FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 09:30'));
  v_key := r.retry_key; v_id := r.delivery_id;
  ASSERT (r.items -> 0 ->> 'customer_close_passed')::BOOLEAN = FALSE, '09:30 客人還沒收單';
  PERFORM public.line_todo_notify_mark(v_id, FALSE, 'LINE 500: boom', FALSE);
  ASSERT (SELECT status FROM line_todo_notify_deliveries WHERE id = v_id) = 'failed', '第 1 次失敗應為 failed';
  ASSERT (SELECT last_error FROM line_todo_notify_deliveries WHERE id = v_id) = 'LINE 500: boom', '要留錯誤';
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 09:35'))) = 0, '還沒到重試時間不可領';

  SELECT * INTO r FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 09:41'));
  ASSERT r.delivery_id = v_id AND r.retry_key = v_key, '重試要沿用同一把 retry key';
  PERFORM public.line_todo_notify_mark(v_id, FALSE, 'LINE 500: boom', FALSE);
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 09:55'))) = 0, '第 2 次後隔 20 分';
  SELECT * INTO r FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 10:01'));
  ASSERT r.delivery_id = v_id, '第 3 次要領得到';
  -- 客人 10:00 收、店家 12:00 收：10:01 還會發，但標「客人收單已過」
  ASSERT (r.items -> 0 ->> 'customer_close_passed')::BOOLEAN = TRUE, '10:01 要標客人收單已過';
  PERFORM public.line_todo_notify_mark(v_id, FALSE, 'LINE 500: boom', FALSE);
  ASSERT (SELECT status || '/' || attempts FROM line_todo_notify_deliveries WHERE id = v_id) = 'gave_up/3', '3 次後要放棄';
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 11:00'))) = 0, '放棄後不可再打';
  ASSERT NOT public._line_todo_notify_was_notified(1, pg_temp.cid('k21')), '放棄送的不算已通知';
END $$;
DELETE FROM net.calls;
DO $$ BEGIN PERFORM pg_temp.tick('2026-12-19 11:00'); END $$;
DO $$ BEGIN ASSERT (SELECT count(*) FROM net.calls) = 0, '放棄的不該再叫函式'; END $$;

\echo '== 9. 17:00：只發沒通知過的（k16 新的、k04 pending 已超過 30 分）；k21 的團店家 12:00 已收單 → 不列'
DO $$ BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 17:00')) = 1, '17:00 應有 1 批';
  ASSERT pg_temp.batch_items(pg_temp.last_batch()) = 'k04/daily/A,k16/daily/A',
         '17:00 內容不對：' || COALESCE(pg_temp.batch_items(pg_temp.last_batch()), '(空)');
END $$;
-- 卡在 sending（函式中途掛掉）超過 10 分鐘 → 重領、同一把 key；
-- 送成功但只列出 k04（訊息放不下）→ k16 不算已通知
DO $$
DECLARE r RECORD; r2 RECORD; v_b BIGINT := pg_temp.last_batch();
BEGIN
  SELECT * INTO r FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 17:00'));
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 17:05'))) = 0, '送出中 5 分鐘內不可重領';
  SELECT * INTO r2 FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 17:11'));
  ASSERT r2.delivery_id = r.delivery_id AND r2.retry_key = r.retry_key, '卡住的要重領、沿用 key';
  ASSERT (SELECT array_agg((x ->> 'item_id')::BIGINT ORDER BY 1) FROM jsonb_array_elements(r2.items) x)
       = ARRAY[pg_temp.item_id(v_b, 'k04'), pg_temp.item_id(v_b, 'k16')], '明細要帶 item_id';
  PERFORM public.line_todo_notify_mark(r2.delivery_id, TRUE, NULL, FALSE, ARRAY[pg_temp.item_id(v_b, 'k04')]);
  ASSERT public._line_todo_notify_was_notified(1, pg_temp.cid('k04')), '列出的算已通知';
  ASSERT NOT public._line_todo_notify_was_notified(1, pg_temp.cid('k16')), '沒列出的不算已通知';
  ASSERT (SELECT drop_reason FROM line_todo_notify_items WHERE id = pg_temp.item_id(v_b, 'k16')) LIKE '訊息放不下%', '要記原因';
END $$;

\echo '== 10. 18:00：團一收單前 2 小時，還沒解決的全部再列（含通知過的）；已加單的不列；expired 品項不算加過單'
UPDATE line_note_comments SET status = 'ordered' WHERE line_comment_id = 'k01';
-- 客人乙（k11）留言後有一筆 expired 品項 → 不算已加單
INSERT INTO customer_order_items (order_id, status, created_at) VALUES (2, 'expired', pg_temp.tpe('2026-12-19 17:30'));
DO $$ BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 18:00')) = 1, '18:00 應有 1 批';
  ASSERT pg_temp.batch_items(pg_temp.last_batch()) =
    'k02/pre2h/A,k03/pre2h/A,k04/pre2h/A,k05/pre2h/A,k06/pre2h/B,k11/pre2h/A,k13/pre2h/B,k16/pre2h/A',
    '18:00 內容不對：' || COALESCE(pg_temp.batch_items(pg_temp.last_batch()), '(空)');
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 18:30')) = 0, '收單前 2 小時只發一次';
END $$;
-- 排好之後、送出前：k02 被解決、k11 被加了單 → 領取時重查，這兩則不送
UPDATE line_note_comments SET status = 'resolved' WHERE line_comment_id = 'k02';
INSERT INTO customer_order_items (order_id, status, created_at) VALUES (2, 'pending', pg_temp.tpe('2026-12-19 18:01'));
DO $$
DECLARE r RECORD; v_b BIGINT := pg_temp.last_batch(); v_list TEXT;
BEGIN
  SELECT * INTO r FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 18:02'));
  SELECT string_agg(c.line_comment_id, ',' ORDER BY c.line_comment_id) INTO v_list
    FROM jsonb_array_elements(r.items) x
    JOIN line_todo_notify_items i ON i.id = (x ->> 'item_id')::BIGINT
    JOIN line_note_comments c ON c.id = i.comment_id;
  ASSERT v_list = 'k03,k04,k05,k06,k13,k16', '送出前重查後內容不對：' || COALESCE(v_list, '(空)');
  ASSERT (SELECT count(*) FROM line_todo_notify_items WHERE batch_id = v_b AND drop_reason LIKE '送出前重查%') = 2, '要標 2 則不送';
  -- LINE 回 400 → 直接放棄（不重試）
  PERFORM public.line_todo_notify_mark(r.delivery_id, FALSE, 'LINE 400: bad', TRUE);
  ASSERT (SELECT status FROM line_todo_notify_deliveries WHERE id = r.delivery_id) = 'gave_up', '400 要直接放棄';
END $$;

\echo '== 11. 19:30：團一收單前 30 分鐘，只發沒通知過的（k17 新的、k16 上次沒列到）；排太久過期就不送'
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
VALUES ('00000000-0000-0000-0000-000000000001', 1, 'k17', '客人酉', '19:00 新留言', 'error', pg_temp.tpe('2026-12-19 19:00'), pg_temp.tpe('2026-12-19 19:00'));
DO $$
DECLARE v_b BIGINT;
BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-19 19:30')) = 1, '19:30 應有 1 批';
  v_b := pg_temp.last_batch();
  ASSERT pg_temp.batch_items(v_b) = 'k16/pre30m/A,k17/pre30m/A',
         '19:30 內容不對：' || COALESCE(pg_temp.batch_items(v_b), '(空)');
  -- 函式壞掉沒領，到 22:31（排入後超過 3 小時）才領 → 不送
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-19 22:31'))) = 0, '過期不可送';
  ASSERT (SELECT status FROM line_todo_notify_deliveries WHERE batch_id = v_b) = 'gave_up', '過期要放棄';
  ASSERT (SELECT last_error FROM line_todo_notify_deliveries WHERE batch_id = v_b) LIKE '%超過送出期限%', '要記過期';
END $$;

\echo '== 12. 設定停用：已排隊的不送；送出前全部已解決：不送（skipped）'
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
VALUES ('00000000-0000-0000-0000-000000000001', 6, 'k61', '客人戌', '明天團 A+1', 'unmatched', pg_temp.tpe('2026-12-20 07:00'), pg_temp.tpe('2026-12-20 07:00')),
       ('00000000-0000-0000-0000-000000000001', 6, 'k62', '客人亥', '明天團 B+1', 'unmatched', pg_temp.tpe('2026-12-20 07:00'), pg_temp.tpe('2026-12-20 07:00'));
DO $$
DECLARE v_b BIGINT;
BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-20 08:00')) = 1, '12/20 08:00 應有 1 批';
  v_b := pg_temp.last_batch();
  ASSERT pg_temp.batch_items(v_b) = 'k61/daily/A,k62/daily/A', '12/20 08:00 內容不對：' || COALESCE(pg_temp.batch_items(v_b), '(空)');
  UPDATE line_todo_notify_settings SET enabled = FALSE WHERE id = 1;
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-20 08:00'))) = 0, '停用後不可送';
  ASSERT (SELECT status || '/' || last_error FROM line_todo_notify_deliveries WHERE batch_id = v_b) LIKE 'gave_up/%設定已停用%', '停用要作廢';
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-20 18:00')) = 0, '停用時不排';
  UPDATE line_todo_notify_settings SET enabled = TRUE WHERE id = 1;

  -- 團四 12/20 20:00 收：18:01 收單前 2 小時排一批（含之前通知過的 k60），送出前全部解決 → skipped、不送
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-20 18:01')) = 1, '12/20 18:01 應有 1 批';
  v_b := pg_temp.last_batch();
  ASSERT pg_temp.batch_items(v_b) = 'k60/pre2h/B,k61/pre2h/A,k62/pre2h/A', '12/20 18:01 內容不對：' || COALESCE(pg_temp.batch_items(v_b), '(空)');
  UPDATE line_note_comments SET status = 'resolved' WHERE line_comment_id IN ('k60','k61','k62');
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-20 18:02'))) = 0, '都解決了不可送';
  ASSERT (SELECT status FROM line_todo_notify_deliveries WHERE batch_id = v_b) = 'skipped', '應為 skipped';
END $$;

\echo '== 12b. 錯過補跑空間 → 不發；沒有留言的時段 → 不發'
DO $$ BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-21 09:05')) = 0, '超過一小時算錯過';
  ASSERT NOT EXISTS (SELECT 1 FROM line_todo_notify_slots WHERE slot_key = 'daily:2026-12-21 08:00'), '錯過的時段不該記';
  UPDATE line_note_comments SET status = 'resolved';
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-21 17:00')) = 0, '沒有留言不發';
  ASSERT EXISTS (SELECT 1 FROM line_todo_notify_slots WHERE slot_key = 'daily:2026-12-21 17:00'), '空時段也要記';
END $$;

\echo '== 12c. 換收件人：新的人綁定 → 舊的人停用、舊的人還沒送的作廢、只剩一位有效'
INSERT INTO group_buy_campaigns (id, tenant_id, campaign_no, name, status, end_at) VALUES
  (6, '00000000-0000-0000-0000-000000000001', 'G6', '測試團六', 'open', pg_temp.tpe('2026-12-25 20:00'));
INSERT INTO line_note_posts (id, tenant_id, community_id, campaign_id) VALUES (8, '00000000-0000-0000-0000-000000000001', 1, 6);
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
VALUES ('00000000-0000-0000-0000-000000000001', 8, 'k80', '客人甲', '團六 A+1', 'unmatched', pg_temp.tpe('2026-12-22 07:00'), pg_temp.tpe('2026-12-22 07:00'));
DO $$
DECLARE
  u1 CONSTANT TEXT := 'U' || repeat('a1', 16);
  u2 CONSTANT TEXT := 'U' || repeat('b2', 16);
  v_old BIGINT; v_new BIGINT; v_ok BOOLEAN := FALSE;
BEGIN
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-22 08:00')) = 1, '12/22 08:00 應有 1 批';
  v_old := pg_temp.last_batch();
  ASSERT (SELECT r.line_user_id FROM line_todo_notify_deliveries d JOIN line_todo_notify_recipients r ON r.id = d.recipient_id
           WHERE d.batch_id = v_old) = u1, '原本給舊的人';
  ASSERT public.line_todo_notify_bind(u2, public.line_todo_notify_new_bind_code(1)) = TRUE, '新的人要綁得到';
  ASSERT (SELECT active FROM line_todo_notify_recipients WHERE line_user_id = u1) = FALSE, '舊的人要停用';
  ASSERT (SELECT active FROM line_todo_notify_recipients WHERE line_user_id = u2) = TRUE, '新的人要有效';
  ASSERT (SELECT count(*) FROM line_todo_notify_recipients WHERE setting_id = 1 AND active) = 1, '只准一位有效';
  ASSERT (SELECT status || '/' || last_error FROM line_todo_notify_deliveries WHERE batch_id = v_old) LIKE 'gave_up/%換人%', '舊的人未送的要作廢';
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-22 08:01'))) = 0, '作廢的不可送';
  -- 作廢的不算已通知 → 下一個時段給新的人
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-22 17:00')) = 1, '12/22 17:00 應有 1 批';
  v_new := pg_temp.last_batch();
  ASSERT pg_temp.batch_items(v_new) = 'k80/daily/A', '12/22 17:00 內容不對';
  ASSERT (SELECT r.line_user_id FROM line_todo_notify_deliveries d JOIN line_todo_notify_recipients r ON r.id = d.recipient_id
           WHERE d.batch_id = v_new) = u2, '要給新的人';
  ASSERT (SELECT count(*) FROM line_todo_notify_deliveries WHERE batch_id = v_new) = 1, '只給一個人';
  -- 舊的人拿新代碼綁回來 → 換回舊的人，新的人停用
  ASSERT public.line_todo_notify_bind(u1, public.line_todo_notify_new_bind_code(1)) = TRUE, '換回也要綁得到';
  ASSERT (SELECT string_agg(line_user_id, ',') FROM line_todo_notify_recipients WHERE setting_id = 1 AND active) = u1, '只剩舊的人';
  -- 直接塞第二位有效收件人會被唯一索引擋
  BEGIN
    INSERT INTO line_todo_notify_recipients (setting_id, line_user_id) VALUES (1, 'U' || repeat('d4', 16));
  EXCEPTION WHEN unique_violation THEN v_ok := TRUE;
  END;
  ASSERT v_ok, '同一設定不可有兩位有效收件人';
  UPDATE line_note_comments SET status = 'resolved';
END $$;

\echo '== 12d. 雲端函式停擺跨過多個時段（08:00 排了沒送、11:00 過期），17:05 恢復 → 留言仍會送出'
INSERT INTO group_buy_campaigns (id, tenant_id, campaign_no, name, status, end_at, customer_end_at) VALUES
  (7, '00000000-0000-0000-0000-000000000001', 'G7', '測試團七', 'open', pg_temp.tpe('2026-12-24 22:00'), pg_temp.tpe('2026-12-23 10:00'));
INSERT INTO line_note_posts (id, tenant_id, community_id, campaign_id) VALUES (9, '00000000-0000-0000-0000-000000000001', 1, 7);
INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
VALUES ('00000000-0000-0000-0000-000000000001', 9, 'k90', '客人乙', '團七 A+1', 'unmatched', pg_temp.tpe('2026-12-23 07:00'), pg_temp.tpe('2026-12-23 07:00'));
DO $$
DECLARE v_b0 BIGINT; v_b1 BIGINT; r RECORD; n INT := 0;
BEGIN
  -- 08:00 同時是每日時段與收單前 2 小時（客人 10:00 收）→ 排 1 批，之後函式整天沒跑
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-23 08:00')) = 1, '12/23 08:00 應有 1 批';
  v_b0 := pg_temp.last_batch();
  -- 09:30 收單前 30 分鐘：舊批次還在期限內、仍算通知中 → 不重排（照舊）
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-23 09:30')) = 0, '09:30 舊批次未過期，不重排';
  -- 17:05 恢復：prepare 先把 08:00 那批（11:00 已過期）作廢，17:00 時段照樣列出 k90
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-23 17:05')) = 1, '17:05 應補排 1 批';
  v_b1 := pg_temp.last_batch();
  ASSERT v_b1 <> v_b0, '要是新的一批';
  ASSERT pg_temp.batch_items(v_b1) = 'k90/daily/A', '17:05 內容不對：' || COALESCE(pg_temp.batch_items(v_b1), '(空)');
  ASSERT (SELECT status || '/' || last_error FROM line_todo_notify_deliveries WHERE batch_id = v_b0) LIKE 'gave_up/%超過送出期限%',
         '舊批次要標過期';
  FOR r IN SELECT * FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-23 17:05')) LOOP
    n := n + 1;
    ASSERT jsonb_array_length(r.items) = 1 AND (r.items -> 0 ->> 'customer_close_passed')::BOOLEAN, '要送 k90、標客人收單已過';
    -- LINE 回 409（之前已收下、不知道當時列了哪些）→ 雲端函式回報空清單
    PERFORM public.line_todo_notify_mark(r.delivery_id, TRUE, NULL, FALSE, ARRAY[]::BIGINT[]);
  END LOOP;
  ASSERT n = 1, '恢復後要送出 1 則';
END $$;

\echo '== 12e. 409 回報空清單 → 算送成功、但不算已通知 → 下個時段重列'
DO $$
DECLARE r RECORD; v_b BIGINT;
BEGIN
  ASSERT (SELECT status FROM line_todo_notify_deliveries ORDER BY id DESC LIMIT 1) = 'sent', '409 算送成功';
  ASSERT NOT public._line_todo_notify_was_notified(1, pg_temp.cid('k90')), '空清單＝不算已通知';
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-24 08:00')) = 1, '12/24 08:00 要重列';
  v_b := pg_temp.last_batch();
  ASSERT pg_temp.batch_items(v_b) = 'k90/daily/A', '要重列 k90：' || COALESCE(pg_temp.batch_items(v_b), '(空)');
  SELECT * INTO r FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-24 08:00'));
  PERFORM public.line_todo_notify_mark(r.delivery_id, TRUE, NULL, FALSE, ARRAY[pg_temp.item_id(v_b, 'k90')]);
  ASSERT public._line_todo_notify_was_notified(1, pg_temp.cid('k90')), '這次列出了就算已通知';
END $$;

\echo '== 12f. 換收件人的建議做法：先停用 → 等 10 分鐘以上 → 停用中產代碼、新的人綁定 → 再啟用'
DO $$
DECLARE
  u1 CONSTANT TEXT := 'U' || repeat('a1', 16);
  u2 CONSTANT TEXT := 'U' || repeat('b2', 16);
  v_b BIGINT; v_inflight RECORD; v_new BIGINT;
BEGIN
    -- 另做一筆「已領取、正在送」的（舊的人）：模擬停用那一刻正好在推送
  UPDATE line_note_comments SET status = 'unmatched' WHERE line_comment_id = 'k80';
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-25 08:00')) = 1, '12/25 08:00 應有 1 批';
  SELECT * INTO v_inflight FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-25 08:00'));
  ASSERT v_inflight.line_user_id = u1, '正在送的是舊的人';
  -- ① 停用（08:01）
  UPDATE line_todo_notify_settings SET enabled = FALSE WHERE id = 1;
  -- 正在送的那一則在幾秒內回報（停用前已領取，這一則仍會到舊的人，是說明裡要講的空檔）
  PERFORM public.line_todo_notify_mark(v_inflight.delivery_id, TRUE);
  -- ② 等 10 分鐘以上：排程照跑（prepare 停用中不排新的；claim 把排隊中的作廢）
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-25 08:12')) = 0, '停用中不排';
  ASSERT (SELECT count(*) FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-25 08:12'))) = 0, '停用中不送';
  ASSERT NOT EXISTS (SELECT 1 FROM line_todo_notify_deliveries WHERE status IN ('pending','sending','failed')), '不可有排隊中的';
  -- ③ 停用中產新代碼、新的人綁定（停用不影響綁定）
  ASSERT public.line_todo_notify_bind(u2, public.line_todo_notify_new_bind_code(1)) = TRUE, '停用中也要綁得上';
  ASSERT (SELECT string_agg(line_user_id, ',') FROM line_todo_notify_recipients WHERE setting_id = 1 AND active) = u2, '只剩新的人';
  -- ④ 再啟用：之後只給新的人；舊的人一筆都不會再送（k81 是換人期間的新留言）
  INSERT INTO line_note_comments (tenant_id, post_id, line_comment_id, commenter_name, text, status, commented_at, created_at)
  VALUES ('00000000-0000-0000-0000-000000000001', 8, 'k81', '客人丙', '團六 B+1', 'unmatched', pg_temp.tpe('2026-12-25 09:00'), pg_temp.tpe('2026-12-25 09:00'));
  UPDATE line_todo_notify_settings SET enabled = TRUE WHERE id = 1;
  ASSERT public.line_todo_notify_prepare(pg_temp.tpe('2026-12-25 17:00')) = 1, '啟用後 17:00 照排';
  v_new := pg_temp.last_batch();
  ASSERT (SELECT string_agg(r.line_user_id, ',') FROM line_todo_notify_deliveries d
            JOIN line_todo_notify_recipients r ON r.id = d.recipient_id WHERE d.batch_id = v_new) = u2, '只給新的人';
  ASSERT NOT EXISTS (SELECT 1 FROM public.line_todo_notify_claim(pg_temp.tpe('2026-12-25 17:00')) c WHERE c.line_user_id = u1), '舊的人領不到';
  ASSERT NOT EXISTS (SELECT 1 FROM line_todo_notify_deliveries d JOIN line_todo_notify_recipients r ON r.id = d.recipient_id
                      WHERE r.line_user_id = u1 AND d.status IN ('pending','sending','failed')), '舊的人沒有任何排隊中';
  UPDATE line_todo_notify_deliveries SET status = 'sent' WHERE status = 'sending';
  UPDATE line_note_comments SET status = 'resolved';
END $$;

\echo '== 13. 外流檢查：別店、沒綁店、別租戶、已收單、結單宣告、已加單、限量部分、已解決，從來沒被列過'
DO $$ BEGIN
  ASSERT NOT EXISTS (
    SELECT 1 FROM line_todo_notify_items i JOIN line_note_comments c ON c.id = i.comment_id
     WHERE c.line_comment_id IN ('k07','k08','k09','k10','k12','k15','k30','k40','k50','k70')),
    '有不該列的留言被列進去';
  ASSERT (SELECT count(*) FROM line_todo_notify_slots WHERE setting_id = 2) = 0, '乙店不該有任何時段';
END $$;

\echo '== 14. 權限：authenticated / anon 讀不到表、叫不動函式；service_role 只叫得動 claim / mark / bind'
SET request.jwt.claims = '{"tenant_id":"00000000-0000-0000-0000-000000000001","app_metadata":{"role":"owner"}}';
DO $$
DECLARE r RECORD; t TEXT; ok BOOLEAN;
BEGIN
  FOR r IN SELECT rl FROM unnest(ARRAY['authenticated','anon']) rl LOOP
    EXECUTE format('SET LOCAL ROLE %I', r.rl);
    FOREACH t IN ARRAY ARRAY['line_todo_notify_settings','line_todo_notify_recipients','line_todo_notify_bind_codes',
                             'line_todo_notify_slots','line_todo_notify_batches','line_todo_notify_items',
                             'line_todo_notify_deliveries'] LOOP
      ok := FALSE;
      BEGIN EXECUTE format('SELECT count(*) FROM public.%I', t);
      EXCEPTION WHEN insufficient_privilege THEN ok := TRUE; END;
      ASSERT ok, format('%s 讀得到 %s', r.rl, t);
      ok := FALSE;
      BEGIN EXECUTE format('DELETE FROM public.%I', t);
      EXCEPTION WHEN insufficient_privilege THEN ok := TRUE; END;
      ASSERT ok, format('%s 刪得到 %s', r.rl, t);
    END LOOP;
    FOREACH t IN ARRAY ARRAY[
      'SELECT public.line_todo_notify_prepare(now())',
      'SELECT * FROM public.line_todo_notify_claim(now())',
      'SELECT public.line_todo_notify_mark(1, true)',
      'SELECT public.line_todo_notify_bind(''U' || repeat('c3', 16) || ''', ''AAAA-AAAA-AAAA'')',
      'SELECT public.line_todo_notify_new_bind_code(1)',
      'SELECT * FROM public._line_todo_notify_candidates(1, now())',
      'SELECT public._line_todo_notify_was_notified(1, 1)',
      'SELECT public._line_todo_notify_looks_like_order(''x'')',
      'SELECT public._line_todo_notify_tick(now())', 'SELECT public._line_todo_notify_cancel_dead(now())'] LOOP
      ok := FALSE;
      BEGIN EXECUTE t;
      EXCEPTION WHEN insufficient_privilege THEN ok := TRUE; END;
      ASSERT ok, format('%s 叫得動：%s', r.rl, t);
    END LOOP;
    RESET ROLE;
  END LOOP;

  SET LOCAL ROLE service_role;
  PERFORM * FROM public.line_todo_notify_claim(now());
  PERFORM public.line_todo_notify_mark(-1, TRUE);
  PERFORM public.line_todo_notify_bind('U' || repeat('c3', 16), 'AAAA-AAAA-AAAA');
  FOREACH t IN ARRAY ARRAY['SELECT public.line_todo_notify_prepare(now())', 'SELECT public.line_todo_notify_new_bind_code(1)'] LOOP
    ok := FALSE;
    BEGIN EXECUTE t; EXCEPTION WHEN insufficient_privilege THEN ok := TRUE; END;
    ASSERT ok, 'service_role 不該叫得動：' || t;
  END LOOP;
  RESET ROLE;
END $$;
RESET request.jwt.claims;

\echo '== 15. 排程只有一筆、每 5 分鐘'
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM cron.job WHERE jobname = 'line-todo-notify-tick') = 1, '排程應只有一筆';
  ASSERT (SELECT schedule FROM cron.job WHERE jobname = 'line-todo-notify-tick') = '*/5 * * * *', '排程頻率不對';
END $$;

-- 給 run.sh 重貼後比對用
CREATE TABLE public._snapshot AS
SELECT (SELECT count(*) FROM line_todo_notify_settings) AS s, (SELECT count(*) FROM line_todo_notify_recipients) AS r,
       (SELECT count(*) FROM line_todo_notify_slots) AS sl, (SELECT count(*) FROM line_todo_notify_batches) AS b,
       (SELECT count(*) FROM line_todo_notify_items) AS i, (SELECT count(*) FROM line_todo_notify_deliveries) AS d;
\echo '== 全部通過'
