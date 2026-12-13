-- MCP「團購 ERP 助理」：寫入動作的三道關（Alex 2026-12-12：照 alphalab「Agent-Native 共用 Action」教學做）
--
-- 教學的三道關對到這裡：
--   1. schema：Edge Function 用工具自己的 inputSchema 檢查參數（supabase/functions/mcp/validate.ts），
--      不合格一行 SQL 都不跑；被擋的也要留紀錄 → mcp_audit_reject。
--   2. 授權：本來就在 DB（_mcp_ctx / _mcp_user_scope 決定看得到哪些店）。補的是「被拒也要記」：
--      mcp_call 的 store_not_allowed 是提早 RETURN、沒寫 audit；mcp_line_targets 的錯誤也沒寫 →
--      Edge Function 收到這類錯誤時呼叫 mcp_audit_reject。
--   3. 冪等＋交易：會寫入的三支工具（post_aid_surplus / notify_pickup / send_line_message）
--      帶 request_id（沒帶就用參數雜湊），同一件事重送只做一次：
--        - post_aid_surplus 改走 mcp_post_aid：收據列和發文在「同一個交易」裡，
--          並發的同一個 request_id 由唯一鍵決定誰贏，輸的那個讀回贏家的結果。
--          同時補上「先預覽、店長同意才發」（confirm），預覽是真的跑一次再整段回滾，
--          所以預覽結果跟真的發會一模一樣。
--        - LINE 兩支：發送在 DB 外（打 LINE API），用 mcp_receipt_claim / mcp_receipt_finish
--          佔位；每一則推播另外帶 X-Line-Retry-Key（由 request_id＋會員算出），
--          就算佔位過期被重跑，LINE 那邊也只會送一次。
--   紀錄：mcp_audit_log 加 surface（目前都是 'mcp'）與 request_id；收據表 mcp_action_receipts。
--
-- 沒動：mcp_call / _mcp_call_ext / _aid_post_surplus / mcp_line_targets / mcp_line_record 本體
--   （mcp_call 裡的 post_aid_surplus 分支留著，Edge Function 不再走它）。
-- rollback：DROP FUNCTION public.mcp_post_aid(text, jsonb, text, int, boolean),
--   public.mcp_receipt_claim(text, text, text, int, int), public.mcp_receipt_finish(text, text, text, jsonb),
--   public.mcp_audit_reject(text, text, jsonb, text, text); DROP TABLE public.mcp_action_receipts;
--   ALTER TABLE public.mcp_audit_log DROP COLUMN surface, DROP COLUMN request_id;
--   Edge Function 部署回 v15。

ALTER TABLE public.mcp_audit_log
  ADD COLUMN IF NOT EXISTS surface    text NOT NULL DEFAULT 'mcp',
  ADD COLUMN IF NOT EXISTS request_id text;

CREATE TABLE IF NOT EXISTS public.mcp_action_receipts (
  id          bigserial PRIMARY KEY,
  grant_id    bigint NOT NULL,
  tool        text   NOT NULL,
  request_key text   NOT NULL,
  state       text   NOT NULL CHECK (state IN ('running', 'done')),
  result      jsonb,
  -- 「過期後真的再做一次」才 +1；佔位逾時被接手不加（同一次動作，LINE Retry-Key 要一樣）
  generation  int    NOT NULL DEFAULT 1,
  created_at  timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  UNIQUE (grant_id, tool, request_key)
);
CREATE INDEX IF NOT EXISTS idx_mcp_action_receipts_time ON public.mcp_action_receipts (created_at);
ALTER TABLE public.mcp_action_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mcp_action_receipts FROM anon, authenticated;

-- ---------------------------------------------------------------- 被擋也要記 --
CREATE OR REPLACE FUNCTION public.mcp_audit_reject(p_token text, p_tool text, p_args jsonb, p_error text,
                                                   p_request_id text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx jsonb := public._mcp_ctx(p_token);
BEGIN
  IF v_ctx IS NULL THEN RETURN; END IF; -- 憑證不對的連 grant 都沒有，記不了也不用記
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms, request_id)
  VALUES ((v_ctx ->> 'grant_id')::bigint, (v_ctx ->> 'user_id')::uuid, left(p_tool, 60),
          -- 參數可能很大或亂填，只留前 4KB
          CASE WHEN length(COALESCE(p_args, '{}'::jsonb)::text) > 4000
               THEN jsonb_build_object('truncated', left(p_args::text, 4000)) ELSE p_args END,
          false, left(COALESCE(p_error, 'rejected'), 200), 0, left(p_request_id, 100));
END;
$$;

-- ------------------------------------------------------- 收據：佔位 / 完成 --
-- 回 {claimed:true, grant_id, generation} = 這次由你做；{claimed:false, result} = 做過了，直接回上次的結果；
-- {claimed:false, in_progress:true} = 同一件事正在做（另一個請求），不要重做。
-- p_ttl_seconds：做完的收據多久內算「同一件事」（明確給 request_id 的 24h；參數雜湊的 10 分鐘，
--   過了就當成店長真的要再發一次）。
-- p_stale_seconds：佔位多久沒完成就當成上一個請求死掉了，可以接手（LINE 那邊有 Retry-Key 兜底）。
CREATE OR REPLACE FUNCTION public.mcp_receipt_claim(p_token text, p_tool text, p_key text,
                                                    p_ttl_seconds int, p_stale_seconds int DEFAULT 120)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx   jsonb := public._mcp_ctx(p_token);
  v_grant bigint;
  v_row   mcp_action_receipts%ROWTYPE;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  IF COALESCE(p_key, '') = '' OR length(p_key) > 200 THEN RETURN jsonb_build_object('error', 'bad_arguments'); END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;

  INSERT INTO mcp_action_receipts (grant_id, tool, request_key, state)
  VALUES (v_grant, left(p_tool, 60), p_key, 'running')
  ON CONFLICT (grant_id, tool, request_key) DO NOTHING;
  IF FOUND THEN RETURN jsonb_build_object('claimed', true, 'grant_id', v_grant, 'generation', 1); END IF;

  SELECT * INTO v_row FROM mcp_action_receipts
   WHERE grant_id = v_grant AND tool = left(p_tool, 60) AND request_key = p_key FOR UPDATE;

  IF v_row.state = 'done' AND v_row.finished_at < now() - make_interval(secs => p_ttl_seconds) THEN
    UPDATE mcp_action_receipts SET state = 'running', result = NULL, created_at = now(), finished_at = NULL,
                                   generation = generation + 1
     WHERE id = v_row.id;
    RETURN jsonb_build_object('claimed', true, 'grant_id', v_grant, 'generation', v_row.generation + 1);
  END IF;
  IF v_row.state = 'running' AND v_row.created_at < now() - make_interval(secs => p_stale_seconds) THEN
    UPDATE mcp_action_receipts SET created_at = now() WHERE id = v_row.id;
    RETURN jsonb_build_object('claimed', true, 'reclaimed', true, 'grant_id', v_grant, 'generation', v_row.generation);
  END IF;
  IF v_row.state = 'running' THEN
    RETURN jsonb_build_object('claimed', false, 'in_progress', true);
  END IF;
  RETURN jsonb_build_object('claimed', false, 'result', v_row.result, 'done_at', v_row.finished_at);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_receipt_finish(p_token text, p_tool text, p_key text, p_result jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx jsonb := public._mcp_ctx(p_token);
BEGIN
  IF v_ctx IS NULL THEN RETURN; END IF;
  UPDATE mcp_action_receipts SET state = 'done', result = p_result, finished_at = now()
   WHERE grant_id = (v_ctx ->> 'grant_id')::bigint AND tool = left(p_tool, 60) AND request_key = p_key;
END;
$$;

-- ------------------------------------------------- 多派發互助：預覽＋冪等 --
CREATE OR REPLACE FUNCTION public.mcp_post_aid(p_token text, p_args jsonb, p_request_key text,
                                               p_ttl_seconds int, p_confirm boolean)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx    jsonb := public._mcp_ctx(p_token);
  v_t0     timestamptz := clock_timestamp();
  v_args   jsonb := COALESCE(p_args, '{}'::jsonb);
  v_grant  bigint;
  v_user   uuid;
  v_all    bigint[];
  v_store  bigint;
  v_res    jsonb;
  v_row    mcp_action_receipts%ROWTYPE;
  v_reqid  text := NULLIF(v_args ->> 'request_id', '');
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;
  v_user  := (v_ctx ->> 'user_id')::uuid;
  v_all   := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);

  BEGIN
    v_store := (v_args ->> 'store_id')::bigint;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    v_store := NULL;
  END;
  IF v_store IS NULL OR NOT (v_store = ANY (v_all)) THEN
    v_res := jsonb_build_object('error', 'store_not_allowed',
                                'message', '這個帳號不能發這家店的互助，請先用 list_my_stores 查可用的 store_id。');
  ELSIF NOT p_confirm THEN
    -- 預覽：真的跑一次，再用例外把整段回滾（本地變數不會被回滾，結果還在）
    BEGIN
      v_res := public._aid_post_surplus(v_user, v_store, v_args -> 'items',
                                        COALESCE(NULLIF(v_args ->> 'expires_days', '')::int, 3), 'ai',
                                        NULLIF(v_args ->> 'date', '')::date);
      RAISE EXCEPTION USING ERRCODE = 'MCPPV';
    EXCEPTION WHEN SQLSTATE 'MCPPV' THEN NULL;
    END;
    IF NOT (v_res ? 'error') THEN
      v_res := jsonb_build_object(
        'preview', true,
        'will_post', COALESCE((SELECT jsonb_agg(x - 'board_id') FROM jsonb_array_elements(v_res -> 'posted') x), '[]'),
        'skipped', v_res -> 'skipped',
        'expires_at', v_res -> 'expires_at',
        'note', CASE WHEN jsonb_array_length(v_res -> 'posted') > 0
                     THEN '還沒發。把 will_post 的品項與數量給店長看，店長明確同意後，用同樣的參數（含同一個 request_id）加 confirm: true 再呼叫一次。'
                     ELSE '沒有可以發的品項（看 skipped 的原因）。' END);
    END IF;
    RETURN v_res; -- 預覽不寫紀錄（跟 LINE 的預覽一致）
  ELSE
    -- 收據列與發文同一個交易：並發的同一個 key，後到的會等先到的交易結束，再撞唯一鍵讀回結果
    INSERT INTO mcp_action_receipts (grant_id, tool, request_key, state)
    VALUES (v_grant, 'post_aid_surplus', p_request_key, 'running')
    ON CONFLICT (grant_id, tool, request_key) DO NOTHING;
    IF NOT FOUND THEN
      SELECT * INTO v_row FROM mcp_action_receipts
       WHERE grant_id = v_grant AND tool = 'post_aid_surplus' AND request_key = p_request_key FOR UPDATE;
      IF v_row.state = 'done' AND v_row.finished_at >= now() - make_interval(secs => p_ttl_seconds) THEN
        RETURN COALESCE(v_row.result, '{}'::jsonb) || jsonb_build_object(
          'duplicate', true,
          'note', '這個 request_id 已經發過了（' || to_char(v_row.finished_at AT TIME ZONE 'Asia/Taipei', 'HH24:MI') ||
                  '），這次沒有重發。要再發一批請用新的 request_id。');
      END IF;
      UPDATE mcp_action_receipts SET state = 'running', result = NULL, created_at = now(), finished_at = NULL
       WHERE id = v_row.id;
    END IF;

    v_res := public._aid_post_surplus(v_user, v_store, v_args -> 'items',
                                      COALESCE(NULLIF(v_args ->> 'expires_days', '')::int, 3), 'ai',
                                      NULLIF(v_args ->> 'date', '')::date);
    IF v_res ? 'error' THEN
      -- 沒發成：收據不留，讓店長改完參數可以用同一個 request_id 再試
      DELETE FROM mcp_action_receipts
       WHERE grant_id = v_grant AND tool = 'post_aid_surplus' AND request_key = p_request_key;
    ELSE
      UPDATE mcp_action_receipts SET state = 'done', result = v_res, finished_at = now()
       WHERE grant_id = v_grant AND tool = 'post_aid_surplus' AND request_key = p_request_key;
    END IF;
  END IF;

  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms, request_id)
  VALUES (v_grant, v_user, 'post_aid_surplus', v_args - 'confirm', NOT (v_res ? 'error'), v_res ->> 'error',
          (extract(epoch FROM clock_timestamp() - v_t0) * 1000)::int, left(COALESCE(v_reqid, p_request_key), 100));
  RETURN v_res;
EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow
               OR numeric_value_out_of_range THEN
  -- 整段（含收據與已發的貼文）回滾，只記一筆失敗
  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms, request_id)
  VALUES (v_grant, v_user, 'post_aid_surplus', v_args - 'confirm', false, 'bad_arguments',
          (extract(epoch FROM clock_timestamp() - v_t0) * 1000)::int, left(COALESCE(v_reqid, p_request_key), 100));
  RETURN jsonb_build_object('error', 'bad_arguments', 'message', SQLERRM);
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_audit_reject(text, text, jsonb, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_receipt_claim(text, text, text, int, int) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_receipt_finish(text, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mcp_post_aid(text, jsonb, text, int, boolean) FROM PUBLIC;
-- 跟其他 mcp_* 一樣：Edge Function 用 anon key 呼叫，憑證在參數裡驗
GRANT EXECUTE ON FUNCTION public.mcp_audit_reject(text, text, jsonb, text, text) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_receipt_claim(text, text, text, int, int) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_receipt_finish(text, text, text, jsonb) TO anon;
GRANT EXECUTE ON FUNCTION public.mcp_post_aid(text, jsonb, text, int, boolean) TO anon;
