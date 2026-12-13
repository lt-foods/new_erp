-- 20261213000100_agent_glb_avatar.sql
-- AI 辦公室：助理可以自己給一個 GLB 模型當人物。
--
-- 流程：Muse 呼叫 set_agent_profile 帶 model_url（或 model_base64）→ Edge Function 下載、檢查
-- （GLB 2.0 檔頭、≤ 15MB）→ 用 service role 存進 ai-office-avatars/<grant_id>/<sha256>.glb
-- → 只把「存放路徑」交給 mcp_set_agent_profile 寫進 agent_look.model_path。
-- 後台辦公室一律從我們自己的空間讀，不直接讀助理給的外部網址（不會把店長的瀏覽器導去別人網站）。
--
-- 0. mcp_grant_id(token)：Edge Function 用來決定資料夾
-- 1. bucket ai-office-avatars（公開讀；只有 service role 能寫，不開 authenticated 寫入 policy）
-- 2. mcp_set_agent_profile：基底 20261212000090，多收 model_path（格式寫死 <grant_id>/<64 hex>.glb，
--    且 grant_id 必須是自己）；沒帶 model_path → 保留原本的模型（只改名字顏色不會把模型弄丟）；
--    model_path = '' → 清掉、回到內建人物。
--
-- Rollback：DROP FUNCTION public.mcp_grant_id(text); 重跑 20261212000090 的 mcp_set_agent_profile；bucket 留著無害
--   （要刪：DELETE FROM storage.objects WHERE bucket_id='ai-office-avatars'; DELETE FROM storage.buckets WHERE id='ai-office-avatars';）

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('ai-office-avatars', 'ai-office-avatars', TRUE, 15728640, ARRAY['model/gltf-binary'])
ON CONFLICT (id) DO UPDATE SET
  public             = EXCLUDED.public,
  file_size_limit    = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Edge Function 要知道存到哪個資料夾（grant_id）；憑證無效回 NULL
CREATE OR REPLACE FUNCTION public.mcp_grant_id(p_token text)
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN (public._mcp_ctx(p_token) ->> 'grant_id')::bigint;
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_grant_id(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_grant_id(text) TO anon;

CREATE OR REPLACE FUNCTION public.mcp_set_agent_profile(p_token text, p_name text, p_look jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ctx   jsonb := public._mcp_ctx(p_token);
  v_name  text  := NULLIF(left(btrim(COALESCE(p_name, '')), 20), '');
  v_look  jsonb := '{}'::jsonb;
  v_grant bigint;
  v_old   jsonb;
  v_path  text;
  k       text;
BEGIN
  IF v_ctx IS NULL THEN RETURN jsonb_build_object('error', 'invalid_token'); END IF;
  IF v_name IS NULL THEN
    RETURN jsonb_build_object('error', 'bad_arguments', 'message', '需要 name（你的角色名稱）。');
  END IF;
  v_grant := (v_ctx ->> 'grant_id')::bigint;

  -- 只收認得的欄位、每個值截短，避免有人塞一大包進來
  IF jsonb_typeof(p_look) = 'object' THEN
    FOREACH k IN ARRAY ARRAY['shape','body_color','outfit_color','hat','hat_color','accessory',
                             'accessory_color','emoji','description'] LOOP
      IF jsonb_typeof(p_look -> k) = 'string' THEN
        v_look := v_look || jsonb_build_object(k, left(p_look ->> k, CASE WHEN k = 'description' THEN 120 ELSE 24 END));
      END IF;
    END LOOP;
  END IF;

  -- 自訂模型：只認 Edge Function 存好的路徑，而且只能是自己這把金鑰的資料夾
  SELECT agent_look INTO v_old FROM mcp_grants WHERE id = v_grant;
  IF jsonb_typeof(p_look) = 'object' AND p_look ? 'model_path' THEN
    v_path := COALESCE(p_look ->> 'model_path', '');
    IF v_path <> '' THEN
      IF v_path !~ ('^' || v_grant || '/[0-9a-f]{64}\.glb$') THEN
        RETURN jsonb_build_object('error', 'bad_arguments', 'message', '模型路徑不對。');
      END IF;
      v_look := v_look || jsonb_build_object('model_path', v_path);
    END IF;
  ELSIF v_old ? 'model_path' THEN
    v_look := v_look || jsonb_build_object('model_path', v_old ->> 'model_path');
  END IF;

  UPDATE mcp_grants
     SET agent_name = v_name, agent_look = v_look, agent_updated_at = now()
   WHERE id = v_grant;

  INSERT INTO mcp_audit_log (grant_id, user_id, tool, args, ok)
  VALUES (v_grant, (v_ctx ->> 'user_id')::uuid, 'set_agent_profile',
          jsonb_build_object('name', v_name) || v_look, true);

  RETURN jsonb_build_object('ok', true, 'name', v_name, 'look', v_look,
                            'note', CASE WHEN v_look ? 'model_path'
                                         THEN '已更新，後台「AI 辦公室」會用你給的 3D 模型和這個名字畫你。'
                                         ELSE '已更新，後台「AI 辦公室」會用這個名字和外型畫你。' END);
END;
$$;

REVOKE ALL ON FUNCTION public.mcp_set_agent_profile(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mcp_set_agent_profile(text, text, jsonb) TO anon;
