-- 20261213000200_agent_model_upload.sql
-- AI 辦公室：店長可以在後台「AI 助理連接」自己上傳助理的 GLB 人物模型。
--
-- 為什麼：20261213000100 讓助理用 set_agent_profile 帶 model_url / model_base64，但 Muse 手上的檔案
-- 常常沒有公開網址、也帶不動 base64（2026-12-13 Alex 的 Muse 就是這樣回「GLB 傳不過去」）。
--
-- 1. storage policy：authenticated 可以往 ai-office-avatars/<grant_id>/<sha256>.glb 上傳，
--    grant 必須是自己的、沒撤銷（bucket 本身已限 15MB、model/gltf-binary）。只開 INSERT，不開改／刪。
-- 2. mcp_set_agent_model(grant_id, path)：檢查 grant 是自己的、路徑格式、檔案真的在 → 寫 agent_look.model_path；
--    path = '' → 清掉（改回內建人物）。
-- 3. mcp_my_connections：基底 20261212000000，多回 agent_name、has_model。
--
-- Rollback：DROP POLICY ai_office_avatars_insert_own ON storage.objects;
--   DROP FUNCTION public.mcp_set_agent_model(bigint, text), public._mcp_owns_grant(bigint);
--   重跑 20261212000000 的 mcp_my_connections。

-- policy 以 authenticated 身分執行、讀不到 mcp_grants → 用 definer 小函式問「這個 grant 是不是我的」
CREATE OR REPLACE FUNCTION public._mcp_owns_grant(p_grant_id bigint)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (SELECT 1 FROM mcp_grants g
                  WHERE g.id = p_grant_id AND g.user_id = auth.uid() AND g.revoked_at IS NULL)
$$;
REVOKE ALL ON FUNCTION public._mcp_owns_grant(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public._mcp_owns_grant(bigint) TO authenticated;

DROP POLICY IF EXISTS ai_office_avatars_insert_own ON storage.objects;
CREATE POLICY ai_office_avatars_insert_own
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'ai-office-avatars'
    AND name ~ '^[0-9]+/[0-9a-f]{64}\.glb$'
    AND public._mcp_owns_grant(split_part(name, '/', 1)::bigint)
  );

CREATE OR REPLACE FUNCTION public.mcp_set_agent_model(p_grant_id bigint, p_path text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_path text := COALESCE(btrim(p_path), '');
BEGIN
  PERFORM 1 FROM mcp_grants WHERE id = p_grant_id AND user_id = auth.uid() AND revoked_at IS NULL;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'not_found'); END IF;

  IF v_path = '' THEN
    UPDATE mcp_grants SET agent_look = COALESCE(agent_look, '{}'::jsonb) - 'model_path', agent_updated_at = now()
     WHERE id = p_grant_id;
    RETURN jsonb_build_object('ok', true);
  END IF;

  IF v_path !~ ('^' || p_grant_id || '/[0-9a-f]{64}\.glb$') THEN
    RETURN jsonb_build_object('error', 'bad_path');
  END IF;
  PERFORM 1 FROM storage.objects WHERE bucket_id = 'ai-office-avatars' AND name = v_path;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'not_uploaded'); END IF;

  UPDATE mcp_grants
     SET agent_look = COALESCE(agent_look, '{}'::jsonb) || jsonb_build_object('model_path', v_path),
         agent_updated_at = now()
   WHERE id = p_grant_id;
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.mcp_my_connections()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'allowed', _mcp_user_scope(auth.uid()) IS NOT NULL,
    'stores', COALESCE((SELECT jsonb_agg(s.name ORDER BY s.name) FROM stores s
                         WHERE s.id IN (SELECT jsonb_array_elements_text(_mcp_user_scope(auth.uid()) -> 'store_ids')::bigint)), '[]'),
    'connections', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', g.id, 'kind', g.kind, 'label', g.label, 'key_hint', g.key_hint,
                                          'created_at', g.created_at, 'last_used_at', g.last_used_at,
                                          'agent_name', g.agent_name,
                                          'has_model', COALESCE(g.agent_look ? 'model_path', false))
                       ORDER BY g.created_at DESC)
        FROM mcp_grants g WHERE g.user_id = auth.uid() AND g.revoked_at IS NULL), '[]'));
$$;

REVOKE ALL ON FUNCTION public.mcp_set_agent_model(bigint, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_set_agent_model(bigint, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mcp_my_connections() TO authenticated;
