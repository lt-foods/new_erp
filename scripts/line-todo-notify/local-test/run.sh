#!/usr/bin/env bash
# 本機臨時 PostgreSQL 實跑 20261219000100_line_todo_notify.sql（不碰任何遠端、不碰本機原本在跑的服務）
#   bash scripts/line-todo-notify/local-test/run.sh <暫存資料夾> [埠號]
# 需要：PostgreSQL 18 的 initdb / pg_ctl / psql（預設 C:/Program Files/PostgreSQL/18/bin）、node。
# 步驟：initdb → 獨立埠啟動 → 替身結構 → 既有函式（從 migration 逐字抽）→ 新 migration 貼兩次
#       → test.sql → 再貼一次 migration、確認資料沒變 → 停掉並刪除。
set -euo pipefail

WORK="${1:?請給暫存資料夾}"
PORT="${2:-54777}"
PGBIN="${PGBIN:-/c/Program Files/PostgreSQL/18/bin}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
MIG="${MIG_OVERRIDE:-$ROOT/supabase/migrations/20261219000100_line_todo_notify.sql}"
DATA="$WORK/pgdata"

cleanup() {
  "$PGBIN/pg_ctl" -D "$DATA" stop -m fast >/dev/null 2>&1 || true
  rm -rf "$DATA"
}
trap cleanup EXIT

rm -rf "$DATA"
mkdir -p "$WORK"
"$PGBIN/initdb" -D "$DATA" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -c listen_addresses=localhost" -l "$WORK/pg.log" -w start >/dev/null

PSQL=("$PGBIN/psql" -h localhost -p "$PORT" -U postgres -X -q -v ON_ERROR_STOP=1)
"${PSQL[@]}" -d postgres -c "CREATE DATABASE t" >/dev/null

node "$HERE/extract-existing.mjs" "$WORK/existing.sql"

export PGCLIENTENCODING=UTF8
export PGOPTIONS="-c client_min_messages=warning"
"${PSQL[@]}" -d t -f "$HERE/stub_schema.sql"
"${PSQL[@]}" -d t -f "$WORK/existing.sql"
echo "== 貼 migration（第 1 次）"
"${PSQL[@]}" -d t -f "$MIG" >/dev/null
echo "== 貼 migration（第 2 次，空庫重貼）"
"${PSQL[@]}" -d t -f "$MIG" >/dev/null

"${PSQL[@]}" -d t -f "$HERE/test.sql"

echo "== 有資料後再貼一次 migration：資料不變、排程仍只有一筆"
"${PSQL[@]}" -d t -f "$MIG" >/dev/null
"${PSQL[@]}" -d t -f "$HERE/recheck.sql"

echo "== 上線用 SQL：setup（店名換成假店名）→ check → rollback → 再套一次 migration"
sed 's/<門市名稱>/門市甲/g' "$ROOT/scripts/line-todo-notify/setup.sql" > "$WORK/setup.sql"
sed 's/<門市名稱>/門市甲/g' "$ROOT/scripts/line-todo-notify/new-code.sql" > "$WORK/new-code.sql"
sed 's/<門市名稱>/查無此店/g' "$ROOT/scripts/line-todo-notify/setup.sql" > "$WORK/setup-bad.sql"
if "${PSQL[@]}" -d t -f "$WORK/setup-bad.sql" >/dev/null 2>&1; then echo "店名對不到卻沒擋"; exit 1; fi
"${PSQL[@]}" -d t -f "$WORK/setup.sql"
"${PSQL[@]}" -d t -f "$WORK/new-code.sql"
# new-code.sql 裡註解起來的步驟 1、4、5 也實跑：取消註解後依序跑，每步都要剛好 1 列
awk '/^-- 步驟/{on=1; print "\\echo " $0; next} /^$/{on=0} on && /^-- /{sub(/^-- /,""); print; next} {print}' "$WORK/new-code.sql" > "$WORK/new-code-all.sql"
NC=$("${PSQL[@]}" -d t -f "$WORK/new-code-all.sql" | tr -d '\r')
echo "$NC"
[ "$(echo "$NC" | grep -cE '^\(1 [^)]*\)$')" = 4 ] || { echo "new-code.sql 每步應剛好 1 列"; exit 1; }
echo "$NC" | grep -qE '\| *門市甲 *\| *t *\| *1 *\|' || { echo "步驟 5 應顯示：開啟、1 位有效收件人"; exit 1; }
sed 's/門市甲/查無此店/g' "$WORK/new-code-all.sql" > "$WORK/new-code-bad.sql"
[ "$("${PSQL[@]}" -d t -f "$WORK/new-code-bad.sql" | tr -d '\r' | grep -cE '^\(0 [^)]*\)$')" = 4 ] \
  || { echo "店名打錯時每步應顯示 0 列"; exit 1; }
"${PSQL[@]}" -d t -f "$ROOT/scripts/line-todo-notify/check.sql" >/dev/null
"${PSQL[@]}" -d t -f "$ROOT/scripts/line-todo-notify/rollback.sql" >/dev/null
LEFT=$("${PSQL[@]}" -d t -At -c "SELECT (SELECT count(*) FROM pg_class WHERE relname LIKE 'line\\_todo\\_notify%') || ',' || (SELECT count(*) FROM pg_proc WHERE proname LIKE '%line\\_todo\\_notify%') || ',' || (SELECT count(*) FROM cron.job WHERE jobname = 'line-todo-notify-tick')" | tr -d '\r')
[ "$LEFT" = "0,0,0" ] || { echo "rollback 沒清乾淨：表,函式,排程 = $LEFT"; exit 1; }
"${PSQL[@]}" -d t -f "$MIG" >/dev/null
echo "== 上線用 SQL 通過（rollback 清乾淨、可再套回）"

echo "== 前置檢查：少一個欄位（cleared_at）或型別不對 → migration 整檔停住、一張新表都不建"
for BREAK in "ALTER TABLE line_note_comments DROP COLUMN cleared_at" \
             "ALTER TABLE group_buy_campaigns ALTER COLUMN customer_end_at TYPE DATE" \
             "DROP FUNCTION public._line_note_find_member(uuid,text,text,bigint,text)"; do
  "${PSQL[@]}" -d postgres -c "DROP DATABASE IF EXISTS g" -c "CREATE DATABASE g" >/dev/null
  "${PSQL[@]}" -d g -f "$HERE/stub_schema.sql"
  "${PSQL[@]}" -d g -f "$WORK/existing.sql"
  "${PSQL[@]}" -d g -c "$BREAK" >/dev/null
  if "${PSQL[@]}" -d g -f "$MIG" >"$WORK/guard.log" 2>&1; then echo "缺東西卻套成功：$BREAK"; exit 1; fi
  grep -q "前置檢查失敗" "$WORK/guard.log" || { echo "不是前置檢查擋下的：$BREAK"; cat "$WORK/guard.log"; exit 1; }
  N=$("${PSQL[@]}" -d g -At -c "SELECT count(*) FROM pg_class WHERE relname LIKE 'line\_todo\_notify%'" | tr -d '\r')
  [ "$N" = "0" ] || { echo "擋下後卻建了 $N 個物件：$BREAK"; exit 1; }
done
echo "== 前置檢查通過（3 種缺漏都在建表前擋下）"
