#!/usr/bin/env python3
"""把整套 migration 套進一個本機空庫，當作測試用的 template。只連 127.0.0.1。

  python build.py --psql <psql.exe> --port 58436 --db nerp [--upto 20261222000400]

Supabase 才有的東西（auth、storage、cron、net、vault、realtime）用最小的替身；
向量搜尋套件本機沒有，那幾支 migration 會套不完整，跟這裡測的表無關，結尾會列出來。
"""
import argparse, os, pathlib, re, subprocess, sys

ROOT = pathlib.Path(__file__).resolve().parents[3]
SHIM = r"""
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN
    CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;
    CREATE ROLE service_role NOLOGIN BYPASSRLS; CREATE ROLE authenticator NOLOGIN;
    CREATE ROLE supabase_admin NOLOGIN; CREATE ROLE supabase_auth_admin NOLOGIN;
  END IF;
END $$;
CREATE SCHEMA auth; CREATE SCHEMA storage; CREATE SCHEMA extensions; CREATE SCHEMA cron;
CREATE SCHEMA net; CREATE SCHEMA vault; CREATE SCHEMA realtime;
CREATE EXTENSION pgcrypto WITH SCHEMA extensions; CREATE EXTENSION pg_trgm WITH SCHEMA extensions;
GRANT USAGE ON SCHEMA public, auth, storage, extensions TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
CREATE TABLE auth.users(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), instance_id uuid, aud text, role text, email text, phone text,
  encrypted_password text, raw_app_meta_data jsonb, raw_user_meta_data jsonb, created_at timestamptz DEFAULT now(), updated_at timestamptz,
  last_sign_in_at timestamptz, banned_until timestamptz, deleted_at timestamptz, email_confirmed_at timestamptz);
CREATE TABLE auth.audit_log_entries(id uuid, payload json, created_at timestamptz, ip_address text);
CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT COALESCE(nullif(current_setting('request.jwt.claim',true),''),nullif(current_setting('request.jwt.claims',true),''))::jsonb $$;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(auth.jwt()->>'sub','')::uuid $$;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT auth.jwt()->>'role' $$;
CREATE TABLE storage.buckets(id text PRIMARY KEY, name text, public boolean, file_size_limit bigint, allowed_mime_types text[], owner uuid, created_at timestamptz DEFAULT now(), updated_at timestamptz);
CREATE TABLE storage.objects(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text, name text, owner uuid, metadata jsonb, created_at timestamptz DEFAULT now(), updated_at timestamptz);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION storage.foldername(name text) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name,'/') $$;
CREATE TABLE cron.job(jobid bigserial PRIMARY KEY, schedule text, command text, nodename text, nodeport int, database text, username text, active boolean DEFAULT true, jobname text);
CREATE TABLE cron.job_run_details(jobid bigint, runid bigint, status text, return_message text, start_time timestamptz, end_time timestamptz);
CREATE FUNCTION cron.schedule(a text, b text, c text) RETURNS bigint LANGUAGE sql AS $$ INSERT INTO cron.job(jobname,schedule,command) VALUES(a,b,c) RETURNING jobid $$;
CREATE FUNCTION cron.unschedule(a text) RETURNS boolean LANGUAGE sql AS $$ DELETE FROM cron.job WHERE jobname=a; SELECT true $$;
CREATE FUNCTION cron.unschedule(a bigint) RETURNS boolean LANGUAGE sql AS $$ DELETE FROM cron.job WHERE jobid=a; SELECT true $$;
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds int DEFAULT 1000) RETURNS bigint LANGUAGE sql AS $$ SELECT 1::bigint $$;
CREATE TABLE vault.secrets(id uuid DEFAULT gen_random_uuid(), name text, secret text, description text);
CREATE VIEW vault.decrypted_secrets AS SELECT id,name,description,secret AS decrypted_secret FROM vault.secrets;
CREATE FUNCTION vault.create_secret(a text, b text DEFAULT NULL, c text DEFAULT NULL) RETURNS uuid LANGUAGE sql AS $$ INSERT INTO vault.secrets(secret,name,description) VALUES(a,b,c) RETURNING id $$;
CREATE TABLE realtime.messages(id bigint, topic text, extension text); ALTER TABLE realtime.messages ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION realtime.send(a jsonb, b text, c text, d boolean DEFAULT true) RETURNS void LANGUAGE sql AS $$ SELECT $$;
CREATE FUNCTION realtime.topic() RETURNS text LANGUAGE sql AS $$ SELECT ''::text $$;
CREATE PUBLICATION supabase_realtime;
"""

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--psql', default='psql'); ap.add_argument('--port', type=int, required=True)
    ap.add_argument('--db', required=True); ap.add_argument('--upto', default='20261222000400')
    a = ap.parse_args(); sys.stdout.reconfigure(encoding='utf8')
    env = {**os.environ, 'PGCLIENTENCODING': 'UTF8',
           'PGOPTIONS': '-c client_min_messages=error -c search_path=public,extensions'}
    def psql(db, text, *args):
        return subprocess.run([a.psql, '-X', '-q', '-h', '127.0.0.1', '-p', str(a.port), '-U', 'postgres', '-d', db, *args],
                              input=text, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, encoding='utf8', errors='replace', env=env).stderr
    psql('postgres', f'DROP DATABASE IF EXISTS {a.db};\nCREATE DATABASE {a.db};')
    e = psql(a.db, SHIM, '-v', 'ON_ERROR_STOP=1')
    if e: sys.exit('替身建立失敗：' + e)
    bad = []
    files = [f for f in sorted((ROOT / 'supabase/migrations').glob('*.sql')) if f.name.split('_')[0] <= a.upto]
    for f in files:
        sql = re.sub(r'(?i)^\s*CREATE EXTENSION[^;]*;', '', f.read_text('utf8'), flags=re.M)
        e = psql(a.db, sql)
        first = re.search(r'ERROR:\s+(.*)', e)
        if first: bad.append((f.name, first.group(1)[:110]))
    print(f'套了 {len(files)} 支，其中 {len(bad)} 支有錯：')
    for n, m in bad: print('  ', n, '|', m)

if __name__ == '__main__': main()
