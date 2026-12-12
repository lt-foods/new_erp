-- MCP「團購 ERP 助理」：LINE 訊息一律透過 ERP 用分店自己的 LINE 官方帳號發
--
-- 起因：12/12 19:42 平鎮店有一則 AI 寫的到貨通知直接發到客人 LINE，ERP 沒有任何紀錄
-- （AI 19:22 用 list_pending_pickups 撈清單，訊息是從 ERP 外面發的）。
-- Alex：發 LINE 也做成助理的工具，可以任意發送，但店家只能用自己那家店的 LINE 官方帳號。
--
-- 兩支工具共用這一對函式：
--   notify_pickup     到貨通知（kind='pickup'）：只發 ready / 部分取貨的單，12 小時內通知過、客人設「不通知」跳過，
--                     發成功回寫 last_notify_pickup_at / notify_pickup_count（同取貨頁「通知取貨」）。
--   send_line_message 任意訊息（kind='message'）：指定訂單號或會員編號，內容自訂。
-- 共同規則：
--   * 一次只用一家店（p_store_id，必須在自己可看的範圍內）的官方帳號發。
--   * 收件人必須是「這家店官方帳號」的好友（store_line_followers.store_id = 這家店 AND followed），
--     不退回 members.line_user_id —— 那是登入用的 provider ID，也不屬於任何一家店。
--   * 指定訂單號時，訂單的取貨店必須就是這家店。內部單（store_internal）一律跳過。
--   * 一次最多 30 位；先預覽、店長同意後才發（confirm 由 Edge Function 把關）。
--   * 每一則寫 line_push_logs（sent_by = 連線的主人），並記一筆 mcp_audit_log。
-- 憑證（store_line_oa_credentials）由 Edge Function 用 service role 讀，不經過這裡。
--
-- 這支取代同日先套上正式庫的 mcp_line_pickup_targets / mcp_line_pickup_record（以會員所屬分店的 OA 發，
-- 不符合「只能用自己店的 LINE@」），一併 DROP。
-- rollback：DROP FUNCTION public.mcp_line_targets(text, bigint, text, text[], text[], text),
--                         public.mcp_line_record(text, bigint, text, jsonb);

DROP FUNCTION IF EXISTS public.mcp_line_pickup_targets(text, text[], text, bigint);
DROP FUNCTION IF EXISTS public.mcp_line_pickup_record(text, jsonb);

CREATE OR REPLACE FUNCTION public.mcp_line_targets(p_token text, p_store_id bigint, p_kind text,
                                                   p_order_nos text[] DEFAULT NULL,
                                                   p_member_nos text[] DEFAULT NULL,
                                                   p_message text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx     jsonb := public._mcp_ctx(p_token);
  v_tenant  uuid;
  v_all     bigint[];
  v_store   bigint := p_store_id;
  v_sname   text;
  v_msg     text := NULLIF(btrim(COALESCE(p_message, '')), '');
  v_targets jsonb := '[]';
  v_skipped jsonb := '[]';
  v_seen    bigint[] := '{}';
  r         record;
  v_line    text;
  v_items   text;
  v_text    text;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_tenant := (v_ctx ->> 'tenant_id')::uuid;
  v_all    := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);

  IF v_store IS NULL THEN
    IF cardinality(v_all) = 1 THEN v_store := v_all[1];
    ELSE RETURN jsonb_build_object('error', 'store_required',
                                   'message', '要帶 store_id：用哪一家店的 LINE 官方帳號發（list_my_stores 查）。');
    END IF;
  END IF;
  IF NOT (v_store = ANY (v_all)) THEN
    RETURN jsonb_build_object('error', 'store_not_allowed', 'message', '只能用自己門市的 LINE 官方帳號發。');
  END IF;
  SELECT name INTO v_sname FROM stores WHERE id = v_store;

  IF p_kind NOT IN ('pickup','message') THEN
    RETURN jsonb_build_object('error', 'bad_arguments');
  END IF;
  IF COALESCE(cardinality(p_order_nos), 0) + COALESCE(cardinality(p_member_nos), 0) = 0
     OR COALESCE(cardinality(p_order_nos), 0) + COALESCE(cardinality(p_member_nos), 0) > 30 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '收件對象要 1～30 個（訂單號或會員編號）。');
  END IF;
  IF p_kind = 'pickup' AND COALESCE(cardinality(p_member_nos), 0) > 0 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '到貨通知只收訂單號；要發其他訊息用 send_line_message。');
  END IF;
  IF p_kind = 'message' AND v_msg IS NULL THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '需要 message（要發的內容）。');
  END IF;
  IF v_msg IS NOT NULL AND length(v_msg) > 2000 THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', 'message 最多 2000 字。');
  END IF;

  FOR r IN
    -- 訂單號
    SELECT 'order' AS src, q.no, co.id AS order_id, co.status, co.pickup_store_id, co.last_notify_pickup_at,
           co.nickname_snapshot AS nick, m.id AS member_id, m.name AS member_name, m.status AS m_status,
           m.no_notify_pickup, m.member_type
      FROM (SELECT DISTINCT btrim(x) AS no FROM unnest(COALESCE(p_order_nos, '{}')) x) q
      LEFT JOIN customer_orders co ON co.tenant_id = v_tenant AND co.order_no = q.no
      LEFT JOIN members m ON m.id = co.member_id
    UNION ALL
    -- 會員編號
    SELECT 'member', q.no, NULL, NULL, NULL, NULL,
           COALESCE(m.line_display_name, m.name), m.id, m.name, m.status, m.no_notify_pickup, m.member_type
      FROM (SELECT DISTINCT btrim(x) AS no FROM unnest(COALESCE(p_member_nos, '{}')) x) q
      LEFT JOIN members m ON m.tenant_id = v_tenant AND m.member_no = q.no
  LOOP
    IF r.member_id IS NULL OR (r.src = 'order' AND r.pickup_store_id IS DISTINCT FROM v_store) THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '找不到，或不是這家店的單');
      CONTINUE;
    ELSIF COALESCE(r.member_type, '') = 'store_internal' THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '內部單 / 內部帳號');
      CONTINUE;
    ELSIF COALESCE(r.m_status, '') IN ('merged','deleted') THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '會員已停用 / 合併');
      CONTINUE;
    END IF;

    IF p_kind = 'pickup' THEN
      IF r.status NOT IN ('ready','partially_completed') THEN
        v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '還沒到貨（狀態 ' || r.status || '）');
        CONTINUE;
      ELSIF COALESCE(r.no_notify_pickup, false) THEN
        v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '客人設了「不通知」');
        CONTINUE;
      ELSIF r.last_notify_pickup_at > now() - interval '12 hours' THEN
        v_skipped := v_skipped || jsonb_build_object('target', r.no,
                       'reason', '12 小時內已通知過（' || to_char(r.last_notify_pickup_at AT TIME ZONE 'Asia/Taipei', 'MM/DD HH24:MI') || '）');
        CONTINUE;
      END IF;
    ELSIF r.member_id = ANY (v_seen) THEN
      CONTINUE;  -- 任意訊息：同一位客人只發一次
    END IF;

    v_line := NULL;
    SELECT f.line_user_id INTO v_line FROM store_line_followers f
     WHERE f.tenant_id = v_tenant AND f.store_id = v_store AND f.member_id = r.member_id AND f.followed;
    IF v_line IS NULL THEN
      v_skipped := v_skipped || jsonb_build_object('target', r.no, 'reason', '客人沒有加「' || v_sname || '」的 LINE 官方帳號好友');
      CONTINUE;
    END IF;

    v_items := NULL;
    IF r.order_id IS NOT NULL THEN
      SELECT string_agg(_mcp_item_label(i.sku_id) || ' ×' || trim_scale(i.qty), '、' ORDER BY i.id) INTO v_items
        FROM customer_order_items i
       WHERE i.order_id = r.order_id AND i.status IN ('pending','reserved','ready');
    END IF;

    v_text := CASE
      WHEN v_msg IS NOT NULL THEN
        replace(replace(replace(v_msg, '{name}', COALESCE(r.nick, r.member_name, '')),
                        '{items}', COALESCE(v_items, '')), '{store}', COALESCE(v_sname, ''))
      ELSE '您好，您訂的 ' || COALESCE(v_items, '商品') || ' 已經到' || COALESCE(v_sname, '店') || '了，可以來取貨囉，謝謝您！'
    END;

    v_seen := v_seen || r.member_id;
    v_targets := v_targets || jsonb_build_object(
      'target', r.no, 'order_id', r.order_id, 'member_id', r.member_id, 'line_user_id', v_line,
      'customer', COALESCE(r.nick, r.member_name), 'text', v_text);
  END LOOP;

  RETURN jsonb_build_object('tenant_id', v_tenant, 'store_id', v_store, 'store', v_sname,
                            'targets', v_targets, 'skipped', v_skipped);
END;
$$;

-- p_results：[{order_id?, member_id, line_user_id, text, ok, error}]
CREATE OR REPLACE FUNCTION public.mcp_line_record(p_token text, p_store_id bigint, p_kind text, p_results jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx    jsonb := public._mcp_ctx(p_token);
  v_tenant uuid;
  v_user   uuid;
  v_all    bigint[];
  v_it     jsonb;
  v_member bigint;
  v_order  bigint;
  v_ok     boolean;
  v_n_ok   int := 0;
  v_n_bad  int := 0;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  v_tenant := (v_ctx ->> 'tenant_id')::uuid;
  v_user   := (v_ctx ->> 'user_id')::uuid;
  v_all    := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);
  IF NOT (p_store_id = ANY (v_all)) OR jsonb_typeof(p_results) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_results) > 30 THEN
    RETURN jsonb_build_object('error', 'bad_arguments');
  END IF;

  FOR v_it IN SELECT * FROM jsonb_array_elements(p_results) LOOP
    -- 只記這家店官方帳號的好友
    SELECT f.member_id INTO v_member FROM store_line_followers f
     WHERE f.tenant_id = v_tenant AND f.store_id = p_store_id
       AND f.member_id = (v_it ->> 'member_id')::bigint AND f.line_user_id = v_it ->> 'line_user_id';
    CONTINUE WHEN v_member IS NULL;
    v_ok := COALESCE((v_it ->> 'ok')::boolean, false);

    INSERT INTO line_push_logs (tenant_id, member_id, line_user_id, sent_by, text, status, error)
    VALUES (v_tenant, v_member, v_it ->> 'line_user_id', v_user, left(v_it ->> 'text', 5000),
            CASE WHEN v_ok THEN 'sent' ELSE 'failed' END, left(v_it ->> 'error', 2000));

    IF v_ok THEN
      v_n_ok := v_n_ok + 1;
      IF p_kind = 'pickup' AND (v_it ->> 'order_id') IS NOT NULL THEN
        UPDATE customer_orders
           SET last_notify_pickup_at = now(), notify_pickup_count = notify_pickup_count + 1,
               updated_by = v_user, updated_at = now()
         WHERE id = (v_it ->> 'order_id')::bigint AND tenant_id = v_tenant
           AND pickup_store_id = p_store_id AND member_id = v_member;
      END IF;
    ELSE
      v_n_bad := v_n_bad + 1;
    END IF;
  END LOOP;

  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok, error, ms)
  VALUES ((v_ctx ->> 'grant_id')::bigint, v_user,
          CASE p_kind WHEN 'pickup' THEN 'notify_pickup' ELSE 'send_line_message' END,
          jsonb_build_object('store_id', p_store_id, 'sent', v_n_ok, 'failed', v_n_bad,
                             'member_ids', (SELECT jsonb_agg(x -> 'member_id') FROM jsonb_array_elements(p_results) x)),
          v_n_bad = 0, CASE WHEN v_n_bad > 0 THEN 'some_failed' END, 0);

  RETURN jsonb_build_object('sent', v_n_ok, 'failed', v_n_bad);
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_line_targets(text, bigint, text, text[], text[], text),
  public.mcp_line_record(text, bigint, text, jsonb) FROM PUBLIC, authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_line_targets(text, bigint, text, text[], text[], text),
  public.mcp_line_record(text, bigint, text, jsonb) TO anon;
