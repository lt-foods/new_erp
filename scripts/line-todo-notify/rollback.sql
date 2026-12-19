-- 記事本漏單提醒：整個拿掉（還原 20261219000100）
-- ⚠ 會刪掉：設定、收件人綁定、綁定代碼、已通知紀錄（七張 line_todo_notify_* 表）。
-- 停用設定（enabled=FALSE）後，已排隊還沒送的也不會再送（下一次領取時作廢）。
--   不動任何留言、訂單、社群設定（新表只是單向指向留言，刪表不影響舊資料）。
-- 只想暫停、不刪資料：改跑下面這句就好
--   UPDATE public.line_todo_notify_settings SET enabled = FALSE;
-- 雲端函式 line-todo-notify 另外從 Supabase 後台刪除（或留著也無害：沒有排程叫它、webhook 只會回 200）。

SELECT cron.unschedule('line-todo-notify-tick')
 WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'line-todo-notify-tick');

DROP FUNCTION IF EXISTS public._line_todo_notify_tick(TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public._line_todo_notify_tick();
DROP FUNCTION IF EXISTS public._line_todo_notify_cancel_dead(TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.line_todo_notify_bind(TEXT, TEXT);
DROP FUNCTION IF EXISTS public.line_todo_notify_new_bind_code(BIGINT, INTERVAL);
DROP FUNCTION IF EXISTS public.line_todo_notify_mark(BIGINT, BOOLEAN, TEXT, BOOLEAN, BIGINT[]);
DROP FUNCTION IF EXISTS public.line_todo_notify_mark(BIGINT, BOOLEAN, TEXT, BOOLEAN);
DROP FUNCTION IF EXISTS public.line_todo_notify_claim(TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public.line_todo_notify_prepare(TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public._line_todo_notify_was_notified(BIGINT, BIGINT);
DROP FUNCTION IF EXISTS public._line_todo_notify_candidates(BIGINT, TIMESTAMPTZ);
DROP FUNCTION IF EXISTS public._line_todo_notify_looks_like_order(TEXT);

DROP TABLE IF EXISTS public.line_todo_notify_deliveries;
DROP TABLE IF EXISTS public.line_todo_notify_items;
DROP TABLE IF EXISTS public.line_todo_notify_batches;
DROP TABLE IF EXISTS public.line_todo_notify_slots;
DROP TABLE IF EXISTS public.line_todo_notify_bind_codes;
DROP TABLE IF EXISTS public.line_todo_notify_recipients;
DROP TABLE IF EXISTS public.line_todo_notify_settings;
