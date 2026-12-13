// MCP 工具參數的伺服器端檢查（第一道關：schema）。
//
// tools/list 給出去的 inputSchema 只是「告訴模型該怎麼填」，模型照樣會填錯、多填、漏填。
// 每一次 tools/call 進來，先用同一份 inputSchema 檢查；不合格就直接回 bad_arguments、
// 一行 SQL 都不跑（也就不會寫入）。同一份 schema 同時是說明和規則，改一邊不會漏另一邊。
//
// 只支援工具定義用得到的 JSON Schema 子集：type（object/array/string/integer/number/boolean）、
// properties、required、additionalProperties（預設 false：不認得的欄位一律擋）、enum、
// minimum/maximum/exclusiveMinimum、minLength/maxLength、minItems/maxItems、items、
// format（date = YYYY-MM-DD、uuid）。
//
// 純 TypeScript、不用 Deno API —— node --experimental-strip-types 也能跑（validate_test.mjs）。

export type Schema = {
  type?: string;
  properties?: Record<string, Schema>;
  required?: string[];
  additionalProperties?: boolean;
  enum?: unknown[];
  minimum?: number;
  maximum?: number;
  exclusiveMinimum?: number;
  minLength?: number;
  maxLength?: number;
  minItems?: number;
  maxItems?: number;
  items?: Schema;
  format?: string;
  description?: string;
};

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

function typeOf(v: unknown): string {
  if (v === null) return "null";
  if (Array.isArray(v)) return "array";
  if (typeof v === "number") return Number.isInteger(v) ? "integer" : "number";
  return typeof v;
}

function check(s: Schema, v: unknown, path: string, out: string[]) {
  if (out.length >= 10) return; // 錯一堆時只回前 10 個，夠模型改了
  const t = typeOf(v);
  if (s.type) {
    const ok = s.type === t || (s.type === "number" && t === "integer");
    if (!ok) {
      out.push(`${path} 要是 ${s.type}，收到 ${t}`);
      return;
    }
  }
  if (s.enum && !s.enum.includes(v)) {
    out.push(`${path} 只能是 ${s.enum.map((x) => JSON.stringify(x)).join(" / ")}`);
    return;
  }
  if (t === "string") {
    const str = v as string;
    // 長度以字元（code point）算，中文、表情符號都算一個
    const len = [...str].length;
    if (s.minLength !== undefined && len < s.minLength) out.push(`${path} 至少 ${s.minLength} 個字`);
    if (s.maxLength !== undefined && len > s.maxLength) out.push(`${path} 最多 ${s.maxLength} 個字（收到 ${len}）`);
    if (s.format === "uuid" && !UUID_RE.test(str)) out.push(`${path} 要是 UUID（例：3f2b…-…）`);
    if (s.format === "date") {
      const d = new Date(str + "T00:00:00Z");
      if (!DATE_RE.test(str) || isNaN(d.getTime()) || d.toISOString().slice(0, 10) !== str) {
        out.push(`${path} 要是日期 YYYY-MM-DD`);
      }
    }
  }
  if (t === "integer" || t === "number") {
    const n = v as number;
    if (!Number.isFinite(n)) out.push(`${path} 不是有效數字`);
    if (s.minimum !== undefined && n < s.minimum) out.push(`${path} 不能小於 ${s.minimum}`);
    if (s.maximum !== undefined && n > s.maximum) out.push(`${path} 不能大於 ${s.maximum}`);
    if (s.exclusiveMinimum !== undefined && n <= s.exclusiveMinimum) out.push(`${path} 要大於 ${s.exclusiveMinimum}`);
  }
  if (t === "array") {
    const arr = v as unknown[];
    if (s.minItems !== undefined && arr.length < s.minItems) out.push(`${path} 至少 ${s.minItems} 筆`);
    if (s.maxItems !== undefined && arr.length > s.maxItems) out.push(`${path} 最多 ${s.maxItems} 筆（收到 ${arr.length}）`);
    if (s.items) arr.forEach((x, i) => check(s.items!, x, `${path}[${i}]`, out));
  }
  if (t === "object") {
    const obj = v as Record<string, unknown>;
    const props = s.properties ?? {};
    for (const k of s.required ?? []) {
      if (obj[k] === undefined || obj[k] === null) out.push(`缺少 ${path === "" ? k : `${path}.${k}`}`);
    }
    for (const [k, val] of Object.entries(obj)) {
      const sub = props[k];
      const p = path === "" ? k : `${path}.${k}`;
      if (!sub) {
        if (s.additionalProperties !== true) out.push(`不認得的欄位 ${p}`);
        continue;
      }
      // 選填欄位給 null 當成沒給
      if (val === null && !(s.required ?? []).includes(k)) continue;
      check(sub, val, p, out);
    }
  }
}

/**
 * 模型常把數字填成字串（"48"）、布林填成 "true"。照 schema 轉成正確型別再檢查 ——
 * 轉得過去的才轉，轉不過去的留給 validateArgs 擋。回傳新物件，不改原本的。
 */
export function coerceArgs(schema: Schema, args: unknown): unknown {
  const go = (s: Schema | undefined, v: unknown): unknown => {
    if (!s || v === null || v === undefined) return v;
    if ((s.type === "integer" || s.type === "number") && typeof v === "string" && /^-?\d+(\.\d+)?$/.test(v.trim())) {
      return Number(v.trim());
    }
    if (s.type === "boolean" && (v === "true" || v === "false")) return v === "true";
    if (s.type === "array" && Array.isArray(v)) return v.map((x) => go(s.items, x));
    if ((s.type === "object" || s.properties) && v && typeof v === "object" && !Array.isArray(v)) {
      return Object.fromEntries(Object.entries(v as Record<string, unknown>).map(([k, x]) => [k, go(s.properties?.[k], x)]));
    }
    return v;
  };
  return go({ ...schema, type: "object" }, args ?? {});
}

/** 回傳錯誤清單；空陣列 = 通過 */
export function validateArgs(schema: Schema, args: unknown): string[] {
  const out: string[] = [];
  check({ ...schema, type: "object" }, args ?? {}, "", out);
  return out;
}

/** 參數的穩定字串（物件鍵排序），算冪等鍵用；confirm / request_id 不算在內 */
export function canonicalArgs(args: Record<string, unknown>): string {
  const norm = (v: unknown): unknown => {
    if (Array.isArray(v)) return v.map(norm);
    if (v && typeof v === "object") {
      return Object.fromEntries(
        Object.keys(v as Record<string, unknown>).sort().map((k) => [k, norm((v as Record<string, unknown>)[k])]),
      );
    }
    return v;
  };
  const { confirm: _c, request_id: _r, ...rest } = args;
  return JSON.stringify(norm(rest));
}

/** 由任意字串算出固定的 UUID（給 LINE 的 X-Line-Retry-Key：同一件事重送，LINE 只發一次） */
export async function uuidFrom(text: string): Promise<string> {
  const buf = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)));
  buf[6] = (buf[6] & 0x0f) | 0x50; // version 5 樣式
  buf[8] = (buf[8] & 0x3f) | 0x80; // RFC 4122 variant
  const h = [...buf.slice(0, 16)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20, 32)}`;
}

export async function sha256Hex(text: string): Promise<string> {
  const buf = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)));
  return [...buf].map((b) => b.toString(16).padStart(2, "0")).join("");
}
