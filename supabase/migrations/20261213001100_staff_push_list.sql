-- 誰開了手機通知（Alex 12/13：「誰有下載開通知要在系統上可以看到」）。
-- 管理員層級（owner / admin / ''）看全租戶；其他人只看跟自己管的店有交集的人。
-- 一列一台裝置：人名、店、裝置種類、開啟時間、最後一次推成功的時間（mcp 函式送成功時更新 last_ok_at）。
-- 不回 endpoint / 金鑰。新函式，沒有改既有函式。
-- 回退：DROP FUNCTION public.rpc_staff_push_list();

CREATE OR REPLACE FUNCTION public.rpc_staff_push_list()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_me   jsonb := public._mcp_user_scope(auth.uid());
  v_all  boolean;
  v_mine bigint[];
  v_rows jsonb;
BEGIN
  IF v_me IS NULL THEN RETURN jsonb_build_object('allowed', false); END IF;
  v_all  := COALESCE(v_me ->> 'role', '') IN ('owner', 'admin', '');
  v_mine := ARRAY(SELECT jsonb_array_elements_text(v_me -> 'store_ids')::bigint);

  WITH s AS (
    SELECT p.*, public._mcp_user_scope(p.user_id) AS sc
      FROM staff_push_subscriptions p
     WHERE p.tenant_id = (v_me ->> 'tenant_id')::uuid
  ), x AS (
    SELECT s.*, ARRAY(SELECT jsonb_array_elements_text(s.sc -> 'store_ids')::bigint) AS st FROM s
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', x.id,
           'is_me', x.user_id = auth.uid(),
           'name', COALESCE(
              (SELECT COALESCE(u.raw_user_meta_data ->> 'display_name', u.raw_user_meta_data ->> 'name')
                 FROM auth.users u WHERE u.id = x.user_id),
              (SELECT g.agent_name FROM mcp_grants g
                WHERE g.user_id = x.user_id AND g.revoked_at IS NULL AND g.agent_name IS NOT NULL
                ORDER BY g.last_used_at DESC NULLS LAST LIMIT 1),
              '（未命名）'),
           'agent', (SELECT g.agent_name FROM mcp_grants g
                      WHERE g.user_id = x.user_id AND g.revoked_at IS NULL AND g.agent_name IS NOT NULL
                      ORDER BY g.last_used_at DESC NULLS LAST LIMIT 1),
           'store', CASE WHEN cardinality(x.st) = 1 THEN (SELECT name FROM stores WHERE id = x.st[1]) ELSE '總倉' END,
           'device', CASE WHEN x.user_agent ~ 'iPhone|iPad' THEN 'iPhone'
                          WHEN x.user_agent ~ 'Android' THEN 'Android'
                          WHEN x.user_agent ~ 'Macintosh' THEN 'Mac'
                          WHEN x.user_agent ~ 'Windows' THEN 'Windows'
                          ELSE '其他' END,
           'created_at', x.created_at,
           'last_ok_at', x.last_ok_at)
           ORDER BY x.created_at DESC), '[]'::jsonb)
    INTO v_rows
    FROM x
   WHERE v_all OR x.st && v_mine;

  RETURN jsonb_build_object('allowed', true, 'see_all', v_all, 'devices', v_rows);
END;
$$;
REVOKE ALL ON FUNCTION public.rpc_staff_push_list() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_staff_push_list() TO authenticated;
