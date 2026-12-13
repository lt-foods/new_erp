-- 推播範圍放大（Alex 12/13：「任何訊息都可以推播，發互助也要推播給所有人」）：
--   指定留言 → 收件人（同 20261213000800）
--   公告（沒指定對象的留言）→ 看得到這則公告的人：權限範圍跟發的人有交集的帳號（同店＋總倉／管理員）
--   發互助（post_aid_surplus 真的發出去）→ 同租戶所有開了通知的帳號
-- 發的人自己都不推。
--
-- 基底：_mcp_push_targets ← 20261213000800_staff_web_push.sql
-- 回退：重跑 20261213000800 的 _mcp_push_targets；DROP FUNCTION public._mcp_push_aid(text, jsonb);

CREATE OR REPLACE FUNCTION public._mcp_push_targets(p_msg_id bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_a      mcp_audit_log%ROWTYPE;
  v_from   mcp_grants%ROWTYPE;
  v_direct boolean;
  v_to_g   bigint;
  v_to_s   bigint;
  v_to_u   uuid;
  v_fst    bigint[];
  v_who    text;
  v_subs   jsonb;
BEGIN
  SELECT * INTO v_a FROM mcp_audit_log WHERE id = p_msg_id AND tool = 'post_team_message' AND ok;
  IF NOT FOUND THEN RETURN jsonb_build_object('subs', '[]'::jsonb); END IF;
  SELECT * INTO v_from FROM mcp_grants WHERE id = v_a.grant_id;
  v_direct := v_a.args ? 'to_label';
  v_to_g := (v_a.args ->> 'to_grant_id')::bigint;
  v_to_s := (v_a.args ->> 'to_store_id')::bigint;
  IF v_to_g IS NOT NULL THEN
    SELECT user_id INTO v_to_u FROM mcp_grants WHERE id = v_to_g AND tenant_id = v_from.tenant_id;
  END IF;

  v_fst := ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(v_from.user_id) -> 'store_ids')::bigint);
  v_who := COALESCE(v_from.agent_name, v_from.label, '助理') ||
           CASE WHEN cardinality(v_fst) = 1 THEN '（' || COALESCE((SELECT s.name FROM stores s WHERE s.id = v_fst[1]), '') || '）'
                ELSE '（總倉）' END;

  WITH u AS (
    SELECT DISTINCT p.user_id,
           ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(p.user_id) -> 'store_ids')::bigint) AS st
      FROM staff_push_subscriptions p
     WHERE p.tenant_id = v_from.tenant_id AND p.user_id <> v_from.user_id
  ), r AS (
    SELECT u.user_id FROM u
     WHERE (v_direct AND v_to_u IS NOT NULL AND u.user_id = v_to_u)
        OR (v_direct AND v_to_g IS NULL AND v_to_s > 0 AND cardinality(u.st) = 1 AND u.st[1] = v_to_s)
        OR (v_direct AND v_to_g IS NULL AND v_to_s = 0 AND cardinality(u.st) > 1)
        OR (NOT v_direct AND u.st && v_fst)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', p.id, 'endpoint', p.endpoint, 'p256dh', p.p256dh, 'auth', p.auth)), '[]'::jsonb)
    INTO v_subs
    FROM staff_push_subscriptions p JOIN r ON r.user_id = p.user_id
   WHERE p.tenant_id = v_from.tenant_id;

  RETURN jsonb_build_object(
    'title', CASE WHEN v_direct THEN '💬 ' || v_who || ' 留言給' || (v_a.args ->> 'to_label')
                  ELSE '📢 ' || v_who || ' 公告' END,
    'body',  v_a.args ->> 'text',
    'tag',   'team-msg-' || p_msg_id,
    'path',  'ai-office/',
    'subs',  v_subs);
END;
$$;

-- 發互助成功後由 mcp 函式（service key）呼叫：p_posted = mcp_post_aid 回的 posted（品名、數量）
CREATE OR REPLACE FUNCTION public._mcp_push_aid(p_token text, p_posted jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx   jsonb := public._mcp_ctx(p_token);
  v_from  mcp_grants%ROWTYPE;
  v_fst   bigint[];
  v_who   text;
  v_items text;
  v_n     int;
  v_subs  jsonb;
BEGIN
  IF v_ctx IS NULL OR jsonb_typeof(p_posted) <> 'array' OR jsonb_array_length(p_posted) = 0 THEN
    RETURN jsonb_build_object('subs', '[]'::jsonb);
  END IF;
  SELECT * INTO v_from FROM mcp_grants WHERE id = (v_ctx ->> 'grant_id')::bigint;
  v_fst := ARRAY(SELECT jsonb_array_elements_text(v_ctx -> 'store_ids')::bigint);
  v_who := COALESCE(v_from.agent_name, v_from.label, '助理') ||
           CASE WHEN cardinality(v_fst) = 1 THEN '（' || COALESCE((SELECT s.name FROM stores s WHERE s.id = v_fst[1]), '') || '）'
                ELSE '（總倉）' END;
  v_n := jsonb_array_length(p_posted);
  SELECT string_agg(left(COALESCE(x ->> 'item', '商品'), 30) || ' ×' || COALESCE(x ->> 'qty', '?'), '、')
    INTO v_items FROM (SELECT x FROM jsonb_array_elements(p_posted) x LIMIT 5) t;
  IF v_n > 5 THEN v_items := v_items || ' 等 ' || v_n || ' 項'; END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', p.id, 'endpoint', p.endpoint, 'p256dh', p.p256dh, 'auth', p.auth)), '[]'::jsonb)
    INTO v_subs
    FROM staff_push_subscriptions p
   WHERE p.tenant_id = v_from.tenant_id AND p.user_id <> v_from.user_id;

  RETURN jsonb_build_object(
    'title', '🤝 ' || v_who || ' 發了互助',
    'body',  v_items,
    'tag',   'aid-' || v_from.id || '-' || extract(epoch FROM now())::bigint,
    'path',  'inventory/mutual-aid/',
    'subs',  v_subs);
END;
$$;
REVOKE ALL ON FUNCTION public._mcp_push_aid(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._mcp_push_aid(text, jsonb) TO service_role;
