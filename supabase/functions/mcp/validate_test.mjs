// node --experimental-strip-types --test supabase/functions/mcp/validate_test.mjs
// 第一道關（schema）的反向測試：教學的「空的、太長、不認得的欄位、壞的 UUID」，加上本專案常見的填法。
import { test } from "node:test";
import assert from "node:assert/strict";
import { canonicalArgs, coerceArgs, uuidFrom, validateArgs } from "./validate.ts";

const LINE = {
  type: "object",
  properties: {
    store_id: { type: "integer" },
    member_nos: { type: "array", maxItems: 30, items: { type: "string" } },
    message: { type: "string", minLength: 1, maxLength: 2000 },
    confirm: { type: "boolean" },
    request_id: { type: "string", format: "uuid" },
    date: { type: "string", format: "date" },
    items: {
      type: "array", minItems: 1,
      items: { type: "object", properties: { sku_id: { type: "integer" }, qty: { type: "number", exclusiveMinimum: 0 } }, required: ["sku_id", "qty"] },
    },
  },
  required: ["message"],
};
const ok = (a) => validateArgs(LINE, coerceArgs(LINE, a));

test("合法參數通過", () => {
  assert.deepEqual(ok({ message: "晚安", store_id: 48, request_id: "3f2b6c1e-8a4d-4f1b-9c2e-1a2b3c4d5e6f", date: "2026-12-12" }), []);
});
test("空的 message 擋", () => assert.equal(ok({ message: "" }).length, 1));
test("缺 message 擋", () => assert.match(ok({})[0], /缺少 message/));
test("太長擋（以字元算，中文一字一個）", () => {
  assert.deepEqual(ok({ message: "字".repeat(2000) }), []);
  assert.match(ok({ message: "字".repeat(2001) })[0], /最多 2000/);
});
test("不認得的欄位擋", () => assert.match(ok({ message: "a", phone: "0912" })[0], /不認得的欄位 phone/));
test("壞的 UUID 擋", () => assert.match(ok({ message: "a", request_id: "abc" })[0], /UUID/));
test("壞日期擋（2 月 30 日）", () => assert.match(ok({ message: "a", date: "2026-02-30" })[0], /YYYY-MM-DD/));
test("數字填成字串會轉、轉不過去的擋", () => {
  assert.deepEqual(ok({ message: "a", store_id: "48", confirm: "true" }), []);
  assert.match(ok({ message: "a", store_id: "四十八" })[0], /integer/);
  assert.match(ok({ message: "a", store_id: 4.5 })[0], /integer/);
});
test("陣列長度與內層欄位", () => {
  assert.match(ok({ message: "a", member_nos: Array(31).fill("M1") })[0], /最多 30/);
  assert.match(ok({ message: "a", items: [] })[0], /至少 1/);
  assert.match(ok({ message: "a", items: [{ sku_id: 1, qty: 0 }] })[0], /要大於 0/);
  assert.match(ok({ message: "a", items: [{ sku_id: 1 }] })[0], /缺少 items\[0\]\.qty/);
});
test("選填欄位給 null 當成沒給", () => assert.deepEqual(ok({ message: "a", store_id: null }), []));
test("冪等鍵：鍵的順序、confirm、request_id 不影響", () => {
  assert.equal(canonicalArgs({ b: 1, a: [{ y: 2, x: 1 }], confirm: true }), canonicalArgs({ a: [{ x: 1, y: 2 }], b: 1, request_id: "z" }));
});
test("Retry-Key 是固定的 UUID", async () => {
  const a = await uuidFrom("1|send_line_message|id:x|1|66816|");
  assert.equal(a, await uuidFrom("1|send_line_message|id:x|1|66816|"));
  assert.notEqual(a, await uuidFrom("1|send_line_message|id:x|2|66816|"));
  assert.match(a, /^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
});
