-- ============================================================================
-- 20261219000100_line_todo_notify.sql
--
-- LINE 記事本「還沒加單」提醒：把指定門市社群裡、機器人沒加成單的留言，
-- 定時整理成一則訊息，推到店長綁定的 LINE（另一個只發通知的官方帳號）。
--
-- 只新增，不改任何既有表／函式：
--   * 待處理判斷呼叫現有 _line_note_comment_is_todo 四參數版（20261028000000），不重建。
--   * 「已經有人加過單」比照 _line_note_settle_keyed_comments（20260928000000）的判準，
--     但這裡只讀、不改留言狀態。
--   * 找會員呼叫現有 _line_note_find_member（最新 20260929020000），不重建。
--
-- 撈哪些留言（全部同時成立）：
--   社群 line_note_communities.store_id = 設定表的門市；團 status='open'；
--   不是結單宣告（is_closing_notice）；沒被清掉（cleared_at）；
--   A 類：unmatched / error；pending 超過 30 分鐘；no_order 且待處理判斷成立
--         （「限量只加到部分」是 ordered，不在範圍內）
--   B 類：其餘 no_order，但文字像要下單（_line_todo_notify_looks_like_order，只在本功能用）
--   排除：同一會員在該團有有效訂單、且有品項是留言之後建的。
--
-- 什麼時候發（台北時間，settings.daily_times 預設 08:00、17:00）：
--   daily  ：每天固定時段，只列還沒通知過的。
--   pre2h  ：收單（COALESCE(customer_end_at, end_at)）前 2 小時，該團還沒解決的全部再列一次。
--   pre30m ：收單前 30 分鐘，只列還沒通知過的。
--   每個時段（setting × slot_key）只評估一次（line_todo_notify_slots），沒有就不發；
--   同一則留言同一時段由 UNIQUE 擋住，絕不重列。
--
-- 怎麼送：pg_cron 每 5 分鐘叫 _line_todo_notify_tick()，在資料庫裡排好批次；
--   有要送的才 net.http_post 叫雲端函式 line-todo-notify（網址由 vault 的
--   line_note_worker_url 換名字推出，密鑰沿用 line_note_cron_secret，不新增 vault 項目）。
--   函式 claim → 推 LINE → mark。失敗最多 3 次（間隔 10、20 分鐘），之後 gave_up 不再打；
--   同一筆重送沿用同一把 X-Line-Retry-Key，LINE 端不會重複送達。
--
-- 綁定：line_todo_notify_new_bind_code() 產一組一次性代碼（只存雜湊、預設 7 天有效）；
--   店長對官方帳號打這組代碼，webhook 驗簽後呼叫 line_todo_notify_bind() 記下 userId。
--
-- 權限：新表全開 RLS、不給任何政策，並收回 anon / authenticated 的表權限；
--   新函式 REVOKE FROM PUBLIC, anon, authenticated，只有雲端函式要叫的三支給 service_role。
--
-- 可重貼：表 IF NOT EXISTS、函式 CREATE OR REPLACE、排程先 unschedule 再 schedule。
-- Rollback：scripts/line-todo-notify/rollback.sql
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. 表
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.line_todo_notify_settings (
  id              BIGSERIAL PRIMARY KEY,
  tenant_id       UUID NOT NULL,
  store_id        BIGINT NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  enabled         BOOLEAN NOT NULL DEFAULT TRUE,
  daily_times     TEXT[] NOT NULL DEFAULT ARRAY['08:00','17:00']
                    CHECK (array_to_string(daily_times, ',')
                           ~ '^([01][0-9]|2[0-3]):[0-5][0-9](,([01][0-9]|2[0-3]):[0-5][0-9])*$'),
  admin_base_url  TEXT NOT NULL DEFAULT 'https://lt-foods.github.io/new_erp'
                    CHECK (admin_base_url ~ '^https://[^\s]+$'),
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (tenant_id, store_id)
);
COMMENT ON TABLE public.line_todo_notify_settings IS
  '記事本漏單提醒：哪一家店的社群留言要通知（20261219000100）。只有 service_role / SQL 視窗碰得到。';

CREATE TABLE IF NOT EXISTS public.line_todo_notify_recipients (
  id            BIGSERIAL PRIMARY KEY,
  setting_id    BIGINT NOT NULL REFERENCES public.line_todo_notify_settings(id) ON DELETE CASCADE,
  line_user_id  TEXT NOT NULL CHECK (line_user_id ~ '^U[0-9a-f]{32}$'),
  active        BOOLEAN NOT NULL DEFAULT TRUE,
  bound_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (setting_id, line_user_id)
);
COMMENT ON TABLE public.line_todo_notify_recipients IS
  '記事本漏單提醒：用綁定代碼綁好的收件人 LINE userId（通知專用官方帳號底下的 id）。';

CREATE TABLE IF NOT EXISTS public.line_todo_notify_bind_codes (
  id                 BIGSERIAL PRIMARY KEY,
  setting_id         BIGINT NOT NULL REFERENCES public.line_todo_notify_settings(id) ON DELETE CASCADE,
  code_hash          BYTEA NOT NULL UNIQUE,      -- sha256(去掉連字號、轉大寫後的代碼)，不存明碼
  expires_at         TIMESTAMPTZ NOT NULL,
  used_at            TIMESTAMPTZ,
  used_line_user_id  TEXT,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.line_todo_notify_slots (
  setting_id   BIGINT NOT NULL REFERENCES public.line_todo_notify_settings(id) ON DELETE CASCADE,
  slot_key     TEXT NOT NULL,      -- daily:YYYY-MM-DD HH:MI / pre2h:<團id>:<收單epoch> / pre30m:…
  kind         TEXT NOT NULL CHECK (kind IN ('daily','pre2h','pre30m')),
  campaign_id  BIGINT,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (setting_id, slot_key)
);
COMMENT ON TABLE public.line_todo_notify_slots IS
  '記事本漏單提醒：已評估過的時段（沒有留言也記），同一時段不會再評估第二次。';

CREATE TABLE IF NOT EXISTS public.line_todo_notify_batches (
  id          BIGSERIAL PRIMARY KEY,
  setting_id  BIGINT NOT NULL REFERENCES public.line_todo_notify_settings(id) ON DELETE CASCADE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.line_todo_notify_items (
  id          BIGSERIAL PRIMARY KEY,
  batch_id    BIGINT NOT NULL REFERENCES public.line_todo_notify_batches(id) ON DELETE CASCADE,
  setting_id  BIGINT NOT NULL REFERENCES public.line_todo_notify_settings(id) ON DELETE CASCADE,
  comment_id  BIGINT NOT NULL REFERENCES public.line_note_comments(id) ON DELETE CASCADE,
  slot_key    TEXT NOT NULL,
  slot_kind   TEXT NOT NULL CHECK (slot_kind IN ('daily','pre2h','pre30m')),
  kind        TEXT NOT NULL CHECK (kind IN ('A','B')),   -- A 機器人沒加成單、B 可能是要下單
  UNIQUE (setting_id, comment_id, slot_key)
);
CREATE INDEX IF NOT EXISTS idx_line_todo_notify_items_batch   ON public.line_todo_notify_items (batch_id);
CREATE INDEX IF NOT EXISTS idx_line_todo_notify_items_comment ON public.line_todo_notify_items (setting_id, comment_id);

CREATE TABLE IF NOT EXISTS public.line_todo_notify_deliveries (
  id            BIGSERIAL PRIMARY KEY,
  batch_id      BIGINT NOT NULL REFERENCES public.line_todo_notify_batches(id) ON DELETE CASCADE,
  recipient_id  BIGINT NOT NULL REFERENCES public.line_todo_notify_recipients(id) ON DELETE CASCADE,
  status        TEXT NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending','sending','sent','failed','gave_up')),
  attempts      INT NOT NULL DEFAULT 0,
  retry_key     UUID NOT NULL DEFAULT gen_random_uuid(),   -- LINE X-Line-Retry-Key，重送沿用
  claimed_at    TIMESTAMPTZ,
  next_try_at   TIMESTAMPTZ,
  sent_at       TIMESTAMPTZ,
  last_error    TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (batch_id, recipient_id)
);
CREATE INDEX IF NOT EXISTS idx_line_todo_notify_deliveries_open
  ON public.line_todo_notify_deliveries (status) WHERE status IN ('pending','sending','failed');

-- RLS 開、不給任何政策；再把 Supabase 預設發給 anon / authenticated 的表權限收回
ALTER TABLE public.line_todo_notify_settings   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.line_todo_notify_recipients ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.line_todo_notify_bind_codes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.line_todo_notify_slots      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.line_todo_notify_batches    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.line_todo_notify_items      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.line_todo_notify_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.line_todo_notify_settings, public.line_todo_notify_recipients,
                    public.line_todo_notify_bind_codes, public.line_todo_notify_slots,
                    public.line_todo_notify_batches, public.line_todo_notify_items,
                    public.line_todo_notify_deliveries
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON SEQUENCE public.line_todo_notify_settings_id_seq, public.line_todo_notify_recipients_id_seq,
                       public.line_todo_notify_bind_codes_id_seq, public.line_todo_notify_batches_id_seq,
                       public.line_todo_notify_items_id_seq, public.line_todo_notify_deliveries_id_seq
  FROM PUBLIC, anon, authenticated;


-- ----------------------------------------------------------------------------
-- 2. 「可能是要下單」：只在本功能用，不碰全店共用的待處理判斷
--    中：「我要那個雞腿兩包」「幫我留2」「兩份」「我要訂一盒」
--    不中：「好吃嗎」「請問什麼時候到貨」「謝謝」「不要了」
--    規則：有否定字眼 → 不算；有「數量＋單位」→ 算；有「要／留／訂」且不是問句 → 算。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._line_todo_notify_looks_like_order(p_text TEXT)
RETURNS BOOLEAN
LANGUAGE sql IMMUTABLE
SET search_path = public
AS $$
  SELECT CASE
    WHEN COALESCE(p_text, '') ~ '(不要|不用|不需要|不訂|不留|取消|退訂|別留|免了)' THEN FALSE
    WHEN COALESCE(p_text, '') ~ '[0-9０-９一二兩三四五六七八九十半]\s*(包|份|盒|組|顆|個|袋|罐|箱|瓶|斤|片|條|入|串|支|隻|件|杯|碗|塊|粒|尾|捲|公斤|kg|KG)' THEN TRUE
    WHEN COALESCE(p_text, '') ~ '(要|留|訂)'
     AND COALESCE(p_text, '') !~ '(嗎|請問|[?？]|什麼時候|何時|多少錢|怎麼|哪裡)' THEN TRUE
    WHEN COALESCE(p_text, '') ~ '(留|訂)\s*[0-9０-９一二兩三四五六七八九十]' THEN TRUE
    ELSE FALSE
  END;
$$;
REVOKE ALL ON FUNCTION public._line_todo_notify_looks_like_order(TEXT) FROM PUBLIC, anon, authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 3. 候選留言（唯讀）：某個設定現在該通知的留言
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._line_todo_notify_candidates(p_setting_id BIGINT, p_now TIMESTAMPTZ)
RETURNS TABLE (comment_id BIGINT, campaign_id BIGINT, close_at TIMESTAMPTZ, kind TEXT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  WITH s AS (
    SELECT st.id, st.tenant_id, st.store_id
      FROM line_todo_notify_settings st
     WHERE st.id = p_setting_id AND st.enabled
  ), base AS (
    SELECT c.id, c.member_id, c.member_no_hint, c.commenter_id, c.commenter_name, c.text,
           c.commented_at, c.created_at, c.status, c.resolution_note,
           p.campaign_id, COALESCE(g.customer_end_at, g.end_at) AS close_at,
           lc.store_id, s.tenant_id
      FROM s
      JOIN line_note_communities lc ON lc.tenant_id = s.tenant_id AND lc.store_id = s.store_id
      JOIN line_note_posts p        ON p.community_id = lc.id AND p.tenant_id = s.tenant_id
      JOIN group_buy_campaigns g    ON g.id = p.campaign_id AND g.tenant_id = s.tenant_id
      JOIN line_note_comments c     ON c.post_id = p.id AND c.tenant_id = s.tenant_id
     WHERE g.status = 'open'
       AND c.is_closing_notice IS NOT TRUE
       AND c.cleared_at IS NULL
       AND c.status IN ('unmatched','error','pending','no_order')
  ), k AS (
    SELECT b.*,
           CASE
             WHEN b.status IN ('unmatched','error') THEN 'A'
             WHEN b.status = 'pending' AND b.created_at <= p_now - INTERVAL '30 minutes' THEN 'A'
             WHEN b.status = 'no_order'
              AND public._line_note_comment_is_todo(b.status, b.member_no_hint, b.text, b.resolution_note) THEN 'A'
             WHEN b.status = 'no_order' AND public._line_todo_notify_looks_like_order(b.text) THEN 'B'
           END AS kind
      FROM base b
  ), who AS (
    -- 認人跟 _line_note_settle_keyed_comments（20260928000000）同一套
    SELECT k.*,
           COALESCE(k.member_id,
             (SELECT f.member_id
                FROM public._line_note_find_member(
                       k.tenant_id, NULLIF(TRIM(COALESCE(k.member_no_hint, '')), ''), k.commenter_id, k.store_id,
                       COALESCE(k.commenter_name, '') || ' ' || COALESCE(k.text, '')) f)) AS mid
      FROM k
     WHERE k.kind IS NOT NULL
  )
  SELECT w.id, w.campaign_id, w.close_at, w.kind
    FROM who w
   WHERE NOT (w.mid IS NOT NULL AND EXISTS (
           SELECT 1
             FROM customer_orders co
             JOIN customer_order_items coi ON coi.order_id = co.id
            WHERE co.tenant_id = w.tenant_id AND co.campaign_id = w.campaign_id AND co.member_id = w.mid
              AND co.status NOT IN ('cancelled','expired','transferred_out')
              AND coi.status <> 'cancelled' AND coi.created_at >= w.commented_at));
$$;
REVOKE ALL ON FUNCTION public._line_todo_notify_candidates(BIGINT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;

-- 這則留言在這個設定下「通知過了沒」：有排進批次、而且還沒放棄送（送成功或還在送）
CREATE OR REPLACE FUNCTION public._line_todo_notify_was_notified(p_setting_id BIGINT, p_comment_id BIGINT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
      FROM line_todo_notify_items i
      JOIN line_todo_notify_deliveries d ON d.batch_id = i.batch_id
     WHERE i.setting_id = p_setting_id AND i.comment_id = p_comment_id
       AND d.status IN ('pending','sending','failed','sent'));
$$;
REVOKE ALL ON FUNCTION public._line_todo_notify_was_notified(BIGINT, BIGINT) FROM PUBLIC, anon, authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 4. 排批次：看哪些時段到了，把該列的留言排進一個批次（每個設定每次最多一批）
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.line_todo_notify_prepare(p_now TIMESTAMPTZ DEFAULT NOW())
RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_local  TIMESTAMP := p_now AT TIME ZONE 'Asia/Taipei';
  v_n      INT := 0;
  v_batch  BIGINT;
  s        RECORD;
  sl       RECORD;
  c        RECORD;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('line_todo_notify_prepare'));

  -- 舊紀錄只留 60 天
  DELETE FROM line_todo_notify_batches WHERE created_at < p_now - INTERVAL '60 days';
  DELETE FROM line_todo_notify_slots   WHERE created_at < p_now - INTERVAL '60 days';

  -- 沒有綁好收件人的設定完全不評估（之後綁好，下一個時段才開始）
  FOR s IN
    SELECT st.* FROM line_todo_notify_settings st
     WHERE st.enabled
       AND EXISTS (SELECT 1 FROM line_todo_notify_recipients r WHERE r.setting_id = st.id AND r.active)
     ORDER BY st.id
  LOOP
    v_batch := NULL;

    -- 收單前的時段排前面：08:00 跟「收單前 2 小時」撞在一起時，08:00 那段就不會再列同一則
    FOR sl IN
      SELECT x.slot_key, x.kind, x.campaign_id, x.ord
        FROM (
          SELECT CASE WHEN g.close_at - p_now > INTERVAL '30 minutes' THEN 'pre2h' ELSE 'pre30m' END
                   || ':' || g.campaign_id || ':' || extract(epoch FROM g.close_at)::BIGINT AS slot_key,
                 CASE WHEN g.close_at - p_now > INTERVAL '30 minutes' THEN 'pre2h' ELSE 'pre30m' END AS kind,
                 g.campaign_id, 1 AS ord
            FROM (
              SELECT DISTINCT gc.id AS campaign_id, COALESCE(gc.customer_end_at, gc.end_at) AS close_at
                FROM line_note_communities lc
                JOIN line_note_posts p      ON p.community_id = lc.id
                JOIN group_buy_campaigns gc ON gc.id = p.campaign_id
               WHERE lc.tenant_id = s.tenant_id AND lc.store_id = s.store_id
                 AND gc.tenant_id = s.tenant_id AND gc.status = 'open'
                 AND COALESCE(gc.customer_end_at, gc.end_at) >  p_now
                 AND COALESCE(gc.customer_end_at, gc.end_at) <= p_now + INTERVAL '2 hours'
            ) g
          UNION ALL
          SELECT 'daily:' || to_char(d.slot_local, 'YYYY-MM-DD HH24:MI'), 'daily', NULL::BIGINT, 2
            FROM (SELECT date_trunc('day', v_local) + t::TIME AS slot_local
                    FROM unnest(s.daily_times) t) d
           -- 排程每 5 分鐘一次；給一小時的補跑空間（中間停擺也追得上），過了就算錯過
           WHERE p_now >= (d.slot_local AT TIME ZONE 'Asia/Taipei')
             AND p_now <  (d.slot_local AT TIME ZONE 'Asia/Taipei') + INTERVAL '60 minutes'
        ) x
       ORDER BY x.ord, x.slot_key
    LOOP
      -- 每個時段只評估一次（沒東西也記下來）
      INSERT INTO line_todo_notify_slots (setting_id, slot_key, kind, campaign_id)
      VALUES (s.id, sl.slot_key, sl.kind, sl.campaign_id)
      ON CONFLICT DO NOTHING;
      IF NOT FOUND THEN CONTINUE; END IF;

      FOR c IN
        SELECT cd.comment_id, cd.kind
          FROM public._line_todo_notify_candidates(s.id, p_now) cd
          LEFT JOIN line_note_comments cm ON cm.id = cd.comment_id
         WHERE (sl.campaign_id IS NULL OR cd.campaign_id = sl.campaign_id)
           -- 收單前 2 小時：還沒解決的全部再列；其他時段只列沒通知過的
           AND (sl.kind = 'pre2h' OR NOT public._line_todo_notify_was_notified(s.id, cd.comment_id))
         ORDER BY cd.close_at NULLS LAST, cd.campaign_id, cm.commented_at, cd.comment_id
      LOOP
        IF v_batch IS NULL THEN
          INSERT INTO line_todo_notify_batches (setting_id) VALUES (s.id) RETURNING id INTO v_batch;
          INSERT INTO line_todo_notify_deliveries (batch_id, recipient_id)
          SELECT v_batch, r.id FROM line_todo_notify_recipients r
           WHERE r.setting_id = s.id AND r.active;
          v_n := v_n + 1;
        END IF;
        INSERT INTO line_todo_notify_items (batch_id, setting_id, comment_id, slot_key, slot_kind, kind)
        VALUES (v_batch, s.id, c.comment_id, sl.slot_key, sl.kind, c.kind)
        ON CONFLICT (setting_id, comment_id, slot_key) DO NOTHING;
      END LOOP;
    END LOOP;
  END LOOP;

  RETURN v_n;
END;
$$;
REVOKE ALL ON FUNCTION public.line_todo_notify_prepare(TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 5. 雲端函式用：領要送的（claim）→ 送完回報（mark）
--    最多 3 次；第 n 次失敗後隔 10×n 分鐘再試；卡在 sending 超過 10 分鐘（函式中途掛掉）也重領，
--    重送沿用同一把 retry_key（LINE 端 X-Line-Retry-Key），不會重複送達。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.line_todo_notify_claim(p_now TIMESTAMPTZ DEFAULT NOW())
RETURNS TABLE (delivery_id BIGINT, retry_key UUID, line_user_id TEXT, admin_base_url TEXT, items JSONB)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- 收件人停用、或用完次數還卡著的 → 放棄
  UPDATE line_todo_notify_deliveries d
     SET status = 'gave_up', last_error = COALESCE(d.last_error, '') || '（收件人已停用）'
    FROM line_todo_notify_recipients r
   WHERE r.id = d.recipient_id AND NOT r.active
     AND d.status IN ('pending','failed','sending');
  UPDATE line_todo_notify_deliveries d
     SET status = 'gave_up', last_error = COALESCE(d.last_error, '送出中斷、不確定有沒有送到')
   WHERE d.status = 'sending' AND d.claimed_at < p_now - INTERVAL '10 minutes' AND d.attempts >= 3;

  RETURN QUERY
  WITH due AS (
    SELECT d.id
      FROM line_todo_notify_deliveries d
     WHERE d.attempts < 3
       AND (d.status = 'pending'
         OR (d.status = 'failed'  AND d.next_try_at <= p_now)
         OR (d.status = 'sending' AND d.claimed_at  <  p_now - INTERVAL '10 minutes'))
     ORDER BY d.id
     LIMIT 20
     FOR UPDATE SKIP LOCKED
  ), up AS (
    UPDATE line_todo_notify_deliveries d
       SET status = 'sending', attempts = d.attempts + 1, claimed_at = p_now
      FROM due
     WHERE d.id = due.id
    RETURNING d.id, d.retry_key, d.batch_id, d.recipient_id
  )
  SELECT up.id, up.retry_key, r.line_user_id, st.admin_base_url,
         COALESCE((
           SELECT jsonb_agg(jsonb_build_object(
                    'campaign_id',    g.id,
                    'campaign_name',  g.name,
                    'close_at',       COALESCE(g.customer_end_at, g.end_at),
                    'commenter_name', cm.commenter_name,
                    'text',           cm.text,
                    'kind',           i.kind,
                    'slot_kind',      i.slot_kind)
                  ORDER BY COALESCE(g.customer_end_at, g.end_at) NULLS LAST, g.id, cm.commented_at, cm.id)
             FROM line_todo_notify_items i
             JOIN line_note_comments cm ON cm.id = i.comment_id
             JOIN line_note_posts p     ON p.id = cm.post_id
             JOIN group_buy_campaigns g ON g.id = p.campaign_id
            WHERE i.batch_id = up.batch_id), '[]'::jsonb)
    FROM up
    JOIN line_todo_notify_recipients r ON r.id = up.recipient_id
    JOIN line_todo_notify_settings st  ON st.id = r.setting_id
   ORDER BY up.id;
END;
$$;
REVOKE ALL ON FUNCTION public.line_todo_notify_claim(TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.line_todo_notify_claim(TIMESTAMPTZ) TO service_role;

CREATE OR REPLACE FUNCTION public.line_todo_notify_mark(
  p_delivery_id BIGINT,
  p_ok          BOOLEAN,
  p_error       TEXT DEFAULT NULL,
  p_permanent   BOOLEAN DEFAULT FALSE     -- LINE 回 4xx（429 除外）：再打也不會好，直接放棄
)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE line_todo_notify_deliveries d
     SET status      = CASE WHEN p_ok THEN 'sent'
                            WHEN p_permanent OR d.attempts >= 3 THEN 'gave_up'
                            ELSE 'failed' END,
         sent_at     = CASE WHEN p_ok THEN NOW() ELSE d.sent_at END,
         next_try_at = CASE WHEN p_ok THEN NULL ELSE NOW() + d.attempts * INTERVAL '10 minutes' END,
         last_error  = CASE WHEN p_ok THEN NULL ELSE left(COALESCE(p_error, '未知錯誤'), 500) END
   WHERE d.id = p_delivery_id AND d.status = 'sending';
END;
$$;
REVOKE ALL ON FUNCTION public.line_todo_notify_mark(BIGINT, BOOLEAN, TEXT, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.line_todo_notify_mark(BIGINT, BOOLEAN, TEXT, BOOLEAN) TO service_role;


-- ----------------------------------------------------------------------------
-- 6. 綁定代碼
-- ----------------------------------------------------------------------------
-- 產一組代碼（XXXX-XXXX-XXXX，32 種字元 × 12 位 = 60 bits），回傳明碼一次，表裡只存雜湊。
-- 只在 SQL 視窗用（不給 service_role）。
CREATE OR REPLACE FUNCTION public.line_todo_notify_new_bind_code(
  p_setting_id BIGINT,
  p_valid      INTERVAL DEFAULT INTERVAL '7 days'
)
RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_abc   CONSTANT TEXT := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';   -- 拿掉 I O 0 1，免得看錯
  v_raw   BYTEA;
  v_code  TEXT := '';
  i       INT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM line_todo_notify_settings WHERE id = p_setting_id) THEN
    RAISE EXCEPTION '找不到設定 %', p_setting_id;
  END IF;
  -- gen_random_uuid() 用的是強亂數；版本／變體位元在第 6、8 個 byte，只取 0-5 與 10-15
  v_raw := substring(uuid_send(gen_random_uuid()) FROM 1 FOR 6)
        || substring(uuid_send(gen_random_uuid()) FROM 11 FOR 6);
  FOR i IN 0..11 LOOP
    v_code := v_code || substr(v_abc, (get_byte(v_raw, i) % 32) + 1, 1);
  END LOOP;
  INSERT INTO line_todo_notify_bind_codes (setting_id, code_hash, expires_at)
  VALUES (p_setting_id, sha256(convert_to(v_code, 'UTF8')), NOW() + p_valid);
  RETURN substr(v_code, 1, 4) || '-' || substr(v_code, 5, 4) || '-' || substr(v_code, 9, 4);
END;
$$;
REVOKE ALL ON FUNCTION public.line_todo_notify_new_bind_code(BIGINT, INTERVAL) FROM PUBLIC, anon, authenticated, service_role;

-- webhook 收到文字時呼叫：等於某組沒用過、沒過期的代碼 → 記下 userId、代碼作廢，回 TRUE。
-- 其他一律 FALSE，什麼都不記。
CREATE OR REPLACE FUNCTION public.line_todo_notify_bind(p_line_user_id TEXT, p_code TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_norm  TEXT := upper(regexp_replace(COALESCE(p_code, ''), '[\s\-－]', '', 'g'));
  v_row   line_todo_notify_bind_codes%ROWTYPE;
BEGIN
  IF COALESCE(p_line_user_id, '') !~ '^U[0-9a-f]{32}$' OR v_norm !~ '^[A-Z0-9]{12}$' THEN
    RETURN FALSE;
  END IF;
  SELECT * INTO v_row
    FROM line_todo_notify_bind_codes b
   WHERE b.code_hash = sha256(convert_to(v_norm, 'UTF8'))
     AND b.used_at IS NULL AND b.expires_at > NOW()
   FOR UPDATE;
  IF NOT FOUND THEN RETURN FALSE; END IF;

  UPDATE line_todo_notify_bind_codes
     SET used_at = NOW(), used_line_user_id = p_line_user_id
   WHERE id = v_row.id;
  INSERT INTO line_todo_notify_recipients (setting_id, line_user_id)
  VALUES (v_row.setting_id, p_line_user_id)
  ON CONFLICT (setting_id, line_user_id) DO UPDATE SET active = TRUE, bound_at = NOW();
  RETURN TRUE;
END;
$$;
REVOKE ALL ON FUNCTION public.line_todo_notify_bind(TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.line_todo_notify_bind(TEXT, TEXT) TO service_role;


-- ----------------------------------------------------------------------------
-- 7. 排程：每 5 分鐘排批次；有要送的才叫雲端函式（沿用 _line_note_tick / _market_ai_tick 的做法）
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._line_todo_notify_tick()
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_url    TEXT;
  v_secret TEXT;
BEGIN
  BEGIN
    PERFORM public.line_todo_notify_prepare(NOW());
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'line-todo-notify-tick: 排批次失敗：%', SQLERRM;
  END;

  IF NOT EXISTS (
    SELECT 1 FROM line_todo_notify_deliveries d
     WHERE d.status = 'pending'
        OR (d.status = 'failed'  AND d.next_try_at <= NOW())
        OR (d.status = 'sending' AND d.claimed_at  <  NOW() - INTERVAL '10 minutes'))
  THEN
    RETURN;
  END IF;

  SELECT replace(decrypted_secret, 'line-note-worker', 'line-todo-notify') INTO v_url
    FROM vault.decrypted_secrets WHERE name = 'line_note_worker_url' LIMIT 1;
  SELECT decrypted_secret INTO v_secret FROM vault.decrypted_secrets WHERE name = 'line_note_cron_secret' LIMIT 1;
  IF v_url IS NULL OR v_secret IS NULL OR v_url NOT LIKE '%line-todo-notify%' THEN
    RAISE NOTICE 'line-todo-notify-tick: vault 缺 line_note_worker_url / line_note_cron_secret，略過';
    RETURN;
  END IF;

  PERFORM net.http_post(
    url     := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-line-note-secret', v_secret),
    body    := '{"action":"tick"}'::jsonb,
    timeout_milliseconds := 60000
  );
END;
$$;
REVOKE ALL ON FUNCTION public._line_todo_notify_tick() FROM PUBLIC, anon, authenticated, service_role;

SELECT cron.unschedule('line-todo-notify-tick')
 WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'line-todo-notify-tick');
SELECT cron.schedule('line-todo-notify-tick', '*/5 * * * *', $cron$ SELECT public._line_todo_notify_tick(); $cron$);
