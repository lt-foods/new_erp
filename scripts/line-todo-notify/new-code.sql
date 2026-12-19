-- 記事本漏單提醒：再產一組綁定代碼（代碼弄丟、過期、或要換收件人時用）
-- ⚠ 一家店同時只有一位收件人：新的人用代碼綁定成功後，舊的人立刻停用，舊的人還沒送出的提醒也一併作廢。
-- 把 <門市名稱> 換成店名後執行；結果只顯示這一次。
-- 會寫入：line_todo_notify_bind_codes 一列。舊的沒用過的代碼不會失效（7 天後自然過期）。
SELECT public.line_todo_notify_new_bind_code(t.id) AS 綁定代碼_只顯示這一次
  FROM public.line_todo_notify_settings t
  JOIN public.stores s ON s.id = t.store_id AND s.tenant_id = t.tenant_id
 WHERE s.name = '<門市名稱>';

-- 想讓所有還沒用的舊代碼立刻作廢，改跑這句（只刪沒用過的代碼）：
-- DELETE FROM public.line_todo_notify_bind_codes WHERE used_at IS NULL;
