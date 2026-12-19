-- 本機臨時庫用的「替身」：只建 20261219000100 會碰到的既有表／欄位，以及
-- Supabase 平台的 auth.jwt()、pg_cron、pg_net、vault（本機沒有，做最小替身）。
-- ⚠ 這不是正式庫的完整結構；既有函式 _line_note_comment_is_todo、_line_note_find_member
--   由 extract-existing.mjs 從 migration 原檔逐字抽出來，不在這裡手抄。

-- Supabase 的三個角色，以及「新表／新函式預設開給 anon、authenticated」的預設權限
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END $$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES    TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;

CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.jwt() TO anon, authenticated, service_role;

-- pg_cron 替身
CREATE SCHEMA IF NOT EXISTS cron;
CREATE TABLE IF NOT EXISTS cron.job (jobid BIGSERIAL PRIMARY KEY, jobname TEXT UNIQUE, schedule TEXT, command TEXT, active BOOLEAN DEFAULT TRUE);
CREATE TABLE IF NOT EXISTS cron.job_run_details (jobid BIGINT, start_time TIMESTAMPTZ, status TEXT, return_message TEXT);
CREATE OR REPLACE FUNCTION cron.schedule(p_name TEXT, p_schedule TEXT, p_command TEXT) RETURNS BIGINT
LANGUAGE sql AS $$
  INSERT INTO cron.job (jobname, schedule, command) VALUES (p_name, p_schedule, p_command)
  ON CONFLICT (jobname) DO UPDATE SET schedule = EXCLUDED.schedule, command = EXCLUDED.command
  RETURNING jobid $$;
CREATE OR REPLACE FUNCTION cron.unschedule(p_name TEXT) RETURNS BOOLEAN
LANGUAGE plpgsql AS $$ BEGIN
  DELETE FROM cron.job WHERE jobname = p_name;
  IF NOT FOUND THEN RAISE EXCEPTION 'could not find valid entry for job %', p_name; END IF;
  RETURN TRUE; END $$;

-- pg_net 替身：把呼叫記下來
CREATE SCHEMA IF NOT EXISTS net;
CREATE TABLE IF NOT EXISTS net.calls (id BIGSERIAL PRIMARY KEY, url TEXT, headers JSONB, body JSONB, at TIMESTAMPTZ DEFAULT clock_timestamp());
CREATE OR REPLACE FUNCTION net.http_post(url TEXT, body JSONB DEFAULT '{}'::jsonb, params JSONB DEFAULT '{}'::jsonb,
                                         headers JSONB DEFAULT '{}'::jsonb, timeout_milliseconds INT DEFAULT 5000)
RETURNS BIGINT LANGUAGE sql AS $$
  INSERT INTO net.calls (url, headers, body) VALUES (url, headers, body) RETURNING id $$;

-- vault 替身
CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets (name TEXT PRIMARY KEY, decrypted_secret TEXT);

-- ── 既有表（只留會用到的欄位） ──
CREATE TABLE stores (id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL, code TEXT NOT NULL, name TEXT NOT NULL);
CREATE TABLE members (
  id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL, member_no TEXT, name TEXT, status TEXT NOT NULL DEFAULT 'active',
  home_store_id BIGINT REFERENCES stores(id), merged_into_member_id BIGINT);
CREATE TABLE line_note_commenter_members (
  tenant_id UUID NOT NULL, commenter_id TEXT NOT NULL, member_id BIGINT REFERENCES members(id), source TEXT,
  PRIMARY KEY (tenant_id, commenter_id));
CREATE TABLE group_buy_campaigns (
  id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL, campaign_no TEXT NOT NULL, name TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'draft', end_at TIMESTAMPTZ, customer_end_at TIMESTAMPTZ, owner_store_id BIGINT);
CREATE TABLE line_note_communities (
  id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL, home_id TEXT NOT NULL, home_name TEXT, store_id BIGINT REFERENCES stores(id));
CREATE TABLE line_note_posts (
  id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL,
  community_id BIGINT NOT NULL REFERENCES line_note_communities(id) ON DELETE CASCADE,
  campaign_id BIGINT NOT NULL REFERENCES group_buy_campaigns(id) ON DELETE CASCADE);
CREATE TABLE line_note_comments (
  id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL,
  post_id BIGINT NOT NULL REFERENCES line_note_posts(id) ON DELETE CASCADE,
  line_comment_id TEXT NOT NULL, commenter_id TEXT, commenter_name TEXT, text TEXT NOT NULL,
  commented_at TIMESTAMPTZ, member_no_hint TEXT, status TEXT NOT NULL DEFAULT 'pending',
  member_id BIGINT REFERENCES members(id), resolution_note TEXT, is_closing_notice BOOLEAN, cleared_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW());
CREATE TABLE customer_orders (
  id BIGSERIAL PRIMARY KEY, tenant_id UUID NOT NULL, order_no TEXT NOT NULL,
  campaign_id BIGINT NOT NULL REFERENCES group_buy_campaigns(id), member_id BIGINT REFERENCES members(id),
  status TEXT NOT NULL DEFAULT 'pending');
CREATE TABLE customer_order_items (
  id BIGSERIAL PRIMARY KEY, order_id BIGINT NOT NULL REFERENCES customer_orders(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'pending', created_at TIMESTAMPTZ NOT NULL DEFAULT NOW());
