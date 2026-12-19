// 從 migration 原檔「逐字」抽出本功能會呼叫的既有函式，給本機臨時庫用（不手抄、不改寫）。
//   node scripts/line-todo-notify/local-test/extract-existing.mjs <輸出檔>
// 抽的是：
//   _line_note_comment_is_todo 四參數版 ← 20261028000000_cap_check_order_entry_line_note.sql
//   _line_note_find_member（最新）     ← 20260929020000_line_note_strict_member_match.sql
import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
const mig = (f) => readFileSync(join(root, "supabase", "migrations", f), "utf8").replace(/\r\n/g, "\n");

function cut(file, startMarker, endMarker) {
  const src = mig(file);
  const a = src.indexOf(startMarker);
  if (a < 0) throw new Error(`${file}: 找不到 ${startMarker}`);
  if (src.indexOf(startMarker, a + 1) >= 0) throw new Error(`${file}: ${startMarker} 出現不只一次`);
  const b = src.indexOf(endMarker, a);
  if (b < 0) throw new Error(`${file}: 找不到結尾`);
  return src.slice(a, b + endMarker.length);
}

const parts = [
  ["20261028000000_cap_check_order_entry_line_note.sql",
   "CREATE OR REPLACE FUNCTION public._line_note_comment_is_todo(\n  p_status TEXT, p_member_no_hint TEXT, p_text TEXT, p_resolution_note TEXT", "\n$$;"],
  ["20260929020000_line_note_strict_member_match.sql",
   "CREATE OR REPLACE FUNCTION public._line_note_find_member(", "\nEND;\n$$;"],
];

let out = "-- 自動產生：從 migration 原檔逐字抽出（extract-existing.mjs）\n";
for (const [file, start, end] of parts) {
  const body = cut(file, start, end);
  const sha = createHash("sha256").update(body).digest("hex").slice(0, 16);
  console.log(`${file}  ${body.split("\n").length} 行  sha256=${sha}`);
  out += `\n-- ↓ ${file}\n${body}\n`;
}
writeFileSync(process.argv[2], out);
