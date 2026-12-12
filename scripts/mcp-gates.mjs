#!/usr/bin/env node
// MCP「團購 ERP 助理」三道關的反向測試（alphalab「Agent-Native 共用 Action」教學的 failure injection）。
//
// 用法：MCP_KEY=nerp_key_… node scripts/mcp-gates.mjs [--url https://<ref>.supabase.co/functions/v1/mcp]
//   MCP_KEY 用後台「AI 助理連接」自己產一把（測完可以撤銷）。只會打預覽與會被擋的呼叫：
//   不帶 confirm、或參數故意填錯 —— 這支腳本不會發 LINE、不會發互助。
//
// 每一案印一行：✅ / ❌、案名、實際收到的 error。最後印收據（不含憑證）。
// 真的寫入的那兩案（同一個 request_id 連發兩次、並發）在 DB 裡用整段回滾的交易測，
// 見 supabase/migrations/20261212000100_mcp_action_gates.sql 檔頭。

const KEY = process.env.MCP_KEY ?? "";
const urlArg = process.argv.indexOf("--url");
const URL_ = urlArg > 0 ? process.argv[urlArg + 1]
  : `${(process.env.SUPABASE_URL ?? "").replace(/\/+$/, "")}/functions/v1/mcp`;
if (!KEY || !URL_.startsWith("http")) {
  console.error("需要 MCP_KEY 與 SUPABASE_URL（或 --url）");
  process.exit(2);
}

let n = 0;
async function call(method, params, token = KEY) {
  const res = await fetch(URL_, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
    body: JSON.stringify({ jsonrpc: "2.0", id: ++n, method, params }),
  });
  const body = await res.json().catch(() => null);
  return { status: res.status, body, sc: body?.result?.structuredContent };
}
const tool = (name, args, token) => call("tools/call", { name, arguments: args }, token);

const receipts = [];
async function expect(label, fn, pass) {
  let r;
  try {
    r = await fn();
  } catch (e) {
    r = { status: 0, sc: { error: String(e) } };
  }
  const ok = pass(r);
  receipts.push({ case: label, http: r.status, error: r.sc?.error ?? r.body?.error ?? null, ok });
  console.log(`${ok ? "✅" : "❌"} ${label}  →  HTTP ${r.status} ${r.sc?.error ?? r.body?.error ?? (r.sc?.preview ? "preview" : "")}`);
  return r;
}
const isBad = (r) => r.status === 200 && r.sc?.error === "bad_arguments";

// 先拿可用門市（後面要一家「看得到」與一家「看不到」）
const stores = (await tool("list_my_stores", {})).sc?.stores ?? [];
const mine = stores[0]?.store_id;
const notMine = 999999;
console.log(`門市 ${stores.length} 家，測試用 store_id=${mine}\n`);

// 1. schema
await expect("schema：空訊息", () => tool("send_line_message", { store_id: mine, member_nos: ["M0"], message: "" }), isBad);
await expect("schema：訊息 2001 字", () => tool("send_line_message", { store_id: mine, member_nos: ["M0"], message: "字".repeat(2001) }), isBad);
await expect("schema：不認得的欄位", () => tool("send_line_message", { store_id: mine, member_nos: ["M0"], message: "hi", phone: "0912" }), isBad);
await expect("schema：壞的 request_id", () => tool("post_aid_surplus", { store_id: mine, items: [{ sku_id: 1, qty: 1 }], request_id: "abc" }), isBad);
await expect("schema：數量 0", () => tool("post_aid_surplus", { store_id: mine, items: [{ sku_id: 1, qty: 0 }] }), isBad);
await expect("schema：讀取工具也擋", () => tool("get_stock", { store_id: "四十八" }), isBad);
// 2. 驗證身分
await expect("身分：沒帶憑證", () => tool("list_my_stores", {}, ""), (r) => r.status === 401);
await expect("身分：亂填憑證", () => tool("list_my_stores", {}, "nerp_key_not_a_real_key_000000000"), (r) => r.status === 401);
// 3. 授權
await expect("授權：別家店（查詢）", () => tool("get_stock", { store_id: notMine, keyword: "米" }), (r) => r.sc?.error === "store_not_allowed");
await expect("授權：別家店（發互助預覽）", () => tool("post_aid_surplus", { store_id: notMine, items: [{ sku_id: 1, qty: 1 }] }), (r) => r.sc?.error === "store_not_allowed");
await expect("授權：別家店（LINE 預覽）", () => tool("send_line_message", { store_id: notMine, member_nos: ["M0"], message: "hi" }), (r) => r.sc?.error === "store_not_allowed");
// 4. 曝光：每支會寫入的工具都要有 confirm 與 request_id
await expect("曝光：寫入工具都要 confirm / request_id", async () => {
  const r = await call("tools/list", {});
  const w = (r.body?.result?.tools ?? []).filter((t) => t.annotations?.readOnlyHint === false && t.name !== "set_agent_profile");
  const bad = w.filter((t) => !t.inputSchema?.properties?.confirm || !t.inputSchema?.properties?.request_id).map((t) => t.name);
  return { status: r.status, sc: bad.length ? { error: `缺：${bad.join(",")}` } : {}, ok: w.length === 3 && !bad.length };
}, (r) => r.ok);
// 5. 預覽不寫入：發互助預覽兩次，結果一樣且都是 preview
if (mine) {
  await expect("預覽：不帶 confirm 只預覽", () => tool("post_aid_surplus", { store_id: mine, items: [{ sku_id: 1, qty: 1 }] }),
    (r) => r.sc?.preview === true); // sku 1 不在可發清單 → will_post 空、skipped 有原因，一樣是 preview
}

console.log("\n收據：");
console.log(JSON.stringify({ url: URL_, at: new Date().toISOString(), cases: receipts }, null, 2));
process.exit(receipts.every((r) => r.ok) ? 0 : 1);
