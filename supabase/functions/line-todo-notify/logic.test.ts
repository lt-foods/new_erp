// 本機跑：node --test supabase/functions/line-todo-notify/logic.test.ts
// （Node 22.6+ 直接吃 .ts；不連 LINE、不連資料庫，全用假的 fetch / rpc）
import { test } from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import {
  BIND_OK_TEXT, buildMessages, classifyPush, formatTaipei, handleRequest, LINE_PUSH_URL, LINE_REPLY_URL,
  looksLikeBindCode, MAX_MESSAGE_CHARS, safeTruncate, MAX_MESSAGES_PER_PUSH, type Deps, type NotifyItem, orderEntryUrl, verifySignature,
} from "./logic.ts";

const SECRET = "test-channel-secret";
const CRON = "test-cron-secret";
const USER = "U" + "0123456789abcdef".repeat(2);

function sign(body: string, secret = SECRET) {
  return createHmac("sha256", secret).update(body).digest("base64");
}

interface Call { url: string; init: RequestInit }

function makeDeps(over: Partial<Deps> & { rpcImpl?: (fn: string, a: Record<string, unknown>) => unknown; fetchImpl?: (url: string, init: RequestInit) => Response } = {}) {
  const rpcCalls: { fn: string; args: Record<string, unknown> }[] = [];
  const fetchCalls: Call[] = [];
  const deps: Deps = {
    channelSecret: SECRET,
    accessToken: "test-token",
    cronSecret: CRON,
    rpc: async (fn, args) => {
      rpcCalls.push({ fn, args });
      return over.rpcImpl ? over.rpcImpl(fn, args) : null;
    },
    fetch: (async (url: string, init: RequestInit) => {
      fetchCalls.push({ url: String(url), init });
      return over.fetchImpl ? over.fetchImpl(String(url), init) : new Response("{}", { status: 200 });
    }) as unknown as typeof fetch,
    log: () => {},
    ...over,
  };
  return { deps, rpcCalls, fetchCalls };
}

let nextItemId = 1;
function item(p: Partial<NotifyItem> = {}): NotifyItem {
  return {
    item_id: nextItemId++, campaign_id: 101, campaign_name: "測試團A", close_at: "2026-12-19T12:00:00Z",
    commenter_name: "客人甲", text: "我要兩包", kind: "A", slot_kind: "daily", ...p,
  };
}

// ── 簽章 ──
test("簽章：對的過、錯的擋", async () => {
  const body = JSON.stringify({ events: [] });
  assert.equal(await verifySignature(body, sign(body), SECRET), true);
  assert.equal(await verifySignature(body, sign(body, "other"), SECRET), false);
  assert.equal(await verifySignature(body + " ", sign(body), SECRET), false);
  assert.equal(await verifySignature(body, "", SECRET), false);
  assert.equal(await verifySignature(body, sign(body), ""), false);
});

test("webhook：簽章錯誤回 403，不叫資料庫", async () => {
  const body = JSON.stringify({ events: [{ type: "message", replyToken: "r", source: { type: "user", userId: USER }, message: { type: "text", text: "ABCD-EFGH-JKLM" } }] });
  const { deps, rpcCalls, fetchCalls } = makeDeps();
  const res = await handleRequest(new Request("http://x", { method: "POST", body, headers: { "x-line-signature": sign(body, "wrong") } }), deps);
  assert.equal(res.status, 403);
  assert.equal(rpcCalls.length, 0);
  assert.equal(fetchCalls.length, 0);
});

test("webhook：沒設 channel secret 回 503", async () => {
  const body = "{}";
  const { deps } = makeDeps({ channelSecret: "" });
  const res = await handleRequest(new Request("http://x", { method: "POST", body, headers: { "x-line-signature": sign(body) } }), deps);
  assert.equal(res.status, 503);
});

test("webhook：正確代碼 → 綁定、回一句", async () => {
  const body = JSON.stringify({ events: [{ type: "message", replyToken: "rtok", source: { type: "user", userId: USER }, message: { type: "text", text: " abcd-efgh-jkmn " } }] });
  const { deps, rpcCalls, fetchCalls } = makeDeps({ rpcImpl: () => true });
  const res = await handleRequest(new Request("http://x", { method: "POST", body, headers: { "x-line-signature": sign(body) } }), deps);
  assert.equal(res.status, 200);
  assert.deepEqual(rpcCalls, [{ fn: "line_todo_notify_bind", args: { p_line_user_id: USER, p_code: "abcd-efgh-jkmn" } }]);
  assert.equal(fetchCalls.length, 1);
  assert.equal(fetchCalls[0].url, LINE_REPLY_URL);
  const sent = JSON.parse(String(fetchCalls[0].init.body));
  assert.equal(sent.replyToken, "rtok");
  assert.equal(sent.messages[0].text, BIND_OK_TEXT);
});

test("webhook：錯代碼（資料庫說不對）→ 不回", async () => {
  const body = JSON.stringify({ events: [{ type: "message", replyToken: "rtok", source: { type: "user", userId: USER }, message: { type: "text", text: "ZZZZ-ZZZZ-ZZZZ" } }] });
  const { deps, rpcCalls, fetchCalls } = makeDeps({ rpcImpl: () => false });
  const res = await handleRequest(new Request("http://x", { method: "POST", body, headers: { "x-line-signature": sign(body) } }), deps);
  assert.equal(res.status, 200);
  assert.equal(rpcCalls.length, 1);
  assert.equal(fetchCalls.length, 0);
});

test("webhook：一般聊天、貼圖、群組訊息 → 不送資料庫、不回", async () => {
  const body = JSON.stringify({ events: [
    { type: "message", replyToken: "a", source: { type: "user", userId: USER }, message: { type: "text", text: "你好，請問這是什麼" } },
    { type: "message", replyToken: "b", source: { type: "user", userId: USER }, message: { type: "sticker" } },
    { type: "message", replyToken: "c", source: { type: "group", userId: USER }, message: { type: "text", text: "ABCD-EFGH-JKLM" } },
    { type: "follow", replyToken: "d", source: { type: "user", userId: USER } },
  ] });
  const { deps, rpcCalls, fetchCalls } = makeDeps({ rpcImpl: () => true });
  const res = await handleRequest(new Request("http://x", { method: "POST", body, headers: { "x-line-signature": sign(body) } }), deps);
  assert.equal(res.status, 200);
  assert.equal(rpcCalls.length, 0);
  assert.equal(fetchCalls.length, 0);
});

test("webhook：LINE 後台 Verify（空 events）回 200", async () => {
  const body = JSON.stringify({ destination: "x", events: [] });
  const { deps } = makeDeps();
  const res = await handleRequest(new Request("http://x", { method: "POST", body, headers: { "x-line-signature": sign(body) } }), deps);
  assert.equal(res.status, 200);
});

test("代碼格式", () => {
  assert.equal(looksLikeBindCode("ABCD-EFGH-JKLM"), true);
  assert.equal(looksLikeBindCode("abcdefghjklm"), true);
  assert.equal(looksLikeBindCode("ABCD EFGH JKLM"), true);
  assert.equal(looksLikeBindCode("我要兩包"), false);
  assert.equal(looksLikeBindCode("ABCD-EFGH"), false);
  assert.equal(looksLikeBindCode("ABCD-EFGH-JKLMN"), false);
});

// ── 排程入口 ──
test("排程：密鑰錯 401、沒設密鑰也 401、action 不對 400", async () => {
  let { deps } = makeDeps();
  let res = await handleRequest(new Request("http://x", { method: "POST", body: '{"action":"tick"}', headers: { "x-line-note-secret": "nope" } }), deps);
  assert.equal(res.status, 401);
  res = await handleRequest(new Request("http://x", { method: "POST", body: '{"action":"tick"}' }), deps);
  assert.equal(res.status, 401);
  ({ deps } = makeDeps({ cronSecret: "" }));
  res = await handleRequest(new Request("http://x", { method: "POST", body: '{"action":"tick"}', headers: { "x-line-note-secret": "" } }), deps);
  assert.equal(res.status, 401);
  ({ deps } = makeDeps());
  res = await handleRequest(new Request("http://x", { method: "POST", body: '{"action":"x"}', headers: { "x-line-note-secret": CRON } }), deps);
  assert.equal(res.status, 400);
  res = await handleRequest(new Request("http://x", { method: "GET" }), deps);
  assert.equal(res.status, 405);
});

function tickReq() {
  return new Request("http://x", { method: "POST", body: '{"action":"tick"}', headers: { "x-line-note-secret": CRON } });
}

const ROW = { delivery_id: 7, retry_key: "11111111-2222-4333-8444-555555555555", line_user_id: USER, admin_base_url: "https://example.test/erp/", items: [item()] };

test("排程：沒東西要送 → 不打 LINE", async () => {
  const { deps, fetchCalls, rpcCalls } = makeDeps({ rpcImpl: () => [] });
  const res = await handleRequest(tickReq(), deps);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { sent: 0, failed: 0, skipped: 0 });
  assert.equal(fetchCalls.length, 0);
  assert.deepEqual(rpcCalls.map((c) => c.fn), ["line_todo_notify_claim"]);
});

test("排程：送成功 → push 帶 retry key、mark ok", async () => {
  const { deps, fetchCalls, rpcCalls } = makeDeps({ rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [ROW] : null) });
  const res = await handleRequest(tickReq(), deps);
  assert.deepEqual(await res.json(), { sent: 1, failed: 0, skipped: 0 });
  assert.equal(fetchCalls.length, 1);
  assert.equal(fetchCalls[0].url, LINE_PUSH_URL);
  const h = fetchCalls[0].init.headers as Record<string, string>;
  assert.equal(h["X-Line-Retry-Key"], ROW.retry_key);
  assert.equal(h["Authorization"], "Bearer test-token");
  const body = JSON.parse(String(fetchCalls[0].init.body));
  assert.equal(body.to, USER);
  assert.equal(body.messages.length, 1);
  assert.match(body.messages[0].text, /測試團A/);
  assert.deepEqual(rpcCalls[1], {
    fn: "line_todo_notify_mark", args: { p_delivery_id: 7, p_ok: true, p_shown_item_ids: [ROW.items[0].item_id] },
  });
});

test("排程：LINE 500 → 可重試；400 → 直接放棄；409 已收過 → 算成功；連線斷 → 可重試", async () => {
  const cases: [() => Response, { ok: boolean; permanent?: boolean }][] = [
    [() => new Response("boom", { status: 500 }), { ok: false, permanent: false }],
    [() => new Response("rate", { status: 429 }), { ok: false, permanent: false }],
    [() => new Response('{"message":"bad"}', { status: 400 }), { ok: false, permanent: true }],
    [() => new Response("", { status: 409, headers: { "x-line-accepted-request-id": "abc" } }), { ok: true }],
    [() => { throw new Error("network down"); }, { ok: false, permanent: false }],
  ];
  for (const [impl, want] of cases) {
    const { deps, rpcCalls } = makeDeps({ rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [ROW] : null), fetchImpl: impl });
    const res = await handleRequest(tickReq(), deps);
    assert.equal(res.status, 200);
    const mark = rpcCalls.find((c) => c.fn === "line_todo_notify_mark")!;
    assert.equal(mark.args.p_ok, want.ok);
    if (!want.ok) {
      assert.equal(mark.args.p_permanent, want.permanent);
      assert.ok(String(mark.args.p_error).length > 0);
    }
  }
});

test("排程：沒設 access token → 記失敗、不打 LINE", async () => {
  const { deps, fetchCalls, rpcCalls } = makeDeps({ accessToken: "", rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [ROW] : null) });
  await handleRequest(tickReq(), deps);
  assert.equal(fetchCalls.length, 0);
  const mark = rpcCalls.find((c) => c.fn === "line_todo_notify_mark")!;
  assert.equal(mark.args.p_ok, false);
});

test("排程：批次裡的留言都不見了 → 不發、當完成", async () => {
  const { deps, fetchCalls, rpcCalls } = makeDeps({ rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [{ ...ROW, items: [] }] : null) });
  const res = await handleRequest(tickReq(), deps);
  assert.deepEqual(await res.json(), { sent: 0, failed: 0, skipped: 1 });
  assert.equal(fetchCalls.length, 0);
  assert.equal(rpcCalls.find((c) => c.fn === "line_todo_notify_mark")!.args.p_ok, true);
});

test("排程：資料庫失敗 → 500", async () => {
  const { deps } = makeDeps({ rpcImpl: () => { throw new Error("db down"); } });
  const res = await handleRequest(tickReq(), deps);
  assert.equal(res.status, 500);
});

test("classifyPush", () => {
  assert.equal(classifyPush(200, new Headers()), "ok");
  assert.equal(classifyPush(409, new Headers()), "permanent");
  assert.equal(classifyPush(503, new Headers()), "retry");
  assert.equal(classifyPush(401, new Headers()), "permanent");
});

// ── 訊息 ──
test("訊息：沒東西 → null", () => {
  assert.equal(buildMessages([], "https://example.test"), null);
});

test("訊息：分團、收單時間、客人、原話、B 類標示、客人收單已過、加單連結", () => {
  const its = [
    item({ commenter_name: "客人甲", text: "ABC+1" }),
    item({ commenter_name: "客人乙", text: "我要那個雞腿兩包", kind: "B" }),
    item({ campaign_id: 202, campaign_name: "測試團B", close_at: null, commenter_name: null, text: "換行\n測試", slot_kind: "pre2h" }),
    item({ campaign_id: 303, campaign_name: "測試團C", customer_close_passed: true, text: "C+1" }),
  ];
  const built = buildMessages(its, "https://example.test/erp/")!;
  assert.equal(built.texts.length, 1);
  const msg = built.texts[0];
  assert.deepEqual(built.shownIds, its.map((x) => x.item_id));
  assert.match(msg, /有 4 則留言/);
  assert.match(msg, /■ 測試團A\n收單：12\/19\(六\) 20:00\n/);
  assert.match(msg, /・客人甲：ABC\+1\n/);
  assert.match(msg, /・客人乙：我要那個雞腿兩包［可能是要下單］/);
  assert.match(msg, /加單：https:\/\/example\.test\/erp\/campaigns\/order-entry\/\?id=101&openExternalBrowser=1/);
  assert.match(msg, /■ 測試團B\n收單：未設定（收單前 2 小時，再提醒一次）/);
  assert.match(msg, /・（沒有名字）：換行 測試\n/);
  assert.match(msg, /id=202&openExternalBrowser=1/);
  assert.match(msg, /■ 測試團C\n收單：12\/19\(六\) 20:00（客人收單已過）/);
  assert.ok(!/■ 測試團A[^■]*客人收單已過/.test(msg), "沒過的團不能標");
  assert.ok(!msg.includes("還有"));
});

test("訊息：太長拆成最多 5 段，每段不超過上限；放不下的不算已列出、寫「還有 N 則」", () => {
  const many: NotifyItem[] = [];
  for (let i = 0; i < 400; i++) {
    many.push(item({ campaign_id: 1000 + Math.floor(i / 10), campaign_name: `團${Math.floor(i / 10)}`, commenter_name: `客人${i}`, text: "很長的留言".repeat(30) }));
  }
  const built = buildMessages(many, "https://example.test")!;
  assert.equal(built.texts.length, MAX_MESSAGES_PER_PUSH);
  for (const t of built.texts) assert.ok(t.length <= MAX_MESSAGE_CHARS, `長度 ${t.length}`);
  const all = built.texts.join("\n");
  const m = all.match(/還有 (\d+) 則沒列出/);
  assert.ok(m, "要寫還有幾則");
  assert.ok(built.texts[4].includes("還有"), "寫在最後一段");
  const listedLines = (all.match(/\n・/g) ?? []).length;
  assert.equal(listedLines, built.shownIds.length, "列出的行數＝shownIds");
  assert.equal(built.shownIds.length + Number(m![1]), 400);
  // shownIds 就是前面那些（照順序），一個不多一個不少
  assert.deepEqual(built.shownIds, many.slice(0, built.shownIds.length).map((x) => x.item_id));
  // 每段裡每個團都有連結
  for (const t of built.texts) {
    assert.equal((t.match(/\n■ /g) ?? []).length, (t.match(/\n加單：/g) ?? []).length);
  }
});

test("訊息：中等長度會拆段但全部列出（不寫還有）", () => {
  const its: NotifyItem[] = [];
  for (let i = 0; i < 100; i++) its.push(item({ campaign_id: 500 + (i % 3), text: "我要兩包雞腿，不要辣，謝謝".repeat(3) }));
  const built = buildMessages(its, "https://example.test")!;
  assert.ok(built.texts.length > 1 && built.texts.length <= MAX_MESSAGES_PER_PUSH);
  assert.equal(built.shownIds.length, 100);
  assert.ok(!built.texts.join("").includes("還有"));
  assert.match(built.texts[1], /^【記事本漏單提醒】（續）/);
});

test("排程：拆段時一次 push 帶多個訊息物件、mark 只回報列出的", async () => {
  const its: NotifyItem[] = [];
  for (let i = 0; i < 400; i++) its.push(item({ campaign_id: 900 + Math.floor(i / 50), text: "很長的留言".repeat(30) }));
  const { deps, fetchCalls, rpcCalls } = makeDeps({ rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [{ ...ROW, items: its }] : null) });
  await handleRequest(tickReq(), deps);
  const body = JSON.parse(String(fetchCalls[0].init.body));
  assert.equal(body.messages.length, MAX_MESSAGES_PER_PUSH);
  const mark = rpcCalls.find((c) => c.fn === "line_todo_notify_mark")!;
  const shown = mark.args.p_shown_item_ids as number[];
  assert.ok(shown.length > 0 && shown.length < 400);
});

// 落單的 surrogate（半個表情符號）
const LONE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;

test("截斷：表情符號、組合表情不會被切成半個", () => {
  for (let n = 1; n <= 30; n++) {
    const t = safeTruncate("要兩包😀👨‍👩‍👧‍👦🇹🇼👍🏽".repeat(5), n);
    assert.ok(!LONE.test(t), `n=${n} 有半個字元：${JSON.stringify(t)}`);
  }
  assert.equal(safeTruncate("😀😀😀", 2), "😀😀…");
  assert.equal(safeTruncate("👨‍👩‍👧‍👦👨‍👩‍👧‍👦", 1), "👨‍👩‍👧‍👦…");
  assert.equal(safeTruncate("短", 5), "短");
});

test("訊息：名字、原話、團名在表情符號位置被截斷也不會產生半個字元", () => {
  const its: NotifyItem[] = [];
  for (let i = 0; i < 300; i++) {
    const pad = "x".repeat(i % 7);
    its.push(item({
      campaign_id: 700 + Math.floor(i / 40), campaign_name: pad + "😋".repeat(40),
      commenter_name: pad + "🐱".repeat(30), text: pad + "我要😀".repeat(60),
    }));
  }
  const built = buildMessages(its, "https://example.test")!;
  for (const t of built.texts) {
    assert.ok(!LONE.test(t), "訊息裡有半個字元");
    assert.ok(t.length <= MAX_MESSAGE_CHARS);
  }
});

test("排程：LINE 回 409（之前已收下）→ 算成功，但回報空清單，下個時段重列", async () => {
  const its = [item(), item()];
  const { deps, rpcCalls } = makeDeps({
    rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [{ ...ROW, items: its }] : null),
    fetchImpl: () => new Response("", { status: 409, headers: { "x-line-accepted-request-id": "abc" } }),
  });
  await handleRequest(tickReq(), deps);
  const mark = rpcCalls.find((c) => c.fn === "line_todo_notify_mark")!;
  assert.equal(mark.args.p_ok, true);
  assert.deepEqual(mark.args.p_shown_item_ids, []);
});

test("排程：錯誤訊息裡的表情符號截斷也不會留下半個字元", async () => {
  const { deps, rpcCalls } = makeDeps({
    rpcImpl: (fn) => (fn === "line_todo_notify_claim" ? [ROW] : null),
    fetchImpl: () => new Response("x" + "😀".repeat(400), { status: 500 }),
  });
  await handleRequest(tickReq(), deps);
  const mark = rpcCalls.find((c) => c.fn === "line_todo_notify_mark")!;
  assert.ok(!LONE.test(String(mark.args.p_error)));
});

test("截斷：疊加符號、超長組合表情有實際長度上限，且不留半個字元", () => {
  const zalgo = "a" + "\u0301".repeat(20000);          // 一個「字」兩萬個 UTF-16 單位
  const t1 = safeTruncate(zalgo + "後面", 20);
  assert.ok(t1.length <= 20 * 4 + 41, `長度 ${t1.length}`);
  const bigEmoji = Array(3000).fill("👨").join("\u200d"); // 一個超長 ZWJ 組合表情
  for (const max of [1, 3, 20, 80]) {
    const t2 = safeTruncate(bigEmoji, max);
    assert.ok(t2.length <= max * 4 + 41, `max=${max} 長度 ${t2.length}`);
    assert.ok(!LONE.test(t2), `max=${max} 有半個字元`);
  }
});

test("訊息：特製超長留言夾在中間，前後都要列出", () => {
  const its = [
    item({ campaign_id: 1, commenter_name: "前面", text: "A+1" }),
    item({ campaign_id: 1, commenter_name: "a" + "\u0301".repeat(50000), text: "x" + "\u0302".repeat(50000) }),
    item({ campaign_id: 1, commenter_name: "後面", text: "B+1" }),
    item({ campaign_id: 2, commenter_name: "別團", text: "C+1" }),
  ];
  const built = buildMessages(its, "https://example.test")!;
  assert.deepEqual(built.shownIds, its.map((x) => x.item_id));
  const all = built.texts.join("");
  assert.ok(all.includes("・前面：A+1") && all.includes("・後面：B+1") && all.includes("・別團：C+1"));
  for (const t of built.texts) { assert.ok(t.length <= MAX_MESSAGE_CHARS); assert.ok(!LONE.test(t)); }
});

test("訊息：一則連全新一段都放不下 → 跳過那則，前後照列，寫還有 1 則", () => {
  const its = [
    item({ campaign_id: 1, commenter_name: "前面", text: "A+1" }),
    item({ campaign_id: 1, commenter_name: "太長", text: "長".repeat(80) }),
    item({ campaign_id: 1, commenter_name: "後面", text: "B+1" }),
    item({ campaign_id: 2, commenter_name: "別團", text: "C+1" }),
  ];
  const built = buildMessages(its, "https://example.test", 250)!;  // 每段上限調小到 250
  assert.deepEqual(built.shownIds, [its[0].item_id, its[2].item_id, its[3].item_id]);
  const all = built.texts.join("");
  assert.ok(!all.includes("・太長"));
  assert.match(all, /還有 1 則沒列出/);
  for (const t of built.texts) assert.ok(t.length <= 250, `長度 ${t.length}`);
});

test("時間與網址格式", () => {
  assert.equal(formatTaipei("2026-12-18T16:00:00Z"), "12/19(六) 00:00");
  assert.equal(formatTaipei("2026-12-19T09:30:00+00:00"), "12/19(六) 17:30");
  assert.equal(orderEntryUrl("https://lt-foods.github.io/new_erp", 5), "https://lt-foods.github.io/new_erp/campaigns/order-entry/?id=5&openExternalBrowser=1");
});
