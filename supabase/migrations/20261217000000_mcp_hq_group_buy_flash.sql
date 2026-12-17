-- =====================================================================
-- 團購速報（NEW-ERP 總倉出貨給分店）· Muse 只讀連接器 · ① 安裝檔（第 3 版）
--   檔名：1_v3_安裝_團購速報Muse只讀連接器_小瀾貼_2026-12-17.sql（⚠️ 第 3 版；不要貼「舊版_v1_勿貼」「舊版_v2_勿貼」資料夾裡的）
--   ⚠️ 只貼 v3；資料夾「舊版_v1_勿貼」「舊版_v2_勿貼」裡的是舊版，不要貼。
--   v2 改了什麼：金額改用跟速報頁一樣的「雙精度浮點」與同樣的加總順序、四捨五入規則（0.5 邊界不會差 1 元）；
--     分店價版本先把時間截到毫秒再比（同毫秒取編號大的，跟速報頁一樣）；同名序列／索引也納入前置檢查；
--     權限重設只碰本連接器自己的 3 張表與它們的序列（用精確編號，不再依名稱前綴掃）。
--   貼哪個庫：NEW-ERP Supabase「anfyoeviuhmzzrhilwtm」（⛔ 不是進銷存的 jufttkkyzhgwmmpsemre）
--     ⚠️ 這支認不出 Supabase 專案代號；它只會檢查「這個庫有 NEW-ERP 特有的表結構」。貼之前請自己看左上角專案名稱。
--   怎麼貼：整支單獨貼一次、按一次 Run。可以重貼（表用 IF NOT EXISTS、函式用 CREATE OR REPLACE；權限每次都完整重設）。
--     跳出「Potential issue detected」時：這支沒有開放任何表給前端，三張新表都開了 RLS，先給 CEO 看過再按 Run。
-- ---------------------------------------------------------------------
-- 【上線閘門】（詳見施工回報「上線閘門」）
--   ⛔ 貼本檔之前，下面 4 關全部要過，少一關都不准貼：
--   閘門1 ⓪ 所有檢查都要通過，不能只看金標準三列：12/16 數字＝速報頁（35,793／256,861／221,068／559 筆…）、
--         表欄位、擁有者／FORCE RLS、能切 anon、其他租戶 0、查詢秒數，任何一列 ❌ 都停。
--   閘門2 本輪 P0／P1 清零並完成複審（阿審 Codex；沒額度照規定改 Fable）。
--   閘門3 Q4（有沒有別的 PR 動同批東西）與來源新鮮度（正式程式在 12/16 之後有沒有改這些表）完成前，不准貼①。
--         之後只要有任何新的 PR、表結構或 RLS 變動，就重跑 ⓪、重新送審。
--   閘門4 自己的 PR 已先建立且內容就是待貼版本，才准貼①（PR 先於執行）。
--   貼完之後：
--   閘門5 ② 驗證 全 ✅、2b 成功路徑煙霧驗證顯示「全部通過」。
--   ⛔ 下面 3 件沒過，不准部署正式用途、不准產④正式金鑰與正式啟用（不擋貼①）。
--     閘門 7、8 要用金鑰測：閘門 6 先過 → 貼 ④ 產一把用途「部署測試」的金鑰 → 只拿來 curl 測 401／秒數／404、測 Muse 連線
--     → 貼 ⑤ 撤掉 → 再貼 ④ 產正式金鑰（用途「Muse」）。部署測試金鑰跟正式金鑰的差別：測完立刻撤銷、不准拿來正式使用。
--   閘門6 Muse／Meta 資料留存與訓練設定未確認 → 小瀾確認過（成本、毛利是敏感商業資料）。
--   閘門7 雲端函式 mcp-hq 在真的 Supabase（Deno）上測過：沒金鑰回 401；兩支工具秒數（anon 預設 3 秒逾時）都在 2 秒內；錯路徑 404。
--   閘門8 Muse 的 Bearer 金鑰測試通過（用部署測試金鑰測）；名稱取「團購速報」。
--   最後：用 Muse 問「團購速報 12/16」逐項對速報頁；再抽 2～3 天；問「今日毛利如何」不會把兩邊加起來。
-- ---------------------------------------------------------------------
-- 【做什麼】讓 Muse 問「團購今天毛利」時，用一把只讀金鑰查到跟小瀾每天看的「當日毛利速報」頁同一份數字。新增：
--   ‧ 3 張新表：mcp_hq_grants（金鑰清單：綁定租戶、最後使用時間、次數、每分鐘／每天上限、撤銷）、
--              mcp_hq_tokens（金鑰只存 SHA-256 雜湊）、mcp_hq_audit_log（每次呼叫一列稽核）
--   ‧ 2 支查詢（雲端函式 mcp-hq 用 anon key 呼叫；第一行驗金鑰，驗不過什麼資料都不回）：
--       mcp_hq_flash(金鑰, 日期)                          → 當日總覽
--       mcp_hq_flash_items(金鑰, 日期, 前幾名, 只看賠錢, 從第幾筆, 排序) → 商品明細（每次最多 50 筆，可翻頁）
--     ＋ mcp_hq_check_token（雲端函式開場確認金鑰；不回資料，計次數、留稽核）
--     ＋ mcp_hq_report_failure（雲端函式查詢逾時時補一筆稽核；只收固定格式代碼、同一請求編號只記一次）
--   ‧ 管理函式（只有 SQL 視窗的資料庫擁有者叫得動）：產生金鑰、撤銷、改上限、看狀態、看稽核。
-- 【口徑】逐行照 D:/LT-ERP 專案/新進銷存系統/報表/當日毛利速報.html 的 computeDay（第 511-707 行）翻成 SQL：
--   總倉→分店（hq_to_store）、狀態 shipped/received/closed、shipped_at 落在台北那一天、qty_shipped>0；
--   成本＝出庫那筆 stock_movements.unit_cost；分店價＝出貨當下有效的 prices（scope=branch、scope_id 空、price>0，
--   時間先截到毫秒（頁面 Date.parse 只到毫秒）再比，同毫秒取 id 大的；查不到就取現行價）；成本>0 且分店價>0 才列入毛利，逐筆算再加總。
--   金額跟頁面一樣用雙精度浮點（float8），照頁面撈資料的順序累加（出貨單每 180 張一批、批內依明細 id），
--   四捨五入用頁面 R()／toFixed() 的規則（看浮點數的精確值，0.5 往絕對值大的那邊進）。
--   ⛔ 沒有呼叫 _branch_price_at／_store_inbound_lines 等既有函式（寫等價 inline）。
-- 【危險：做了會怎樣】
--   ‧ 只新增上面這些東西；⛔ 不改任何現有表、view、函式，不加 trigger。現有資料一筆都不動。
--   ‧ 唯一會寫入的是這 3 張新表（稽核、最後使用時間、呼叫次數）。
--   ‧ 金鑰外流＝別人可以查團購每天的毛利與商品明細（不能改任何資料）→ 貼 ⑤ 一鍵撤銷，立刻失效。
-- 【危險：不做會怎樣】Muse 查不到團購速報（只查得到進銷存開單毛利，兩個不一樣）。
-- 【怎麼撤除】貼 3_撤除（稽核紀錄會一起刪掉，撤除前可先用 ⑥ 匯出）。
-- 【裝完】接著貼 ② 驗證（只查）、2b 成功路徑煙霧驗證（自動回滾），全部通過才產生金鑰。
-- =====================================================================
BEGIN;
SET LOCAL statement_timeout = '60s';
SET LOCAL search_path = public, pg_temp;

-- ---------------------------------------------------------------------
-- (a) 前置檢查：用 NEW-ERP 特有的表結構確認「這是 NEW-ERP 庫」，且沒有別人的 mcp_hq 同名物件（不過就整支停下、什麼都不建）
-- ---------------------------------------------------------------------
DO $pre$
DECLARE
  v_need text[][] := ARRAY[
    ['tenants','id'],
    ['transfers','id'],['transfers','tenant_id'],['transfers','transfer_no'],['transfers','transfer_type'],['transfers','status'],
    ['transfers','shipped_at'],['transfers','received_at'],['transfers','next_transfer_id'],['transfers','customer_order_id'],
    ['transfer_items','id'],['transfer_items','transfer_id'],['transfer_items','sku_id'],['transfer_items','qty_shipped'],
    ['transfer_items','qty_received'],['transfer_items','out_movement_id'],
    ['stock_movements','id'],['stock_movements','tenant_id'],['stock_movements','unit_cost'],
    ['prices','id'],['prices','tenant_id'],['prices','sku_id'],['prices','scope'],['prices','scope_id'],['prices','price'],
    ['prices','effective_from'],['prices','effective_to'],
    ['skus','id'],['skus','sku_code'],['skus','variant_name'],['skus','product_name'],['skus','product_id'],
    ['products','id'],['products','name']];
  i int;
  v_missing text := '';
  v_bad text;
BEGIN
  FOR i IN 1 .. array_length(v_need, 1) LOOP
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'public' AND table_name = v_need[i][1] AND column_name = v_need[i][2]) THEN
      v_missing := v_missing || v_need[i][1] || '.' || v_need[i][2] || ' ';
    END IF;
  END LOOP;
  IF v_missing <> '' THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：找不到 %（是不是貼錯庫？這支要貼 NEW-ERP anfyoeviuhmzzrhilwtm）', v_missing;
  END IF;
  -- 進銷存庫有 entities＋shipment_items；NEW-ERP 沒有 → 兩個都在就當成貼錯庫
  IF to_regclass('public.entities') IS NOT NULL AND to_regclass('public.shipment_items') IS NOT NULL THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：這個庫有 entities＋shipment_items，看起來是進銷存庫，不是 NEW-ERP';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.prices'::regclass AND contype = 'c'
                    AND pg_get_constraintdef(oid) LIKE '%''branch''%') THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：prices 的 scope 不認得 branch（不是 NEW-ERP 現行結構）';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.transfers'::regclass AND contype = 'c'
                    AND pg_get_constraintdef(oid) LIKE '%''hq_to_store''%' AND pg_get_constraintdef(oid) LIKE '%''return_to_hq''%') THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：transfers.transfer_type 不認得 hq_to_store／return_to_hq';
  END IF;
  IF current_setting('server_version_num')::int < 130000 THEN
    RAISE EXCEPTION '前置檢查沒過：資料庫版本太舊（需要 PostgreSQL 13 以上）';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    RAISE EXCEPTION '前置檢查沒過：找不到 anon 角色（這不是 Supabase 庫？）';
  END IF;
  -- 同名但不是本連接器的物件（沒有本連接器的註記）→ 不蓋過去
  SELECT string_agg(p.oid::regprocedure::text, '、') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%')
     AND COALESCE(obj_description(p.oid, 'pg_proc'), '') NOT LIKE 'mcp-hq:%';
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：庫裡已經有別人做的同名函式 %（不是本連接器建的，不能蓋過去；請給 CEO）', v_bad;
  END IF;
  SELECT string_agg(c.relname, '、') INTO v_bad
    FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'mcp\_hq\_%' AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
     AND COALESCE(obj_description(c.oid, 'pg_class'), '') NOT LIKE 'mcp-hq:%';
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：庫裡已經有別人做的同名表／view %（不是本連接器建的；請給 CEO）', v_bad;
  END IF;
  -- 同名序列：只認「屬於本連接器那 3 張表（有註記）的自動編號序列」，其他 mcp_hq 開頭的序列一律當成別人的 → 停
  SELECT string_agg(c.relname, '、') INTO v_bad
    FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'mcp\_hq\_%' AND c.relkind = 'S'
     AND NOT EXISTS (SELECT 1 FROM pg_depend d JOIN pg_class t ON t.oid = d.refobjid
                      WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.refclassid = 'pg_class'::regclass
                        AND d.deptype IN ('a', 'i')
                        AND t.relname IN ('mcp_hq_grants', 'mcp_hq_audit_log') AND t.relnamespace = 'public'::regnamespace
                        AND COALESCE(obj_description(t.oid, 'pg_class'), '') LIKE 'mcp-hq:%');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：庫裡已經有別人做的同名序列 %（不是本連接器的表的序列；請給 CEO）', v_bad;
  END IF;
  -- 本連接器要用的兩個索引名稱：已經存在、卻不是掛在本連接器的表上 → 停（否則 IF NOT EXISTS 會默默跳過）
  SELECT string_agg(i.relname, '、') INTO v_bad
    FROM pg_class i JOIN pg_index x ON x.indexrelid = i.oid JOIN pg_class t ON t.oid = x.indrelid
   WHERE i.relnamespace = 'public'::regnamespace
     AND i.relname IN ('idx_mcp_hq_tokens_grant', 'idx_mcp_hq_audit_grant_time', 'uq_mcp_hq_audit_request')
     -- 每個索引名只認它該掛的那張表（tokens 一個、audit_log 兩個）
     AND NOT (t.relname = CASE i.relname WHEN 'idx_mcp_hq_tokens_grant' THEN 'mcp_hq_tokens' ELSE 'mcp_hq_audit_log' END
              AND COALESCE(obj_description(t.oid, 'pg_class'), '') LIKE 'mcp-hq:%');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '前置檢查沒過，什麼都沒建：庫裡已經有別人做的同名索引 %（請給 CEO）', v_bad;
  END IF;
END
$pre$;

-- 第 1 版的兩支逐筆小工具回傳欄位不同（多了排序用的 ord），CREATE OR REPLACE 換不了回傳型別 → 先拿掉再重建。
-- （前置檢查已確認所有 mcp_hq 開頭的函式都是本連接器建的，才會走到這裡）
DROP FUNCTION IF EXISTS public._mcp_hq_ship_lines(uuid, timestamptz, timestamptz);
DROP FUNCTION IF EXISTS public._mcp_hq_return_lines(uuid, timestamptz, timestamptz);

-- ---------------------------------------------------------------------
-- (b) 三張表（只給 SECURITY DEFINER 函式碰；開 RLS 不給 policy；權限在 (g) 統一完整重設）
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.mcp_hq_grants (
  id                    bigserial PRIMARY KEY,
  label                 text        NOT NULL DEFAULT '',          -- 給誰用（例：Muse）
  key_hint              text,                                     -- 金鑰末 4 碼，辨認用
  tenant_id             uuid        NOT NULL,                     -- 這把金鑰只看得到哪一個 NEW-ERP 租戶的速報
  created_at            timestamptz NOT NULL DEFAULT now(),
  created_by            text        NOT NULL DEFAULT current_user,
  expires_at            timestamptz,                              -- 小瀾 12/17 裁示：不設期限 → 一律留空
  revoked_at            timestamptz,
  revoked_reason        text,
  last_used_at          timestamptz,
  call_count            bigint      NOT NULL DEFAULT 0,           -- 累計呼叫次數（含被上限擋下的）
  per_minute_limit      int         NOT NULL DEFAULT 20 CHECK (per_minute_limit BETWEEN 1 AND 600),
  per_day_limit         int         NOT NULL DEFAULT 300 CHECK (per_day_limit BETWEEN 1 AND 100000),
  minute_start          timestamptz,
  minute_count          int         NOT NULL DEFAULT 0,
  day_key               date,                                     -- 台北日期
  day_count             int         NOT NULL DEFAULT 0,
  limited_logged_minute timestamptz                               -- 超過上限時，同一分鐘只記一筆稽核（防灌爆稽核表）
);

CREATE TABLE IF NOT EXISTS public.mcp_hq_tokens (
  token_hash  text PRIMARY KEY,                                   -- SHA-256（hex），原文不存
  grant_id    bigint NOT NULL REFERENCES public.mcp_hq_grants(id) ON DELETE CASCADE,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_mcp_hq_tokens_grant ON public.mcp_hq_tokens (grant_id);

CREATE TABLE IF NOT EXISTS public.mcp_hq_audit_log (
  id          bigserial PRIMARY KEY,
  grant_id    bigint,
  tool        text NOT NULL,
  args        jsonb,
  ok          boolean NOT NULL,
  error       text,
  row_count   int,
  ms          int,
  request_id  text,                                               -- 只有「雲端函式補記失敗」才有；同一個只記一次
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_mcp_hq_audit_grant_time ON public.mcp_hq_audit_log (grant_id, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS uq_mcp_hq_audit_request ON public.mcp_hq_audit_log (request_id) WHERE request_id IS NOT NULL;

ALTER TABLE public.mcp_hq_grants    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcp_hq_tokens    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mcp_hq_audit_log ENABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------
-- (c) 小工具（全部不開給任何前端角色，見 (g)）
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._mcp_hq_hash(p text)
RETURNS text LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, public
AS $$ SELECT encode(sha256(convert_to(p, 'UTF8')), 'hex') $$;

-- hq_key_ ＋ 64 個 16 進位字元（兩個 gen_random_uuid 去掉 -；PostgreSQL 13 起內建）
CREATE OR REPLACE FUNCTION public._mcp_hq_new_key()
RETURNS text LANGUAGE sql VOLATILE
SET search_path = pg_catalog, public
AS $$ SELECT 'hq_key_' || replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '') $$;

CREATE OR REPLACE FUNCTION public._mcp_hq_today()
RETURNS date LANGUAGE sql STABLE
SET search_path = pg_catalog, public
AS $$ SELECT (now() AT TIME ZONE 'Asia/Taipei')::date $$;

-- 日期參數：空＝NULL（用今天）；格式不對 RAISE 22023（各工具接住回 bad_arguments，一行資料都不給）
CREATE OR REPLACE FUNCTION public._mcp_hq_a_date(p text)
RETURNS date LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, public
AS $$
DECLARE v text := btrim(COALESCE(p, ''));
BEGIN
  IF v = '' THEN RETURN NULL; END IF;
  IF v !~ '^\d{4}-\d{2}-\d{2}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'date 要是日期 YYYY-MM-DD（收到：' || left(v, 20) || '）';
  END IF;
  RETURN v::date;
END $$;

-- 固定的來源標籤（每個回傳頂層都有）
CREATE OR REPLACE FUNCTION public._mcp_hq_label()
RETURNS text LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, public
AS $$ SELECT '團購速報｜NEW-ERP（總倉出貨給分店）'::text $$;

-- 口徑說明（每個回傳頂層都有）
CREATE OR REPLACE FUNCTION public._mcp_hq_basis()
RETURNS jsonb LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, public
AS $$
  SELECT jsonb_build_array(
    '這是「團購速報」：NEW-ERP 總倉當天（台北時間，以出貨時間為準）出給所有分店（含各分店與龍潭）的貨，用出貨當下的分店價與進貨成本算毛利；跟小瀾每天看的「當日毛利速報」頁同一個算法。',
    '不是進銷存系統自己開單的毛利（那是「進銷存」連接器），兩邊的數字不可以相加。',
    '速報不是正式帳：同一天過幾天再查，數字可能不同（分店拒收、補成本、改分店價都會讓舊日子的數字變動）；月底月結才是正式帳。',
    '算法：每一筆出貨明細「出貨數量 ×（分店價 − 成本）」算完再加總，不先平均單價；缺成本或缺分店價的明細不列入任何金額，另外列筆數。',
    '分店價取出貨當下有效的那一版；成本取那筆出貨的庫存異動單位成本。',
    '跟月底月結口徑不同的地方：只看出貨數量（不看實收、多收）、沒有排除經總倉轉的互助第二段（可能重複算）、分店價自己查價目表；所以可能跟店家月底帳單對不起來。',
    '金額四捨五入到元：總毛利＝四捨五入後的總銷貨額 − 四捨五入後的總成本；毛利率也用這兩個數算。商品明細各列加起來可能跟合計差幾元，以合計為準。',
    '分店拒收退回（AT-RET- 開頭的單）總倉確實出過這批貨，跟著算進去；「當日退回總倉」只供參考，沒有從毛利扣掉。')
$$;

-- ---------------------------------------------------------------------
-- (c2) 速報的逐筆明細（＝速報頁 computeDay 第 1～4 段；不呼叫任何既有函式）
--      不是 SECURITY DEFINER：只會被下面的 SECURITY DEFINER 函式叫（那時已經是擁有者身分），不開給任何角色。
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._mcp_hq_ship_lines(p_tenant uuid, p_from timestamptz, p_to timestamptz)
RETURNS TABLE (ord bigint, transfer_id bigint, item_id bigint, sku_id bigint, qty numeric, out_movement_id bigint,
               mov_found boolean, cost numeric, price numeric,
               has_cost boolean, has_price boolean, countable boolean, is_reject boolean)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH st AS (                                   -- 1. 當天總倉出給分店的調撥單（台北日界；cancelled／draft／confirmed 不算）
    SELECT t.id, t.transfer_no,
           date_trunc('milliseconds', t.shipped_at) AS at_ms,          -- 頁面 Date.parse 只到毫秒（截掉，不進位）
           (row_number() OVER (ORDER BY t.id) - 1) / 180 AS chunk      -- 頁面 fetchByIds：出貨單依 id 每 180 張一批撈明細
      FROM transfers t
     WHERE t.tenant_id = p_tenant
       AND t.transfer_type = 'hq_to_store'
       AND t.status IN ('shipped', 'received', 'closed')
       AND t.shipped_at >= p_from AND t.shipped_at < p_to),
  li AS (                                        -- 2～3. 明細（qty_shipped>0）＋成本＋出貨當下的分店價
    SELECT st.chunk, st.id AS transfer_id, ti.id AS item_id, ti.sku_id, ti.qty_shipped AS qty, ti.out_movement_id,
           st.transfer_no, (sm.id IS NOT NULL) AS mov_found, sm.unit_cost AS cost,
           COALESCE(
             -- ① 出貨時點有效的版本：時間都截到毫秒再比；effective_from 最新、同毫秒 id 大的（速報頁 branchPriceAt）
             (SELECT pr.price FROM prices pr
               WHERE pr.tenant_id = p_tenant AND pr.sku_id = ti.sku_id
                 AND pr.scope = 'branch' AND pr.scope_id IS NULL AND pr.price > 0
                 AND date_trunc('milliseconds', pr.effective_from) <= st.at_ms
                 AND (pr.effective_to IS NULL OR date_trunc('milliseconds', pr.effective_to) > st.at_ms)
               ORDER BY date_trunc('milliseconds', pr.effective_from) DESC, pr.id DESC LIMIT 1),
             -- ② 查不到 → 現行價（effective_to 空；刻意不看 effective_from 是否早於出貨，照原函式）
             (SELECT pr.price FROM prices pr
               WHERE pr.tenant_id = p_tenant AND pr.sku_id = ti.sku_id
                 AND pr.scope = 'branch' AND pr.scope_id IS NULL AND pr.price > 0
                 AND pr.effective_to IS NULL AND pr.effective_from IS NOT NULL   -- 生效時間空白的版本頁面不採用
               ORDER BY date_trunc('milliseconds', pr.effective_from) DESC, pr.id DESC LIMIT 1)) AS price
      FROM st
      JOIN transfer_items ti ON ti.transfer_id = st.id
      LEFT JOIN stock_movements sm ON sm.id = ti.out_movement_id AND sm.tenant_id = p_tenant
     WHERE ti.qty_shipped > 0)
  SELECT row_number() OVER (ORDER BY li.chunk, li.item_id),           -- 頁面累加的順序：批次、批內明細 id
         li.transfer_id, li.item_id, li.sku_id, li.qty, li.out_movement_id, li.mov_found, li.cost, li.price,
         COALESCE(li.cost > 0, false), COALESCE(li.price > 0, false),
         COALESCE(li.cost > 0 AND li.price > 0, false),         -- 4. 成本>0 且 分店價>0 才算得出毛利
         li.transfer_no LIKE 'AT-RET-%'                          --    AT-RET- 開頭＝分店拒收退回
    FROM li
$$;

-- 當日退回總倉（速報頁第 1b／8 段；僅供參考，不扣）：return_to_hq、received/closed、received_at 當天、qty_received>0
CREATE OR REPLACE FUNCTION public._mcp_hq_return_lines(p_tenant uuid, p_from timestamptz, p_to timestamptz)
RETURNS TABLE (ord bigint, qty numeric, price numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH rt AS (
    SELECT t.id, date_trunc('milliseconds', t.received_at) AS at_ms,
           (row_number() OVER (ORDER BY t.id) - 1) / 180 AS chunk
      FROM transfers t
     WHERE t.tenant_id = p_tenant
       AND t.transfer_type = 'return_to_hq'
       AND t.status IN ('received', 'closed')
       AND t.received_at IS NOT NULL
       AND t.received_at >= p_from AND t.received_at < p_to)
  SELECT row_number() OVER (ORDER BY rt.chunk, ti.id), ti.qty_received,
         COALESCE(
           (SELECT pr.price FROM prices pr
             WHERE pr.tenant_id = p_tenant AND pr.sku_id = ti.sku_id
               AND pr.scope = 'branch' AND pr.scope_id IS NULL AND pr.price > 0
               AND date_trunc('milliseconds', pr.effective_from) <= rt.at_ms
               AND (pr.effective_to IS NULL OR date_trunc('milliseconds', pr.effective_to) > rt.at_ms)
             ORDER BY date_trunc('milliseconds', pr.effective_from) DESC, pr.id DESC LIMIT 1),
           (SELECT pr.price FROM prices pr
             WHERE pr.tenant_id = p_tenant AND pr.sku_id = ti.sku_id
               AND pr.scope = 'branch' AND pr.scope_id IS NULL AND pr.price > 0
               AND pr.effective_to IS NULL AND pr.effective_from IS NOT NULL
             ORDER BY date_trunc('milliseconds', pr.effective_from) DESC, pr.id DESC LIMIT 1))
    FROM rt
    JOIN transfer_items ti ON ti.transfer_id = rt.id
   WHERE ti.qty_received > 0
$$;

-- 數量顯示：最多三位小數、尾數 0 不要（數字型別，JSON 裡是數字）
CREATE OR REPLACE FUNCTION public._mcp_hq_qty(p numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, public
AS $$ SELECT trim_scale(round(COALESCE(p, 0), 3)) $$;

-- 跟速報頁一模一樣的四捨五入：頁面 R(n)（金額到元）＝ Math.round 對絕對值、負數再加負號；fmtPct ＝ Number.toFixed(1)。
-- 兩者都是看「浮點數的精確值」：剛好 .5 往絕對值大的那邊進，否則取最近。
-- 這裡把 float8 拆成「整數 × 2 的次方」的精確值（float8send 取 64 個位元），用整數運算判斷，不受浮點誤差影響。
-- p_f＝小數位數（0＝到元，1＝到一位小數）。NaN／無限大回 NULL。
CREATE OR REPLACE FUNCTION public._mcp_hq_jsfixed(p float8, p_f int)
RETURNS numeric LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, public
AS $$
  SELECT CASE
    WHEN p IN ('NaN'::float8, 'Infinity'::float8, '-Infinity'::float8) THEN NULL
    WHEN p = 0 THEN round(0::numeric, p_f)
    ELSE round(
      (CASE WHEN z.neg THEN -1 ELSE 1 END)
      * (CASE WHEN z.e2 >= 0 THEN z.m * (10::numeric ^ p_f) * (2::numeric ^ z.e2)
              ELSE div(z.m * (10::numeric ^ p_f), 2::numeric ^ (-z.e2))
                   + CASE WHEN 2 * mod(z.m * (10::numeric ^ p_f), 2::numeric ^ (-z.e2)) >= 2::numeric ^ (-z.e2) THEN 1 ELSE 0 END
         END)
      / (10::numeric ^ p_f), p_f)
  END
  FROM (SELECT b.bits < 0 AS neg,
               ((b.bits & 4503599627370495) + CASE WHEN ((b.bits >> 52) & 2047) = 0 THEN 0 ELSE 4503599627370496 END)::numeric AS m,
               CASE WHEN ((b.bits >> 52) & 2047) = 0 THEN -1074 ELSE ((b.bits >> 52) & 2047)::int - 1075 END AS e2
          FROM (SELECT ('x' || encode(float8send(p), 'hex'))::bit(64)::bigint AS bits) b) z
$$;

-- 當日總覽（兩支查詢共用；＝速報頁第 5、6、8 段＋render 的各數字）
CREATE OR REPLACE FUNCTION public._mcp_hq_day_summary(p_tenant uuid, p_day date, p_today date)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_from timestamptz := (p_day::timestamp AT TIME ZONE 'Asia/Taipei');
  v_to   timestamptz := ((p_day + 1)::timestamp AT TIME ZONE 'Asia/Taipei');
  v_docs bigint;
  t record;
  s record;
  r record;
  v_sales_r numeric; v_cost_r numeric; v_profit_r numeric; v_rate numeric;
  v_status text;
  v_w text[] := ARRAY[]::text[];
  v_other bigint;
BEGIN
  -- 別的租戶當天也有總倉出貨：速報頁會把那些明細算進「未列入毛利」，連接器只算本租戶 → 兩邊「未列入」筆數會不同（只數張數，不回任何內容）
  SELECT count(*) INTO v_other
    FROM transfers x
   WHERE x.tenant_id <> p_tenant AND x.transfer_type = 'hq_to_store' AND x.status IN ('shipped', 'received', 'closed')
     AND x.shipped_at >= v_from AND x.shipped_at < v_to;
  SELECT count(*) INTO v_docs
    FROM transfers x
   WHERE x.tenant_id = p_tenant AND x.transfer_type = 'hq_to_store' AND x.status IN ('shipped', 'received', 'closed')
     AND x.shipped_at >= v_from AND x.shipped_at < v_to;

  SELECT count(*)                                                     AS lines,
         count(*) FILTER (WHERE l.countable)                          AS lines_ok,
         COALESCE(sum(l.qty) FILTER (WHERE l.countable), 0)           AS qty_ok,
         -- 金額：跟頁面一樣用雙精度浮點、照頁面的順序（ord）逐筆累加
         COALESCE(sum(l.qty::float8 * l.price::float8 ORDER BY l.ord) FILTER (WHERE l.countable), 0) AS sales,
         COALESCE(sum(l.qty::float8 * l.cost::float8 ORDER BY l.ord) FILTER (WHERE l.countable), 0)  AS cost,
         COALESCE(sum(l.qty::float8 * (l.price::float8 - l.cost::float8) ORDER BY l.ord) FILTER (WHERE l.countable), 0) AS profit,
         count(*) FILTER (WHERE l.countable AND l.cost > l.price)     AS lines_loss,
         count(*) FILTER (WHERE NOT l.countable)                      AS lines_ng,
         COALESCE(sum(l.qty) FILTER (WHERE NOT l.countable), 0)       AS qty_ng,
         count(*) FILTER (WHERE NOT l.has_cost)                       AS no_cost,
         count(*) FILTER (WHERE NOT l.has_price)                      AS no_price,
         count(*) FILTER (WHERE l.out_movement_id IS NOT NULL AND NOT l.mov_found) AS mov_missing,
         count(*) FILTER (WHERE l.is_reject)                          AS rej_lines,
         COALESCE(sum(l.qty) FILTER (WHERE l.is_reject), 0)           AS rej_qty
    INTO t
    FROM _mcp_hq_ship_lines(p_tenant, v_from, v_to) l;

  -- 商品層：賣賠錢的商品（彙總後毛利為負）、同一天多種分店價（進位到元後看得出差別才算）
  -- （賣賠錢合計照頁面：依商品第一次出現的順序累加）
  SELECT count(*) FILTER (WHERE g.lines_ok > 0 AND g.profit < 0)                          AS loss_cnt,
         COALESCE(sum(g.profit ORDER BY g.first_ord) FILTER (WHERE g.lines_ok > 0 AND g.profit < 0), 0) AS loss_profit,
         count(*) FILTER (WHERE g.lines_ok > 0 AND g.kinds > 1 AND round(g.pmin) <> round(g.pmax)) AS multi_price
    INTO s
    FROM (SELECT l.sku_id, min(l.ord) AS first_ord,
                 count(*) FILTER (WHERE l.countable) AS lines_ok,
                 sum(l.qty::float8 * (l.price::float8 - l.cost::float8) ORDER BY l.ord) FILTER (WHERE l.countable) AS profit,
                 count(DISTINCT l.price) FILTER (WHERE l.countable) AS kinds,
                 min(l.price) FILTER (WHERE l.countable) AS pmin,
                 max(l.price) FILTER (WHERE l.countable) AS pmax
            FROM _mcp_hq_ship_lines(p_tenant, v_from, v_to) l
           GROUP BY l.sku_id) g;

  SELECT count(*) AS lines, COALESCE(sum(rl.qty), 0) AS qty,
         COALESCE(sum(rl.qty::float8 * rl.price::float8 ORDER BY rl.ord) FILTER (WHERE rl.price > 0), 0) AS amt
    INTO r
    FROM _mcp_hq_return_lines(p_tenant, v_from, v_to) rl;

  -- 顯示層進位（速報頁 totalsView）：銷貨、成本各自由全精度 R()；毛利＝兩個進位後相減；毛利率用進位後的數（浮點除）再 toFixed(1)
  v_sales_r  := _mcp_hq_jsfixed(t.sales, 0);
  v_cost_r   := _mcp_hq_jsfixed(t.cost, 0);
  v_profit_r := v_sales_r - v_cost_r;
  v_rate     := CASE WHEN v_sales_r > 0 THEN _mcp_hq_jsfixed((v_profit_r::float8 / v_sales_r::float8) * 100, 1) END;

  v_status := CASE WHEN t.lines = 0 AND v_docs = 0 THEN 'no_shipment'
                   WHEN t.lines = 0 THEN 'no_lines'
                   WHEN t.lines_ok = 0 THEN 'not_computable'
                   ELSE 'ok' END;

  IF v_status = 'no_shipment' THEN
    v_w := v_w || (p_day || '（台北時間）查無總倉出貨紀錄，連一張出貨單都沒有。'
                   || CASE WHEN p_day = p_today THEN '今天可能還沒開始出貨。' ELSE '可能當天真的沒有出貨。' END);
  ELSIF v_status = 'no_lines' THEN
    v_w := v_w || ('有 ' || v_docs || ' 張總倉出貨單，但沒有任何出貨數量大於 0 的品項，算不出毛利；這不代表當天沒有出貨，請小瀾到 NEW-ERP 檢查。');
  ELSIF v_status = 'not_computable' THEN
    v_w := v_w || ('⛔ 算不出毛利，沒有任何數字可信：當天 ' || t.lines || ' 筆出貨每一筆都缺成本或缺分店價（缺成本 '
                   || t.no_cost || ' 筆、缺分店價 ' || t.no_price || ' 筆）。請小瀾到 NEW-ERP 檢查這些商品的成本與分店價。');
  END IF;
  IF v_status = 'ok' AND t.lines_ng > 0 THEN
    v_w := v_w || ('有 ' || t.lines_ng || ' 筆出貨算不出毛利（缺成本 ' || t.no_cost || ' 筆、缺分店價 ' || t.no_price
                   || ' 筆，兩項都缺的會各算一次），完全沒有併進任何金額；實際毛利可能比這裡高或低。');
  END IF;
  IF t.mov_missing > 0 THEN
    v_w := v_w || ('有 ' || t.mov_missing || ' 筆出貨找不到對應的庫存異動紀錄（成本資料不存在），已列在「未列入毛利」。');
  END IF;
  IF s.loss_cnt > 0 THEN
    v_w := v_w || ('有 ' || s.loss_cnt || ' 個商品當天整體是賠錢賣（合計毛利 ' || _mcp_hq_jsfixed(s.loss_profit, 0) || ' 元；逐筆看成本比分店價貴的明細 '
                   || t.lines_loss || ' 筆），已經算在總毛利裡。');
  END IF;
  IF s.multi_price > 0 THEN
    v_w := v_w || ('有 ' || s.multi_price || ' 個商品同一天出現兩種以上分店價，很可能給錯價，請用商品明細工具看是哪些。');
  END IF;
  IF r.lines > 0 THEN
    v_w := v_w || ('當日有分店退回總倉 ' || r.lines || ' 筆（數量 ' || _mcp_hq_qty(r.qty) || '、金額 ' || _mcp_hq_jsfixed(r.amt, 0)
                   || ' 元），僅供參考，沒有從上面的毛利扣掉。');
  END IF;
  IF v_other > 0 THEN
    v_w := v_w || ('當天另有其他租戶的總倉出貨 ' || v_other || ' 張，這裡沒有算進來；速報頁會把它們列在「未列入毛利」，所以兩邊「未列入」筆數會不同。')::text;
  END IF;
  IF p_day = p_today THEN
    v_w := v_w || '查的是今天：今天還沒過完，之後出貨會讓數字繼續變。'::text;
  END IF;

  RETURN jsonb_build_object(
    '來源標籤', _mcp_hq_label(),
    'date', p_day,
    'timezone', 'Asia/Taipei',
    'today', p_today,
    'prev_date', p_day - 1,
    'next_date', CASE WHEN p_day < p_today THEN p_day + 1 END,
    'status', v_status,
    'total_profit', CASE WHEN v_status IN ('ok', 'no_shipment') THEN v_profit_r END,
    'margin_pct', CASE WHEN v_status = 'ok' THEN v_rate END,
    'total_sales', CASE WHEN v_status IN ('ok', 'no_shipment') THEN v_sales_r END,
    'total_cost', CASE WHEN v_status IN ('ok', 'no_shipment') THEN v_cost_r END,
    'total_qty', CASE WHEN v_status IN ('ok', 'no_shipment') THEN _mcp_hq_qty(t.qty_ok) END,
    'lines_counted', t.lines_ok,
    'shipment_docs', v_docs,
    'shipment_lines', t.lines,
    'not_counted', jsonb_build_object('lines', t.lines_ng, 'qty', _mcp_hq_qty(t.qty_ng),
                                      'lines_missing_cost', t.no_cost, 'lines_missing_branch_price', t.no_price,
                                      'note', '缺成本或缺分店價，完全沒有算進任何金額'),
    'branch_reject_return', jsonb_build_object('lines', t.rej_lines, 'qty', _mcp_hq_qty(t.rej_qty),
                                      'note', '分店拒收時系統自動開的退回單（AT-RET-），總倉確實出過貨，已經算在上面'),
    'return_to_hq_reference', jsonb_build_object('lines', r.lines, 'qty', _mcp_hq_qty(r.qty), 'amount', _mcp_hq_jsfixed(r.amt, 0),
                                      'note', '分店退貨回總倉（以總倉收到那天認列），僅供參考，沒有從毛利扣掉'),
    'loss_products', jsonb_build_object('count', s.loss_cnt, 'profit', _mcp_hq_jsfixed(s.loss_profit, 0), 'lines_cost_above_price', t.lines_loss),
    'multi_price_products', s.multi_price,
    'full_precision', jsonb_build_object('sales', round(t.sales::numeric, 4), 'cost', round(t.cost::numeric, 4),
                                         'profit', round(t.profit::numeric, 4), 'note', '雙精度浮點加總（跟速報頁同算法）四捨五入到小數 4 位，只供對帳'),
    'warnings', to_jsonb(v_w),
    '口徑說明', _mcp_hq_basis());
END $$;

-- ---------------------------------------------------------------------
-- (d) 驗金鑰＋呼叫次數上限＋稽核
-- ---------------------------------------------------------------------
-- 回 {"grant_id":n,"tenant_id":…} ＝ 可以查；回 {"error":...} ＝ 不行。
-- 每次呼叫都更新 last_used_at、call_count、每分鐘／每天計數（同一列 UPDATE，併發也算得準）。
-- 超過上限時：同一分鐘只回報一次「要記稽核」（log=true），其餘不再寫稽核，避免被灌爆。
CREATE OR REPLACE FUNCTION public._mcp_hq_auth(p_token text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_gid  bigint;
  v_g    mcp_hq_grants%ROWTYPE;
  v_now  timestamptz := now();
  v_min  timestamptz := date_trunc('minute', now());
  v_day  date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_log  boolean;
BEGIN
  IF p_token IS NULL OR p_token !~ '^hq_key_[0-9a-f]{64}$' THEN
    RETURN jsonb_build_object('error', 'invalid_token');
  END IF;
  SELECT t.grant_id INTO v_gid FROM mcp_hq_tokens t WHERE t.token_hash = _mcp_hq_hash(p_token);
  IF v_gid IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;

  UPDATE mcp_hq_grants g
     SET last_used_at = v_now,
         call_count   = g.call_count + 1,
         minute_count = CASE WHEN g.minute_start = v_min THEN g.minute_count + 1 ELSE 1 END,
         minute_start = v_min,
         day_count    = CASE WHEN g.day_key = v_day THEN g.day_count + 1 ELSE 1 END,
         day_key      = v_day
   WHERE g.id = v_gid
     AND g.revoked_at IS NULL
     AND (g.expires_at IS NULL OR g.expires_at > v_now)
  RETURNING g.* INTO v_g;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;

  IF v_g.minute_count > v_g.per_minute_limit OR v_g.day_count > v_g.per_day_limit THEN
    UPDATE mcp_hq_grants g SET limited_logged_minute = v_min
     WHERE g.id = v_g.id AND g.limited_logged_minute IS DISTINCT FROM v_min
    RETURNING true INTO v_log;
    RETURN jsonb_build_object('error', 'rate_limited', 'grant_id', v_g.id, 'log', COALESCE(v_log, false),
      'message', CASE WHEN v_g.minute_count > v_g.per_minute_limit
                      THEN '查得太頻繁了（每分鐘最多 ' || v_g.per_minute_limit || ' 次），請過一分鐘再問。'
                      ELSE '今天查詢次數已達上限（每天 ' || v_g.per_day_limit || ' 次），明天會自動恢復；急用請找小瀾調整。' END);
  END IF;
  RETURN jsonb_build_object('grant_id', v_g.id, 'tenant_id', v_g.tenant_id);
END $$;

-- 稽核一列。error 欄＝錯誤代碼（內部錯誤加資料庫錯誤代碼，例：internal_error:42P01），不存錯誤全文與金鑰。
-- p_request_id 有值時同一個只記一次（雲端函式補記失敗用）。
CREATE OR REPLACE FUNCTION public._mcp_hq_audit(p_gid bigint, p_tool text, p_args jsonb, p_result jsonb,
                                                p_t0 timestamptz, p_rows int, p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO mcp_hq_audit_log (grant_id, tool, args, ok, error, row_count, ms, request_id)
  VALUES (p_gid, left(p_tool, 60),
          CASE WHEN octet_length(COALESCE(p_args, '{}'::jsonb)::text) > 2000
               THEN jsonb_build_object('truncated', true) ELSE COALESCE(p_args, '{}'::jsonb) END,
          NOT (COALESCE(p_result, '{}'::jsonb) ? 'error'),
          CASE WHEN COALESCE(p_result, '{}'::jsonb) ? 'error'
               THEN left((p_result ->> 'error') || COALESCE(':' || (p_result ->> 'sqlstate'), ''), 80) END,
          p_rows,
          GREATEST(0, (extract(epoch FROM clock_timestamp() - p_t0) * 1000))::int,
          p_request_id)
  ON CONFLICT (request_id) WHERE request_id IS NOT NULL DO NOTHING;
$$;

-- 金鑰不過／超過上限時的回覆：只回錯誤，不帶任何資料；超過上限每分鐘記一筆稽核
CREATE OR REPLACE FUNCTION public._mcp_hq_reject(p_auth jsonb, p_tool text, p_args jsonb, p_t0 timestamptz)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_res jsonb;
BEGIN
  IF p_auth ->> 'error' = 'rate_limited' THEN
    v_res := jsonb_build_object('error', 'rate_limited', 'message', p_auth ->> 'message',
                                '來源標籤', _mcp_hq_label(), 'warnings', '[]'::jsonb, '口徑說明', _mcp_hq_basis());
    IF (p_auth ->> 'log')::boolean THEN
      PERFORM _mcp_hq_audit((p_auth ->> 'grant_id')::bigint, p_tool, p_args, v_res, p_t0, 0);
    END IF;
    RETURN v_res;
  END IF;
  RETURN jsonb_build_object('error', 'invalid_token', 'message', '金鑰無效或已撤銷。');
END $$;

-- 查詢中途出現預料外的錯誤：回固定訊息（不回資料、不回錯誤全文），sqlstate 只進稽核，回傳前會拿掉
CREATE OR REPLACE FUNCTION public._mcp_hq_internal_error(p_sqlstate text)
RETURNS jsonb LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, public
AS $$
  SELECT jsonb_build_object('error', 'internal_error',
           'message', '查詢時系統出了問題，已經記錄下來；請稍後再試，或請小瀾查看。',
           'sqlstate', left(COALESCE(p_sqlstate, ''), 5),
           '來源標籤', public._mcp_hq_label(), 'warnings', '[]'::jsonb, '口徑說明', public._mcp_hq_basis())
$$;

-- 參數不合格：固定格式（帶訊息，不帶資料）
CREATE OR REPLACE FUNCTION public._mcp_hq_bad_args(p_msg text)
RETURNS jsonb LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, public
AS $$
  SELECT jsonb_build_object('error', 'bad_arguments', 'message', left(COALESCE(p_msg, ''), 200),
           '來源標籤', public._mcp_hq_label(), 'warnings', '[]'::jsonb, '口徑說明', public._mcp_hq_basis())
$$;

-- 雲端函式開場（initialize／ping／tools/list…）用：確認金鑰還能用。不回資料；跟查詢一樣計次數、套上限、記稽核。
CREATE OR REPLACE FUNCTION public.mcp_hq_check_token(p_token text, p_method text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_t0   timestamptz := clock_timestamp();
  v_m    text := 'mcp:' || CASE WHEN COALESCE(p_method, '') ~ '^[a-z][a-z/_]{0,30}$' THEN p_method ELSE 'other' END;
  v_auth jsonb;
BEGIN
  v_auth := _mcp_hq_auth(p_token);
  IF v_auth ? 'error' THEN RETURN _mcp_hq_reject(v_auth, v_m, '{}'::jsonb, v_t0); END IF;
  PERFORM _mcp_hq_audit((v_auth ->> 'grant_id')::bigint, v_m, '{}'::jsonb, '{}'::jsonb, v_t0, 0);
  RETURN jsonb_build_object('ok', true);
END $$;

-- 雲端函式查詢逾時／連線中斷（整筆被資料庫回滾、查詢函式自己記不到）時，補一筆稽核。
-- 只收：工具名（白名單）、代碼（小寫英數底線）、請求編號（UUID，必填；同一個只記一次）。不收資料內容。也計次數、套上限。
CREATE OR REPLACE FUNCTION public.mcp_hq_report_failure(p_token text, p_tool text, p_code text, p_request_id text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_t0   timestamptz := clock_timestamp();
  v_tool text := CASE WHEN p_tool IN ('get_group_buy_flash', 'get_group_buy_flash_items') THEN p_tool ELSE 'other' END;
  v_code text := CASE WHEN COALESCE(p_code, '') ~ '^[a-z0-9_]{1,40}$' THEN p_code ELSE 'other' END;
  v_rid  text := CASE WHEN COALESCE(p_request_id, '') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                      THEN p_request_id END;
  v_auth jsonb;
BEGIN
  v_auth := _mcp_hq_auth(p_token);
  IF v_auth ? 'error' THEN RETURN _mcp_hq_reject(v_auth, v_tool, '{}'::jsonb, v_t0); END IF;
  IF v_rid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'bad_request_id'); END IF;
  -- 這種紀錄是「雲端函式（或任何拿著有效金鑰的人）自己回報的」，資料庫無法證明真的是雲端函式送的：
  --   稽核裡標成 client_reported_unverified；每把金鑰每小時最多記 20 筆，超過就不記（防止灌假紀錄）。
  IF (SELECT count(*) FROM mcp_hq_audit_log a
       WHERE a.grant_id = (v_auth ->> 'grant_id')::bigint AND a.request_id IS NOT NULL
         AND a.created_at > now() - interval '1 hour') >= 20 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'too_many_failure_reports');
  END IF;
  PERFORM _mcp_hq_audit((v_auth ->> 'grant_id')::bigint, v_tool,
                        jsonb_build_object('request_id', v_rid, 'source', 'client_reported_unverified'),
                        jsonb_build_object('error', 'edge_failure', 'sqlstate', v_code), v_t0, 0, v_rid);
  RETURN jsonb_build_object('ok', true);
END $$;

-- ---------------------------------------------------------------------
-- (e) 兩支查詢工具。共同規則：
--   ‧ 第一行驗金鑰，不過就 return 錯誤（不碰任何業務表）。
--   ‧ 只 SELECT；唯一的寫入是 _mcp_hq_auth（使用時間、次數）與 _mcp_hq_audit（稽核）。
--   ‧ 參數不合格回 bad_arguments；其他預料外的錯誤回 internal_error。兩種都照樣記稽核、計次數（查詢區塊另包一層，錯了只回滾查詢那層）。
--   ‧ 每個回傳頂層都有 來源標籤、warnings、口徑說明。
--   ‧ 只看金鑰綁定的那一個租戶；不回任何客人、店員、分店名稱或單號。
-- ---------------------------------------------------------------------

-- ---- 1. 團購速報總覽 -------------------------------------------------
CREATE OR REPLACE FUNCTION public.mcp_hq_flash(p_token text, p_date text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_tool CONSTANT text := 'get_group_buy_flash';
  v_t0    timestamptz := clock_timestamp();
  v_args  jsonb := jsonb_strip_nulls(jsonb_build_object('date', left(p_date, 40)));
  v_auth  jsonb;
  v_gid   bigint;
  v_res   jsonb;
  v_rows  int := 0;
  v_today date := _mcp_hq_today();
  v_day   date;
BEGIN
  v_auth := _mcp_hq_auth(p_token);
  IF v_auth ? 'error' THEN RETURN _mcp_hq_reject(v_auth, c_tool, v_args, v_t0); END IF;
  v_gid := (v_auth ->> 'grant_id')::bigint;

  BEGIN
    v_day := COALESCE(_mcp_hq_a_date(p_date), v_today);
    IF v_day > v_today THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = '還沒到的日子沒有出貨資料（今天台北是 ' || v_today || '）';
    END IF;
    IF v_day < DATE '2025-01-01' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = '日期太早了，NEW-ERP 沒有那麼早的資料';
    END IF;
    v_res := _mcp_hq_day_summary((v_auth ->> 'tenant_id')::uuid, v_day, v_today);
    v_rows := 1;
  EXCEPTION
    WHEN invalid_parameter_value OR invalid_text_representation OR invalid_datetime_format
         OR datetime_field_overflow OR numeric_value_out_of_range THEN
      v_res := _mcp_hq_bad_args(SQLERRM);
      v_rows := 0;
    WHEN OTHERS THEN
      v_res := _mcp_hq_internal_error(SQLSTATE);
      v_rows := 0;
  END;

  PERFORM _mcp_hq_audit(v_gid, c_tool, v_args, v_res, v_t0, v_rows);
  RETURN v_res - 'sqlstate';
END $$;

-- ---- 2. 商品明細 -----------------------------------------------------
-- 預設依銷貨額大到小（＝速報頁預設排序）；p_top_n 1～50（預設 20）；p_offset 翻頁；p_only_loss 只看整體賠錢的商品；
-- p_order_by：sales（預設）／profit（毛利高到低）／loss（毛利低到高）／qty（數量）／margin（毛利率）
CREATE OR REPLACE FUNCTION public.mcp_hq_flash_items(p_token text, p_date text DEFAULT NULL, p_top_n integer DEFAULT NULL,
                                                     p_only_loss boolean DEFAULT NULL, p_offset integer DEFAULT NULL,
                                                     p_order_by text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_tool CONSTANT text := 'get_group_buy_flash_items';
  c_max  CONSTANT int := 50;
  v_t0    timestamptz := clock_timestamp();
  v_args  jsonb := jsonb_strip_nulls(jsonb_build_object('date', left(p_date, 40), 'top_n', p_top_n, 'only_loss', p_only_loss,
                                                        'offset', p_offset, 'order_by', left(p_order_by, 20)));
  v_auth  jsonb;
  v_gid   bigint;
  v_tenant uuid;
  v_res   jsonb;
  v_rows  int := 0;
  v_today date := _mcp_hq_today();
  v_day   date;
  v_n     int := LEAST(GREATEST(COALESCE(p_top_n, 20), 1), c_max);
  v_off   int := LEAST(GREATEST(COALESCE(p_offset, 0), 0), 100000);
  v_loss  boolean := COALESCE(p_only_loss, false);
  v_ord   text := lower(btrim(COALESCE(p_order_by, '')));
  v_sum   jsonb;
  v_from  timestamptz;
  v_to    timestamptz;
BEGIN
  v_auth := _mcp_hq_auth(p_token);
  IF v_auth ? 'error' THEN RETURN _mcp_hq_reject(v_auth, c_tool, v_args, v_t0); END IF;
  v_gid := (v_auth ->> 'grant_id')::bigint;
  v_tenant := (v_auth ->> 'tenant_id')::uuid;

  BEGIN
    v_day := COALESCE(_mcp_hq_a_date(p_date), v_today);
    IF v_day > v_today THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = '還沒到的日子沒有出貨資料（今天台北是 ' || v_today || '）';
    END IF;
    IF v_day < DATE '2025-01-01' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = '日期太早了，NEW-ERP 沒有那麼早的資料';
    END IF;
    IF v_ord = '' THEN v_ord := 'sales'; END IF;
    IF v_ord NOT IN ('sales', 'profit', 'loss', 'qty', 'margin') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'order_by 只能是 sales / profit / loss / qty / margin';
    END IF;
    v_from := (v_day::timestamp AT TIME ZONE 'Asia/Taipei');
    v_to   := ((v_day + 1)::timestamp AT TIME ZONE 'Asia/Taipei');
    v_sum  := _mcp_hq_day_summary(v_tenant, v_day, v_today);

    WITH l AS (SELECT * FROM _mcp_hq_ship_lines(v_tenant, v_from, v_to)),
    tp AS (SELECT sum(l.qty::float8 * (l.price::float8 - l.cost::float8) ORDER BY l.ord) FILTER (WHERE l.countable) AS profit FROM l),
    g AS (                                           -- 速報頁第 6 段：每個商品（sku）一列
      SELECT l.sku_id,
             count(*) FILTER (WHERE l.countable) AS lines_ok,
             COALESCE(sum(l.qty) FILTER (WHERE l.countable), 0) AS qty_ok,
             -- 金額：雙精度浮點、照頁面順序累加（同總覽）
             COALESCE(sum(l.qty::float8 * l.price::float8 ORDER BY l.ord) FILTER (WHERE l.countable), 0) AS sales,
             COALESCE(sum(l.qty::float8 * (l.price::float8 - l.cost::float8) ORDER BY l.ord) FILTER (WHERE l.countable), 0) AS profit,
             count(*) FILTER (WHERE NOT l.countable) AS lines_ng,
             COALESCE(sum(l.qty) FILTER (WHERE NOT l.countable), 0) AS qty_ng,
             min(l.price) FILTER (WHERE l.countable) AS pmin, max(l.price) FILTER (WHERE l.countable) AS pmax,
             count(DISTINCT l.price) FILTER (WHERE l.countable) AS pkinds,
             min(l.cost) FILTER (WHERE l.countable) AS cmin, max(l.cost) FILTER (WHERE l.countable) AS cmax,
             count(DISTINCT l.cost) FILTER (WHERE l.countable) AS ckinds
        FROM l GROUP BY l.sku_id),
    nm AS (                                          -- 速報頁第 7 段：商品編號與名稱（查不到也不丟掉）
      SELECT g.*,
             COALESCE(NULLIF(sk.sku_code, ''), '（商品內碼 ' || g.sku_id || '）') AS code,
             COALESCE(NULLIF(sk.product_name, ''), NULLIF(pd.name, ''), '（查無此商品 ' || g.sku_id || '）')
               || COALESCE(' ' || NULLIF(sk.variant_name, ''), '') AS name,
             CASE WHEN g.sales > 0 THEN g.profit / g.sales * 100 END AS rate
        FROM g
        LEFT JOIN skus sk ON sk.id = g.sku_id
        LEFT JOIN products pd ON pd.id = sk.product_id),
    ok AS (SELECT nm.* FROM nm WHERE nm.lines_ok > 0 AND (NOT v_loss OR nm.profit < 0)),
    ranked AS (
      SELECT ok.*, row_number() OVER (ORDER BY
               CASE WHEN v_ord = 'sales'  THEN ok.sales  END DESC NULLS LAST,
               CASE WHEN v_ord = 'profit' THEN ok.profit END DESC NULLS LAST,
               CASE WHEN v_ord = 'loss'   THEN ok.profit END ASC NULLS LAST,
               CASE WHEN v_ord = 'qty'    THEN ok.qty_ok END DESC NULLS LAST,
               CASE WHEN v_ord = 'margin' THEN ok.rate   END DESC NULLS LAST,
               ok.code COLLATE "C", ok.sku_id) AS rn,
             count(*) OVER () AS total
        FROM ok),
    page AS (SELECT * FROM ranked WHERE rn > v_off AND rn <= v_off + v_n),
    ng AS (SELECT nm.* FROM nm WHERE nm.lines_ng > 0),
    mix AS (                                         -- 同一天出現多種分店價（進位到元看得出差別）的商品
      SELECT nm.* FROM nm WHERE nm.lines_ok > 0 AND nm.pkinds > 1 AND round(nm.pmin) <> round(nm.pmax))
    SELECT v_sum - 'warnings' - '口徑說明' || jsonb_build_object(
      'order_by', v_ord, 'only_loss', v_loss, 'top_n', v_n, 'offset', v_off,
      'products_total', COALESCE((SELECT max(total) FROM ranked), 0),
      'has_more', COALESCE((SELECT max(total) FROM ranked), 0) > v_off + v_n,
      'next_offset', CASE WHEN COALESCE((SELECT max(total) FROM ranked), 0) > v_off + v_n THEN v_off + v_n END,
      'items', COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'rank', p.rn,
          'sku_code', p.code,
          'name', p.name,
          'branch_price', CASE WHEN p.pkinds > 1 AND round(p.pmin) <> round(p.pmax)
                               THEN round(p.pmin) || ' ~ ' || round(p.pmax) ELSE round(p.pmin)::text END,
          'branch_price_kinds', p.pkinds,
          'multi_price_alert', (p.pkinds > 1 AND round(p.pmin) <> round(p.pmax)),
          'cost', CASE WHEN p.ckinds > 1 AND round(p.cmin) <> round(p.cmax)
                       THEN round(p.cmin) || ' ~ ' || round(p.cmax) ELSE round(p.cmin)::text END,
          'qty', _mcp_hq_qty(p.qty_ok),
          'sales', _mcp_hq_jsfixed(p.sales, 0),
          'profit', _mcp_hq_jsfixed(p.profit, 0),
          -- 百分比超過 ±10 億（例：當日總毛利只剩浮點殘值）沒有意義，給 null，不給天文數字
          'margin_pct', CASE WHEN abs(p.rate) <= 1e9 THEN _mcp_hq_jsfixed(p.rate, 1) END,
          'pct_of_day_profit', CASE WHEN (SELECT profit FROM tp) <> 0 AND abs(p.profit / (SELECT profit FROM tp) * 100) <= 1e9
                                    THEN _mcp_hq_jsfixed(p.profit / (SELECT profit FROM tp) * 100, 1) END,
          'lines_not_counted', p.lines_ng) ORDER BY p.rn) FROM page p), '[]'::jsonb),
      'not_counted_products_total', (SELECT count(*) FROM ng),
      'not_counted_products', COALESCE((SELECT jsonb_agg(jsonb_build_object('sku_code', x.code, 'name', x.name,
                                  'lines', x.lines_ng, 'qty', _mcp_hq_qty(x.qty_ng)) ORDER BY x.code COLLATE "C", x.sku_id)
                                FROM (SELECT * FROM ng ORDER BY ng.code COLLATE "C", ng.sku_id LIMIT 20) x), '[]'::jsonb),
      'multi_price_products_total', (SELECT count(*) FROM mix),
      'multi_price_products_list_truncated', (SELECT count(*) FROM mix) > 20,
      'multi_price_products_list', COALESCE((SELECT jsonb_agg(jsonb_build_object('sku_code', x.code, 'name', x.name,
                                  'kinds', x.pkinds,
                                  'prices', (SELECT jsonb_agg(jsonb_build_object('price', round(u.price), 'qty', _mcp_hq_qty(u.q)) ORDER BY u.price)
                                               FROM (SELECT l2.price, sum(l2.qty) AS q FROM l l2
                                                      WHERE l2.sku_id = x.sku_id AND l2.countable
                                                      GROUP BY l2.price ORDER BY l2.price LIMIT 10) u))
                                  ORDER BY x.code COLLATE "C", x.sku_id)
                                FROM (SELECT * FROM mix ORDER BY mix.code COLLATE "C", mix.sku_id LIMIT 20) x), '[]'::jsonb),
      'warnings', COALESCE(v_sum -> 'warnings', '[]'::jsonb)
                  || CASE WHEN COALESCE((SELECT max(total) FROM ranked), 0) > v_off + v_n
                          THEN jsonb_build_array('只列了第 ' || (v_off + 1) || '～' || (v_off + v_n) || ' 名，共 '
                                                 || (SELECT max(total) FROM ranked) || ' 個商品；要看後面的請帶 offset=' || (v_off + v_n) || '。')
                          ELSE '[]'::jsonb END
                  || CASE WHEN (SELECT count(*) FROM ng) > 20
                          THEN jsonb_build_array('未列入毛利的商品共 ' || (SELECT count(*) FROM ng) || ' 個，只列前 20 個。')
                          ELSE '[]'::jsonb END
                  || CASE WHEN (SELECT count(*) FROM mix) > 20
                          THEN jsonb_build_array('同一天多種分店價的商品共 ' || (SELECT count(*) FROM mix) || ' 個，清單只列前 20 個（依商品編號），不是全部。')
                          ELSE '[]'::jsonb END,
      '口徑說明', _mcp_hq_basis() || jsonb_build_array(
          '商品明細的分店價與成本是當天實際出的單價、沒有平均；同一天有兩種以上價格才顯示範圍。分店價出現兩種以上很可能是給錯價；成本有多種是不同批次的進價，屬正常。',
          '佔當日毛利＝這個商品的毛利 ÷ 當天總毛利（全精度）。')),
      (SELECT count(*) FROM page)::int
      INTO v_res, v_rows;
  EXCEPTION
    WHEN invalid_parameter_value OR invalid_text_representation OR invalid_datetime_format
         OR datetime_field_overflow OR numeric_value_out_of_range THEN
      v_res := _mcp_hq_bad_args(SQLERRM);
      v_rows := 0;
    WHEN OTHERS THEN
      v_res := _mcp_hq_internal_error(SQLSTATE);
      v_rows := 0;
  END;

  PERFORM _mcp_hq_audit(v_gid, c_tool, v_args, v_res, v_t0, v_rows);
  RETURN v_res - 'sqlstate';
END $$;

-- ---------------------------------------------------------------------
-- (f) 管理函式（只開給資料庫擁有者＝小瀾在 Supabase SQL 視窗；見 (g) 不 GRANT 給任何前端角色）
-- ---------------------------------------------------------------------
-- 產生金鑰：原文只在這裡顯示一次，資料庫只存雜湊。預設只准有一把有效金鑰（要第二把要明確說）。
-- 租戶：不給＝自動找「近 60 天有總倉出貨給分店的那一個租戶」；找到 0 個或 2 個以上就停下來，請把 p_tenant_id 填上。
CREATE OR REPLACE FUNCTION public.mcp_hq_admin_create_key(
  p_label text, p_tenant_id uuid DEFAULT NULL, p_per_minute int DEFAULT 20, p_per_day int DEFAULT 300,
  p_allow_second boolean DEFAULT false)
RETURNS TABLE ("金鑰編號" bigint, "金鑰_只顯示這一次" text, "說明" text)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_key    text;
  v_id     bigint;
  v_active int;
  v_tenant uuid := p_tenant_id;
  v_list   text;
  v_cnt    int;
BEGIN
  SELECT count(*) INTO v_active FROM mcp_hq_grants WHERE revoked_at IS NULL;
  IF v_active > 0 AND NOT p_allow_second THEN
    RAISE EXCEPTION '已經有 % 把有效金鑰；要換新的請先撤銷舊的（mcp_hq_admin_revoke），真的要第二把請把 p_allow_second 設 true', v_active;
  END IF;
  IF v_tenant IS NULL THEN
    SELECT count(*), string_agg(x.tenant_id::text || '（' || x.n || ' 張）', '、'), min(x.tenant_id::text)
      INTO v_cnt, v_list, v_tenant
      FROM (SELECT t.tenant_id, count(*) AS n FROM transfers t
             WHERE t.transfer_type = 'hq_to_store' AND t.shipped_at > now() - interval '60 days'
             GROUP BY t.tenant_id) x;
    IF v_cnt <> 1 THEN
      RAISE EXCEPTION '近 60 天有總倉出貨的租戶不是剛好一個（%：%），請把 p_tenant_id 填上要給哪一個', v_cnt, COALESCE(v_list, '沒有');
    END IF;
  ELSIF NOT EXISTS (SELECT 1 FROM transfers t WHERE t.tenant_id = v_tenant AND t.transfer_type = 'hq_to_store') THEN
    RAISE EXCEPTION '這個租戶 % 從來沒有總倉出貨給分店的單，確定沒填錯？', v_tenant;
  END IF;
  v_key := _mcp_hq_new_key();
  INSERT INTO mcp_hq_grants (label, key_hint, tenant_id, per_minute_limit, per_day_limit)
  VALUES (COALESCE(NULLIF(btrim(left(p_label, 50)), ''), '金鑰'), right(v_key, 4), v_tenant,
          COALESCE(p_per_minute, 20), COALESCE(p_per_day, 300))
  RETURNING id INTO v_id;
  INSERT INTO mcp_hq_tokens (token_hash, grant_id) VALUES (_mcp_hq_hash(v_key), v_id);
  RETURN QUERY SELECT v_id, v_key,
    '這串只顯示這一次，關掉就看不到了。設到 Muse 後不要另外存在聊天、群組或雲端筆記。末 4 碼 ' || right(v_key, 4)
    || '。不設期限；外流或手機遺失就立刻貼 ⑤ 撤銷。';
END $$;

-- 撤銷：p_grant_id 給 NULL＝撤銷全部有效金鑰（一鍵撤銷）。撤銷後立刻失效（雜湊直接刪掉）。
CREATE OR REPLACE FUNCTION public.mcp_hq_admin_revoke(p_grant_id bigint DEFAULT NULL, p_reason text DEFAULT '')
RETURNS TABLE ("撤銷的金鑰編號" bigint, "名稱" text, "末4碼" text, "撤銷時間" timestamptz)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN QUERY
  WITH r AS (
    UPDATE mcp_hq_grants g
       SET revoked_at = now(), revoked_reason = left(COALESCE(p_reason, ''), 200)
     WHERE g.revoked_at IS NULL AND (p_grant_id IS NULL OR g.id = p_grant_id)
    RETURNING g.id, g.label, g.key_hint, g.revoked_at)
  SELECT r.id, r.label, r.key_hint, r.revoked_at FROM r;
  DELETE FROM mcp_hq_tokens t
   WHERE t.grant_id IN (SELECT g.id FROM mcp_hq_grants g WHERE g.revoked_at IS NOT NULL);
END $$;

CREATE OR REPLACE FUNCTION public.mcp_hq_admin_set_limits(p_grant_id bigint, p_per_minute int, p_per_day int)
RETURNS TABLE ("金鑰編號" bigint, "每分鐘上限" int, "每天上限" int)
LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  UPDATE mcp_hq_grants
     SET per_minute_limit = COALESCE(p_per_minute, per_minute_limit),
         per_day_limit = COALESCE(p_per_day, per_day_limit)
   WHERE id = p_grant_id
  RETURNING id, per_minute_limit, per_day_limit;
$$;

-- 狀態：最後使用時間、累計次數、今天次數、近 7 天深夜（00–06 點）使用次數
CREATE OR REPLACE FUNCTION public.mcp_hq_admin_status()
RETURNS TABLE ("金鑰編號" bigint, "名稱" text, "末4碼" text, "狀態" text, "租戶" text,
               "建立時間_台北" timestamp, "最後使用_台北" timestamp, "距今幾小時沒用" numeric,
               "累計呼叫" bigint, "今天呼叫" int, "每分鐘上限" int, "每天上限" int,
               "近7天深夜00到06點呼叫" bigint, "近7天失敗或被擋" bigint, "撤銷時間_台北" timestamp, "撤銷原因" text)
LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT g.id, g.label, g.key_hint,
         CASE WHEN g.revoked_at IS NOT NULL THEN '已撤銷' ELSE '有效' END,
         g.tenant_id::text,
         g.created_at AT TIME ZONE 'Asia/Taipei',
         g.last_used_at AT TIME ZONE 'Asia/Taipei',
         round(extract(epoch FROM now() - g.last_used_at)::numeric / 3600, 1),
         g.call_count,
         CASE WHEN g.day_key = (now() AT TIME ZONE 'Asia/Taipei')::date THEN g.day_count ELSE 0 END,
         g.per_minute_limit, g.per_day_limit,
         (SELECT count(*) FROM mcp_hq_audit_log a
           WHERE a.grant_id = g.id AND a.created_at > now() - interval '7 days'
             AND extract(hour FROM a.created_at AT TIME ZONE 'Asia/Taipei') < 6),
         (SELECT count(*) FROM mcp_hq_audit_log a
           WHERE a.grant_id = g.id AND a.created_at > now() - interval '7 days' AND NOT a.ok),
         g.revoked_at AT TIME ZONE 'Asia/Taipei', g.revoked_reason
    FROM mcp_hq_grants g
   ORDER BY g.revoked_at IS NOT NULL, g.id DESC;
$$;

CREATE OR REPLACE FUNCTION public.mcp_hq_admin_audit(p_days int DEFAULT 7, p_limit int DEFAULT 200)
RETURNS TABLE ("時間_台北" timestamp, "金鑰編號" bigint, "工具" text, "參數" jsonb,
               "成功" boolean, "錯誤" text, "回傳筆數" int, "毫秒" int)
LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT a.created_at AT TIME ZONE 'Asia/Taipei', a.grant_id, a.tool, a.args, a.ok, a.error, a.row_count, a.ms
    FROM mcp_hq_audit_log a
   WHERE a.created_at > now() - make_interval(days => LEAST(GREATEST(COALESCE(p_days, 7), 1), 366))
   ORDER BY a.created_at DESC, a.id DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 5000);
$$;

-- ---------------------------------------------------------------------
-- (f2) 註記：本連接器建的每張表、每支函式都掛上「mcp-hq:」註記（下次重貼時前置檢查靠它分辨是不是自己的）
-- ---------------------------------------------------------------------
DO $mark$
DECLARE o record;
BEGIN
  FOR o IN SELECT p.oid::regprocedure::text AS sig FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%') LOOP
    EXECUTE format('COMMENT ON FUNCTION %s IS %L', o.sig, 'mcp-hq:團購速報 Muse 只讀連接器（2026-12-17）');
  END LOOP;
  -- 表：只標本連接器自己的 3 張（不依名稱前綴掃）
  COMMENT ON TABLE public.mcp_hq_grants    IS 'mcp-hq:團購速報 Muse 只讀連接器（2026-12-17）';
  COMMENT ON TABLE public.mcp_hq_tokens    IS 'mcp-hq:團購速報 Muse 只讀連接器（2026-12-17）';
  COMMENT ON TABLE public.mcp_hq_audit_log IS 'mcp-hq:團購速報 Muse 只讀連接器（2026-12-17）';
END
$mark$;

-- ---------------------------------------------------------------------
-- (g) 權限：每次安裝都「完整重設」。
--     先把本案每張表、序號、每支函式上「擁有者以外」的所有授權全部收回（包含 PUBLIC、anon、authenticated、
--     service_role，以及任何人另外加給其他角色的授權；CREATE OR REPLACE 會保留舊授權，所以一定要逐一收回），
--     再只把 4 支（用「完整簽章」比對，同名不同參數的不會被一起開）開給 anon（雲端函式用）。
-- ---------------------------------------------------------------------
DO $perm$
DECLARE
  o record;
  g record;
  v_kind text;
  v_anon oid[] := ARRAY[
    'public.mcp_hq_check_token(text,text)'::regprocedure::oid,
    'public.mcp_hq_report_failure(text,text,text,text)'::regprocedure::oid,
    'public.mcp_hq_flash(text,text)'::regprocedure::oid,
    'public.mcp_hq_flash_items(text,text,integer,boolean,integer,text)'::regprocedure::oid];
BEGIN
  -- 只處理本連接器自己的 3 張表＋它們的自動編號序列（精確編號；不依名稱前綴掃，別人的同名前綴物件不會被碰）
  FOR o IN SELECT c.oid, c.relkind, c.relowner, c.oid::regclass::text AS nm
             FROM pg_class c
            WHERE c.oid = ANY (ARRAY[
                    'public.mcp_hq_grants'::regclass::oid, 'public.mcp_hq_tokens'::regclass::oid, 'public.mcp_hq_audit_log'::regclass::oid,
                    pg_get_serial_sequence('public.mcp_hq_grants', 'id')::regclass::oid,
                    pg_get_serial_sequence('public.mcp_hq_audit_log', 'id')::regclass::oid]) LOOP
    v_kind := CASE o.relkind WHEN 'S' THEN 'SEQUENCE' ELSE 'TABLE' END;
    EXECUTE format('REVOKE ALL ON %s %s FROM PUBLIC', v_kind, o.nm);
    FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = o.oid AND a.grantee <> 0 AND a.grantee <> o.relowner LOOP
      EXECUTE format('REVOKE ALL ON %s %s FROM %I', v_kind, o.nm, pg_get_userbyid(g.grantee));
    END LOOP;
  END LOOP;

  FOR o IN SELECT p.oid, p.proowner, p.oid::regprocedure::text AS sig
             FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%') LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', o.sig);
    FOR g IN SELECT DISTINCT a.grantee FROM pg_proc p, aclexplode(p.proacl) a
              WHERE p.oid = o.oid AND a.grantee <> 0 AND a.grantee <> o.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', o.sig, pg_get_userbyid(g.grantee));
    END LOOP;
    IF o.oid = ANY (v_anon) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon', o.sig);
    END IF;
  END LOOP;
END
$perm$;

-- ---------------------------------------------------------------------
-- (h) 裝完自檢（同一個交易內；不過就整支回滾、什麼都不留）。正式驗收請另外貼 ② 與 2b。
--     授權名單要「完全等於」允許名單（以完整簽章比對）：表／序號除了擁有者誰都沒有；函式只有那 4 支、只開給 anon 執行。
-- ---------------------------------------------------------------------
DO $chk$
DECLARE
  v_bad text;
  v_anon oid := (SELECT oid FROM pg_roles WHERE rolname = 'anon');
  v_allow oid[] := ARRAY[
    'public.mcp_hq_check_token(text,text)'::regprocedure::oid,
    'public.mcp_hq_report_failure(text,text,text,text)'::regprocedure::oid,
    'public.mcp_hq_flash(text,text)'::regprocedure::oid,
    'public.mcp_hq_flash_items(text,text,integer,boolean,integer,text)'::regprocedure::oid];
BEGIN
  SELECT string_agg(c.relname || '→' || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END, '、') INTO v_bad
    FROM pg_class c, aclexplode(c.relacl) a
   WHERE c.oid = ANY (ARRAY[
           'public.mcp_hq_grants'::regclass::oid, 'public.mcp_hq_tokens'::regclass::oid, 'public.mcp_hq_audit_log'::regclass::oid,
           pg_get_serial_sequence('public.mcp_hq_grants', 'id')::regclass::oid,
           pg_get_serial_sequence('public.mcp_hq_audit_log', 'id')::regclass::oid])
     AND a.grantee <> c.relowner;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION '自檢沒過：表／序號還有別人的權限：%，整支已回滾', v_bad; END IF;

  SELECT string_agg(p.oid::regprocedure::text, '、') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%') AND p.proacl IS NULL;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION '自檢沒過：函式還是預設權限（人人可叫）：%，整支已回滾', v_bad; END IF;

  SELECT string_agg(p.oid::regprocedure::text || '→' || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END, '、') INTO v_bad
    FROM pg_proc p, aclexplode(p.proacl) a
   WHERE p.pronamespace = 'public'::regnamespace AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%')
     AND a.grantee <> p.proowner
     AND NOT (a.grantee = v_anon AND a.privilege_type = 'EXECUTE' AND p.oid = ANY (v_allow));
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION '自檢沒過：函式有不該有的授權：%，整支已回滾', v_bad; END IF;

  IF (SELECT count(DISTINCT p.oid) FROM pg_proc p, aclexplode(p.proacl) a
       WHERE p.oid = ANY (v_allow) AND a.grantee = v_anon AND a.privilege_type = 'EXECUTE') <> 4 THEN
    RAISE EXCEPTION '自檢沒過：開給 anon 的函式不是剛好那 4 支（以完整簽章比對），整支已回滾';
  END IF;

  SELECT string_agg(p.proname, '、') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%') AND p.prosecdef
     AND (p.proconfig IS NULL OR NOT ('search_path=public, pg_temp' = ANY (p.proconfig)));
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION '自檢沒過：SECURITY DEFINER 函式的 search_path 不是固定的 public, pg_temp：%', v_bad; END IF;

  SELECT string_agg(p.proname, '、') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND (p.proname LIKE 'mcp\_hq\_%' OR p.proname LIKE '\_mcp\_hq\_%') AND NOT p.prosecdef
     AND (p.proconfig IS NULL OR NOT (('search_path=public, pg_temp' = ANY (p.proconfig)) OR ('search_path=pg_catalog, public' = ANY (p.proconfig))));
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION '自檢沒過：函式沒有固定 search_path：%', v_bad; END IF;
END
$chk$;

COMMIT;

SELECT '✅ 團購速報 Muse 只讀連接器已安裝（還沒有任何金鑰）。下一步：貼 ② 驗證，再貼 2b 煙霧驗證，都通過才產生金鑰。' AS "結果";
