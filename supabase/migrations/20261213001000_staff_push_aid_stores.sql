-- 發互助可以只推給某幾家店（Alex 12/13：「也要可以針對某間店推送」）。
-- post_aid_surplus 多一個選填 notify_stores（店名陣列；「總倉」= 管多家店的帳號），沒帶 = 推給所有開了通知的人。
-- 店名比對同 mcp_post_team_message（名稱、名稱+店、去掉「店」、代號）。找不到的店名回傳在 unknown，不推那家。
--
-- 基底：_mcp_push_aid ← 20261213000900_staff_push_all_msgs.sql（舊的 2 參數版改成 3 參數，第三個有預設值）
-- 回退：DROP FUNCTION public._mcp_push_aid(text, jsonb, text[]), public._mcp_resolve_stores(uuid, text[]),
--       public._mcp_check_stores(text, text[]); 重跑 20261213000900 的 _mcp_push_aid。

CREATE OR REPLACE FUNCTION public._mcp_resolve_stores(p_tenant uuid, p_names text[])
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name text;
  v_n    int;
  v_id   bigint;
  v_ids  bigint[] := '{}';
  v_hq   boolean := false;
  v_unk  text[] := '{}';
  v_lab  text[] := '{}';
BEGIN
  FOREACH v_name IN ARRAY COALESCE(p_names, '{}') LOOP
    v_name := btrim(COALESCE(v_name, ''));
    CONTINUE WHEN v_name = '';
    IF v_name IN ('總倉', '總部', '倉庫') THEN
      v_hq := true; v_lab := v_lab || '總倉'::text;
      CONTINUE;
    END IF;
    SELECT count(*), min(s.id) INTO v_n, v_id
      FROM stores s
     WHERE s.tenant_id = p_tenant AND s.is_active
       AND (s.name = v_name OR s.name = v_name || '店' OR regexp_replace(s.name, '店$', '') = v_name OR s.code = v_name);
    IF v_n = 1 THEN
      v_ids := v_ids || v_id;
      v_lab := v_lab || (SELECT name FROM stores WHERE id = v_id);
    ELSE
      v_unk := v_unk || v_name;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('store_ids', to_jsonb(v_ids), 'hq', v_hq, 'labels', to_jsonb(v_lab), 'unknown', to_jsonb(v_unk),
    'stores', CASE WHEN cardinality(v_unk) > 0
                   THEN (SELECT COALESCE(jsonb_agg(s.name ORDER BY s.name), '[]'::jsonb) FROM stores s
                          WHERE s.tenant_id = p_tenant AND s.is_active) END);
END;
$$;

-- 預覽時先檢查店名（mcp 函式用 service key 叫）
CREATE OR REPLACE FUNCTION public._mcp_check_stores(p_token text, p_names text[])
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx jsonb := public._mcp_ctx(p_token);
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  RETURN public._mcp_resolve_stores((v_ctx ->> 'tenant_id')::uuid, p_names);
END;
$$;

DROP FUNCTION IF EXISTS public._mcp_push_aid(text, jsonb);
CREATE OR REPLACE FUNCTION public._mcp_push_aid(p_token text, p_posted jsonb, p_stores text[] DEFAULT NULL)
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
  v_res   jsonb;
  v_ids   bigint[];
  v_hq    boolean;
  v_all   boolean := COALESCE(cardinality(p_stores), 0) = 0;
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

  IF NOT v_all THEN
    v_res := public._mcp_resolve_stores(v_from.tenant_id, p_stores);
    v_ids := ARRAY(SELECT jsonb_array_elements_text(v_res -> 'store_ids')::bigint);
    v_hq  := (v_res ->> 'hq')::boolean;
  END IF;

  WITH u AS (
    SELECT DISTINCT p.user_id,
           ARRAY(SELECT jsonb_array_elements_text(public._mcp_user_scope(p.user_id) -> 'store_ids')::bigint) AS st
      FROM staff_push_subscriptions p
     WHERE p.tenant_id = v_from.tenant_id AND p.user_id <> v_from.user_id
  ), r AS (
    SELECT u.user_id FROM u
     WHERE v_all
        OR (cardinality(u.st) = 1 AND u.st[1] = ANY (v_ids))
        OR (v_hq AND cardinality(u.st) > 1)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', p.id, 'endpoint', p.endpoint, 'p256dh', p.p256dh, 'auth', p.auth)), '[]'::jsonb)
    INTO v_subs
    FROM staff_push_subscriptions p JOIN r ON r.user_id = p.user_id
   WHERE p.tenant_id = v_from.tenant_id;

  RETURN jsonb_build_object(
    'title', '🤝 ' || v_who || ' 發了互助',
    'body',  v_items,
    'tag',   'aid-' || v_from.id || '-' || extract(epoch FROM now())::bigint,
    'path',  'inventory/mutual-aid/',
    'to',      CASE WHEN v_all THEN NULL ELSE v_res -> 'labels' END,
    'unknown', CASE WHEN v_all THEN NULL ELSE v_res -> 'unknown' END,
    'subs',  v_subs);
END;
$$;

REVOKE ALL ON FUNCTION public._mcp_resolve_stores(uuid, text[]), public._mcp_check_stores(text, text[]),
                       public._mcp_push_aid(text, jsonb, text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._mcp_check_stores(text, text[]), public._mcp_push_aid(text, jsonb, text[]) TO service_role;
