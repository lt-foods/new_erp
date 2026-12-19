-- 記事本漏單提醒：唯讀檢查（只有 SELECT，不寫入任何東西）
-- 每一段可以單獨執行。

-- 1. 設定與收件人（LINE userId 只顯示前後幾碼）
SELECT t.id AS 設定, s.name AS 門市, t.enabled AS 開啟, t.daily_times AS 每日時段, t.admin_base_url AS 後台網址,
       (SELECT count(*) FROM public.line_note_communities lc
         WHERE lc.tenant_id = t.tenant_id AND lc.store_id = t.store_id) AS 綁這家店的社群數,
       (SELECT string_agg(left(r.line_user_id, 5) || '…' || right(r.line_user_id, 4)
                          || CASE WHEN r.active THEN '' ELSE '(停用)' END
                          || ' ' || to_char(r.bound_at AT TIME ZONE 'Asia/Taipei', 'MM/DD HH24:MI'), '、')
          FROM public.line_todo_notify_recipients r WHERE r.setting_id = t.id) AS 收件人,
       (SELECT count(*) FROM public.line_todo_notify_bind_codes b
         WHERE b.setting_id = t.id AND b.used_at IS NULL AND b.expires_at > now()) AS 可用代碼數
  FROM public.line_todo_notify_settings t
  JOIN public.stores s ON s.id = t.store_id;

-- 2. 排程在不在、最近有沒有跑
SELECT jobname, schedule, active FROM cron.job WHERE jobname = 'line-todo-notify-tick';
SELECT start_time AT TIME ZONE 'Asia/Taipei' AS 台北時間, status, left(return_message, 200) AS 訊息
  FROM cron.job_run_details
 WHERE jobid = (SELECT jobid FROM cron.job WHERE jobname = 'line-todo-notify-tick')
 ORDER BY start_time DESC LIMIT 10;

-- 3. 最近評估過的時段（沒有留言的時段也會出現）
SELECT setting_id AS 設定, slot_key AS 時段, kind AS 類型, campaign_id AS 團id,
       created_at AT TIME ZONE 'Asia/Taipei' AS 評估時間
  FROM public.line_todo_notify_slots ORDER BY created_at DESC LIMIT 30;

-- 4. 最近的發送結果（失敗原因在最後一欄）
SELECT d.id, b.setting_id AS 設定, b.created_at AT TIME ZONE 'Asia/Taipei' AS 排入時間,
       (SELECT count(*) FROM public.line_todo_notify_items i WHERE i.batch_id = b.id) AS 列幾則,
       d.status AS 狀態, d.attempts AS 次數,
       d.sent_at AT TIME ZONE 'Asia/Taipei' AS 送出時間, d.last_error AS 錯誤
  FROM public.line_todo_notify_deliveries d
  JOIN public.line_todo_notify_batches b ON b.id = d.batch_id
 ORDER BY d.id DESC LIMIT 30;

-- 5. 現在如果發，會列哪些（每團幾則；A＝機器人沒加成單、B＝可能是要下單）
SELECT t.id AS 設定, g.campaign_no AS 團號, g.name AS 團名,
       COALESCE(g.customer_end_at, g.end_at) AT TIME ZONE 'Asia/Taipei' AS 收單時間,
       count(*) FILTER (WHERE c.kind = 'A') AS A類, count(*) FILTER (WHERE c.kind = 'B') AS B類
  FROM public.line_todo_notify_settings t
  CROSS JOIN LATERAL public._line_todo_notify_candidates(t.id, now()) c
  JOIN public.group_buy_campaigns g ON g.id = c.campaign_id
 GROUP BY t.id, g.campaign_no, g.name, COALESCE(g.customer_end_at, g.end_at)
 ORDER BY 收單時間 NULLS LAST;
