-- 記事本漏單提醒：再產一組綁定代碼（代碼弄丟、過期、或要換收件人時用）
-- ⚠ 一家店同時只有一位收件人：新的人用代碼綁定成功後，舊的人立刻停用，舊的人還沒送出的提醒也一併作廢。
-- ⚠ 一家店同時只有一組有效代碼：產新代碼時，之前還沒用掉的代碼立刻作廢。
--
-- 換收件人時照這個順序做（避免舊的人在換人那幾秒還收到一則）。每一步的 <門市名稱> 都換成店名：
--   1. 先停用（跑下面「步驟 1」那句）。結果要剛好 1 列、enabled 是 false；0 列＝店名打錯，什麼都沒改。
--      停用後不再排新的提醒；排隊中還沒送的，下一次排程（5 分鐘內）就作廢。
--   2. 等 10 分鐘以上。停用那一刻如果剛好有一則已經在送，它可能還是會送到舊的人
--      （送出只要幾秒）；等過 10 分鐘，就不會再有任何東西送給舊的人。
--   3. 還在停用中，跑「步驟 3」產新代碼，請新的人打給通知帳號，收到「綁定完成」。
--      停用不影響綁定；綁定成功時舊的人自動停用。
--   4. 最後跑「步驟 4」再啟用。結果要剛好 1 列、enabled 是 true。
--   5. 跑「步驟 5」確認：開啟＝true、有效收件人只有 1 位、綁定時間是剛剛。
--   ⚠ 不要先啟用再產代碼：啟用到新的人綁好之間，排出來的提醒還是給舊的人。
--   換人期間（停用中）的新留言不會遺失，啟用後下一個時段會列給新的人。
-- 只是代碼弄丟或過期（不換人）：直接跑「步驟 3」就好。
-- 會寫入：步驟 1、4 改 line_todo_notify_settings 一列；步驟 3 新增 line_todo_notify_bind_codes 一列並作廢舊代碼。

-- 步驟 1：停用
-- UPDATE public.line_todo_notify_settings t SET enabled = FALSE
--   FROM public.stores s
--  WHERE s.id = t.store_id AND s.tenant_id = t.tenant_id AND s.name = '<門市名稱>'
-- RETURNING t.id AS 設定, s.name AS 門市, t.enabled AS 開啟;

-- 步驟 3：產新代碼（結果只顯示這一次）
SELECT public.line_todo_notify_new_bind_code(t.id) AS 綁定代碼_只顯示這一次
  FROM public.line_todo_notify_settings t
  JOIN public.stores s ON s.id = t.store_id AND s.tenant_id = t.tenant_id
 WHERE s.name = '<門市名稱>';

-- 步驟 4：再啟用
-- UPDATE public.line_todo_notify_settings t SET enabled = TRUE
--   FROM public.stores s
--  WHERE s.id = t.store_id AND s.tenant_id = t.tenant_id AND s.name = '<門市名稱>'
-- RETURNING t.id AS 設定, s.name AS 門市, t.enabled AS 開啟;

-- 步驟 5：確認（只讀）。LINE userId 只顯示前後幾碼
-- SELECT t.id AS 設定, s.name AS 門市, t.enabled AS 開啟,
--        count(r.id) FILTER (WHERE r.active) AS 有效收件人數,
--        string_agg(left(r.line_user_id, 5) || '…' || right(r.line_user_id, 4)
--                   || ' ' || to_char(r.bound_at AT TIME ZONE 'Asia/Taipei', 'MM/DD HH24:MI'), '、')
--          FILTER (WHERE r.active) AS 有效收件人
--   FROM public.line_todo_notify_settings t
--   JOIN public.stores s ON s.id = t.store_id AND s.tenant_id = t.tenant_id
--   LEFT JOIN public.line_todo_notify_recipients r ON r.setting_id = t.id
--  WHERE s.name = '<門市名稱>'
--  GROUP BY t.id, s.name, t.enabled;
