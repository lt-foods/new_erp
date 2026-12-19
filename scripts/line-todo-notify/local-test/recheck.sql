-- run.sh 在「有資料後再貼一次 migration」之後跑：資料筆數不變、排程仍只有一筆
DO $$ BEGIN
  ASSERT (SELECT row(s,r,sl,b,i,d)::text FROM public._snapshot) =
         (SELECT row((SELECT count(*) FROM line_todo_notify_settings), (SELECT count(*) FROM line_todo_notify_recipients),
                     (SELECT count(*) FROM line_todo_notify_slots), (SELECT count(*) FROM line_todo_notify_batches),
                     (SELECT count(*) FROM line_todo_notify_items), (SELECT count(*) FROM line_todo_notify_deliveries))::text),
         '重貼後資料變了';
  ASSERT (SELECT count(*) FROM cron.job WHERE jobname = 'line-todo-notify-tick') = 1, '重貼後排程不只一筆';
END $$;
\echo '== 重貼通過'
