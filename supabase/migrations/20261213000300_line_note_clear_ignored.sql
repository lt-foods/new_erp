-- 記事本留言「忽略」分頁一鍵清空（蓁晴 2026-12-13：忽略累積 9,763 則）。
--
-- 只「藏起來」（cleared_at），不 DELETE：
--   line-note-worker 讀留言是 upsert(on_conflict=post_id,line_comment_id, ignore-duplicates)，
--   列被刪掉、貼文再被讀一次，那則留言會以 pending 重新進來 → 自動加單，等於重下一次單。
-- 清掉的只有 status IN ('ignored','resolved')（＝「忽略」分頁的母體），status 不動，
-- 所以 worker 對 resolved 的按笑臉照常進行。
-- SECURITY INVOKER：走 line_note_comments 既有的 UPDATE RLS（分店只清得到自己看得到的貼文）。
-- 新物件，無基底版本；rollback：DROP FUNCTION + ALTER TABLE ... DROP COLUMN cleared_at。

ALTER TABLE public.line_note_comments ADD COLUMN IF NOT EXISTS cleared_at TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION public.rpc_line_note_clear_ignored(p_community_id BIGINT DEFAULT NULL)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_n INTEGER;
BEGIN
  UPDATE public.line_note_comments c
     SET cleared_at = NOW()
   WHERE c.status IN ('ignored', 'resolved')
     AND c.cleared_at IS NULL
     AND c.tenant_id = (auth.jwt() ->> 'tenant_id')::uuid
     AND (p_community_id IS NULL OR EXISTS (
           SELECT 1 FROM public.line_note_posts p
            WHERE p.id = c.post_id AND p.community_id = p_community_id));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_line_note_clear_ignored(BIGINT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_line_note_clear_ignored(BIGINT) TO authenticated;
