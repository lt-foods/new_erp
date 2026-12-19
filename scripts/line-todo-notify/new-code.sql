-- 記事本漏單提醒：再產一組綁定代碼（代碼弄丟、過期、或要換收件人時用）
-- ⚠ 一家店同時只有一位收件人：新的人用代碼綁定成功後，舊的人立刻停用，舊的人還沒送出的提醒也一併作廢。
--
-- 換收件人時照這個順序做（避免舊的人在換人那幾秒還收到一則）：
--   1. 先停用：UPDATE public.line_todo_notify_settings SET enabled = FALSE
--              WHERE store_id = (SELECT id FROM public.stores WHERE name = '<門市名稱>');
--      停用後不再排新的提醒；排隊中還沒送的，下一次排程（5 分鐘內）就作廢。
--   2. 等 10 分鐘以上。停用那一刻如果剛好有一則已經在送，它可能還是會送到舊的人
--      （送出只要幾秒）；等過 10 分鐘，就不會再有任何東西送給舊的人。
--   3. 還在停用中，就跑下面這句產新代碼，請新的人打給通知帳號，收到「綁定完成」。
--      停用不影響綁定；綁定成功時舊的人自動停用。
--   4. 最後再啟用：UPDATE public.line_todo_notify_settings SET enabled = TRUE
--              WHERE store_id = (SELECT id FROM public.stores WHERE name = '<門市名稱>');
--   ⚠ 不要先啟用再產代碼：啟用到新的人綁好之間，排出來的提醒還是給舊的人。
--   換人期間（停用中）的新留言不會遺失，啟用後下一個時段會列給新的人。
-- 把 <門市名稱> 換成店名後執行；結果只顯示這一次。
-- 會寫入：line_todo_notify_bind_codes 一列。舊的沒用過的代碼不會失效（7 天後自然過期）。
SELECT public.line_todo_notify_new_bind_code(t.id) AS 綁定代碼_只顯示這一次
  FROM public.line_todo_notify_settings t
  JOIN public.stores s ON s.id = t.store_id AND s.tenant_id = t.tenant_id
 WHERE s.name = '<門市名稱>';

-- 想讓所有還沒用的舊代碼立刻作廢，改跑這句（只刪沒用過的代碼）：
-- DELETE FROM public.line_todo_notify_bind_codes WHERE used_at IS NULL;
