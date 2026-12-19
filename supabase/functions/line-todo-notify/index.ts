// ─────────────────────────────────────────────────────────────────────────────
// Edge Function: line-todo-notify —— LINE 記事本漏單提醒（推到店長綁定的 LINE）
//
// 邏輯全在 logic.ts（本機測試：node --test supabase/functions/line-todo-notify/logic.test.ts）。
// SQL：supabase/migrations/20261219000100_line_todo_notify.sql
//
// 環境變數（密鑰只放 Supabase 函式設定，不進程式、不進檔案）：
//   LINE_TODO_CHANNEL_ACCESS_TOKEN  通知專用官方帳號的 Messaging API channel access token
//   LINE_TODO_CHANNEL_SECRET        同一個官方帳號的 channel secret（驗 webhook 簽章）
//   LINE_NOTE_CRON_SECRET           既有，排程呼叫時驗 x-line-note-secret
//   SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY  平台內建
//
// config.toml：verify_jwt = false（LINE 與 pg_cron 都不帶我們的 JWT，函式自己驗）。
// ─────────────────────────────────────────────────────────────────────────────

import { handleRequest, makeRpc } from "./logic.ts";

const deps = {
  channelSecret: Deno.env.get("LINE_TODO_CHANNEL_SECRET") ?? "",
  accessToken: Deno.env.get("LINE_TODO_CHANNEL_ACCESS_TOKEN") ?? "",
  cronSecret: Deno.env.get("LINE_NOTE_CRON_SECRET") ?? "",
  rpc: makeRpc(Deno.env.get("SUPABASE_URL") ?? "", Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "", fetch),
  fetch,
};

Deno.serve((req) => handleRequest(req, deps));
