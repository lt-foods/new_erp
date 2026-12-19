// ─────────────────────────────────────────────────────────────────────────────
// line-todo-notify 的邏輯（不碰 Deno 專屬 API，本機用 node --test 就跑得動）。
//
// 一支函式兩種人打（index.ts 只負責把環境變數接進來）：
//   1. LINE 平台 webhook（帶 X-Line-Signature）
//      → 驗簽（LINE_TODO_CHANNEL_SECRET）；驗不過 403。
//      → 只有「看起來像綁定代碼」的文字才交給 line_todo_notify_bind 比對；
//        對中才回一句「綁定完成」。其他訊息一律不回、不記。
//   2. pg_cron（_line_todo_notify_tick，header x-line-note-secret）
//      → line_todo_notify_claim 領要送的 → 組訊息 → push → line_todo_notify_mark 回報。
//
// SQL 端：supabase/migrations/20261219000100_line_todo_notify.sql
// ─────────────────────────────────────────────────────────────────────────────

export const LINE_PUSH_URL = "https://api.line.me/v2/bot/message/push";
export const LINE_REPLY_URL = "https://api.line.me/v2/bot/message/reply";

// LINE 文字訊息上限 5000 字；留點餘裕
export const MAX_MESSAGE_CHARS = 4500;
// 一次 push 最多 5 個訊息物件；LINE 照「收件人數」計則數，不照物件數，所以拆成 5 段不多花則數
export const MAX_MESSAGES_PER_PUSH = 5;
const MAX_COMMENT_CHARS = 80;

export const BIND_OK_TEXT = "綁定完成。之後 LINE 記事本有留言還沒加單時，會傳到這裡提醒你。";

// 代碼格式：XXXX-XXXX-XXXX（連字號、空白可有可無）。不像代碼的文字連資料庫都不送。
const BIND_CODE_RE = /^[A-Za-z0-9]{4}[\s\-－]?[A-Za-z0-9]{4}[\s\-－]?[A-Za-z0-9]{4}$/;

export type Rpc = (fn: string, args: Record<string, unknown>) => Promise<unknown>;

export interface Deps {
  channelSecret: string;       // LINE_TODO_CHANNEL_SECRET
  accessToken: string;         // LINE_TODO_CHANNEL_ACCESS_TOKEN
  cronSecret: string;          // LINE_NOTE_CRON_SECRET
  rpc: Rpc;
  fetch: typeof fetch;
  log?: (msg: string) => void;
}

export interface NotifyItem {
  item_id: number;
  campaign_id: number;
  campaign_name: string | null;
  close_at: string | null;
  customer_close_passed?: boolean;
  commenter_name: string | null;
  text: string | null;
  kind: "A" | "B";
  slot_kind: "daily" | "pre2h" | "pre30m";
}

export interface ClaimRow {
  delivery_id: number;
  retry_key: string;
  line_user_id: string;
  admin_base_url: string;
  items: NotifyItem[];
}

// ── 小工具 ──────────────────────────────────────────────────────────────────

function b64(bytes: ArrayBuffer): string {
  let s = "";
  const u = new Uint8Array(bytes);
  for (let i = 0; i < u.length; i++) s += String.fromCharCode(u[i]);
  return btoa(s);
}

/** 長度相同才逐字比，比完才回答（不提早結束） */
export function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/** X-Line-Signature = Base64(HMAC-SHA256(channel_secret, raw_body))（同 line-webhook 的寫法） */
export async function verifySignature(rawBody: string, signature: string, secret: string): Promise<boolean> {
  if (!secret || !signature) return false;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(rawBody));
  return safeEqual(b64(mac), signature);
}

export function looksLikeBindCode(text: string): boolean {
  return BIND_CODE_RE.test(text.trim());
}

/** 台北時間 12/19(六) 20:00（台灣沒有日光節約，直接 +8） */
export function formatTaipei(iso: string | null): string {
  if (!iso) return "未設定";
  const t = new Date(iso);
  if (isNaN(t.getTime())) return "未設定";
  const d = new Date(t.getTime() + 8 * 3600 * 1000);
  const wd = "日一二三四五六"[d.getUTCDay()];
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getUTCMonth() + 1}/${d.getUTCDate()}(${wd}) ${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}`;
}

// 依「看得到的字」切（表情符號、組合字不會被切成半個）：Intl.Segmenter 沒有就退回 code point。
// 切成半個字元（落單的 surrogate）會讓 LINE 整則拒收、資料庫也存不進去。
const segmenter = typeof Intl !== "undefined" && "Segmenter" in Intl
  ? new (Intl as unknown as { Segmenter: new (l?: string, o?: { granularity: string }) => { segment(s: string): Iterable<{ segment: string }> } })
      .Segmenter(undefined, { granularity: "grapheme" })
  : null;

/**
 * 最多 max 個字（以看得到的字計），超過就截斷加「…」；不會留下半個字元。
 * 另有實際長度硬上限 max×4+40（UTF-16 單位）：一個「字」可以疊上千個符號，
 * 超過上限就改按 code point 切（code point 不會拆開代理對）。
 */
export function safeTruncate(s: string, max: number): string {
  const budget = max * 4 + 40;   // +40：國旗、全家福這類正常組合表情一個就十幾個單位
  const chars = segmenter ? Array.from(segmenter.segment(s), (x) => x.segment) : Array.from(s);
  let out = "";
  let n = 0;
  for (const g of chars) {
    if (n >= max) return out + "…";
    if (out.length + g.length > budget) {
      for (const cp of Array.from(g)) {
        if (out.length + cp.length > budget) break;
        out += cp;
      }
      return out + "…";
    }
    out += g;
    n++;
  }
  return s;
}

function oneLine(s: string | null, max: number): string {
  const t = (s ?? "").replace(/\s+/g, " ").trim();
  if (!t) return "（空白）";
  return safeTruncate(t, max);
}

export function orderEntryUrl(base: string, campaignId: number): string {
  return `${base.replace(/\/+$/, "")}/campaigns/order-entry/?id=${encodeURIComponent(String(campaignId))}&openExternalBrowser=1`;
}

// ── 組訊息 ──────────────────────────────────────────────────────────────────

export interface BuiltMessages {
  texts: string[];      // 一次 push 的文字訊息（最多 5 段）
  shownIds: number[];   // 真的列進去的明細 id；沒列到的不能算「已通知」
}

/**
 * 依團分段（團名、收單時間、每位客人＋原話、加單連結），每段最多 MAX_MESSAGE_CHARS 字，
 * 最多 MAX_MESSAGES_PER_PUSH 段。還放不下的寫「還有 N 則」，而且不算進 shownIds。
 * 沒有東西回 null（不發）。
 */
export function buildMessages(
  items: NotifyItem[],
  baseUrl: string,
  limit: number = MAX_MESSAGE_CHARS,   // 每段字數上限；測試可調小
): BuiltMessages | null {
  if (!items || items.length === 0) return null;

  // 照 SQL 給的順序分團（SQL 已依收單時間排好）
  const groups: { id: number; items: NotifyItem[] }[] = [];
  const byId = new Map<number, { id: number; items: NotifyItem[] }>();
  for (const it of items) {
    let g = byId.get(it.campaign_id);
    if (!g) {
      g = { id: it.campaign_id, items: [] };
      byId.set(it.campaign_id, g);
      groups.push(g);
    }
    g.items.push(it);
  }

  const tailReserve = 80; // 留給最後一段「還有 N 則」那一行
  const texts: string[] = [];
  const shownIds: number[] = [];
  let cur = `【記事本漏單提醒】有 ${items.length} 則留言還沒看到訂單，請確認後加單：`;
  let full = false;

  // 目前這段放得下嗎（最後一段要多留「還有 N 則」的位置）
  const fits = (extra: number) =>
    cur.length + extra + (texts.length === MAX_MESSAGES_PER_PUSH - 1 ? tailReserve : 0) <= limit;
  // 一則連「全新的一段」都放不下（正常不會發生，safeTruncate 有上限）→ 跳過這則，繼續列後面的
  const contHeader = "【記事本漏單提醒】（續）";
  const fitsEmpty = (extra: number) => contHeader.length + extra + tailReserve <= limit;
  // 開下一段；已經 5 段就停
  const nextMessage = (): boolean => {
    if (texts.length + 1 >= MAX_MESSAGES_PER_PUSH) return false;
    texts.push(cur);
    cur = contHeader;
    return true;
  };

  for (const g of groups) {
    if (full) break;
    const first = g.items[0];
    const tag = (g.items.some((x) => x.customer_close_passed) ? "（客人收單已過）" : "")
      + (g.items.some((x) => x.slot_kind === "pre30m")
        ? "（快收單了）"
        : g.items.some((x) => x.slot_kind === "pre2h")
        ? "（收單前 2 小時，再提醒一次）"
        : "");
    const link = `\n加單：${orderEntryUrl(baseUrl, g.id)}`;
    const head = (cont: boolean) =>
      `\n\n■ ${oneLine(first.campaign_name, 40)}${cont ? "（續）" : ""}\n收單：${formatTaipei(first.close_at)}${tag}`;

    let inCur = false;     // 這團在目前這段已經有標題
    let anyShown = false;  // 這團前面已經列過（換段時標「續」）
    for (const it of g.items) {
      const line = commentLine(it);
      if (!fitsEmpty(head(true).length + line.length + link.length)) continue; // 不算列出，下次照樣不會列，但不擋後面
      const h = inCur ? "" : head(anyShown);
      if (fits(h.length + line.length + link.length)) {
        cur += h + line;
      } else {
        // 這段放不下：收掉（這團有放東西就補上連結），開下一段
        if (inCur) cur += link;
        inCur = false;
        if (!nextMessage()) { full = true; break; }
        const h2 = head(anyShown);
        if (!fits(h2.length + line.length + link.length)) continue; // 保險：理論上 fitsEmpty 已擋掉
        cur += h2 + line;
      }
      inCur = true;
      anyShown = true;
      shownIds.push(it.item_id);
    }
    if (inCur) cur += link;
  }

  const rest = items.length - shownIds.length;
  if (rest > 0) cur += `\n\n…還有 ${rest} 則沒列出，下一次提醒會再列，也可到後台「LINE 記事本 → 留言加單」查看。`;
  texts.push(cur);
  return { texts, shownIds };
}

function commentLine(it: NotifyItem): string {
  const mark = it.kind === "B" ? "［可能是要下單］" : "";
  const who = (it.commenter_name ?? "").trim() ? oneLine(it.commenter_name, 20) : "（沒有名字）";
  return `\n・${who}：${oneLine(it.text, MAX_COMMENT_CHARS)}${mark}`;
}

// ── 推播 ────────────────────────────────────────────────────────────────────

/** LINE 回的狀態 → 成功／可重試／放棄 */
export function classifyPush(status: number, headers: Headers): "ok" | "retry" | "permanent" {
  if (status >= 200 && status < 300) return "ok";
  // 409 + x-line-accepted-request-id：同一把 retry key 之前已經收下了 → 算成功，不重送
  if (status === 409 && headers.get("x-line-accepted-request-id")) return "ok";
  if (status === 429 || status >= 500) return "retry";
  return "permanent";
}

export async function runTick(deps: Deps): Promise<{ sent: number; failed: number; skipped: number }> {
  const rows = (await deps.rpc("line_todo_notify_claim", {})) as ClaimRow[];
  let sent = 0, failed = 0, skipped = 0;
  for (const row of rows ?? []) {
    const built = buildMessages(row.items ?? [], row.admin_base_url);
    if (built === null) {
      // 排進去的留言都被刪掉了：沒有東西可送，當作完成
      await deps.rpc("line_todo_notify_mark", { p_delivery_id: row.delivery_id, p_ok: true, p_shown_item_ids: [] });
      skipped++;
      continue;
    }
    if (!deps.accessToken) {
      await deps.rpc("line_todo_notify_mark", {
        p_delivery_id: row.delivery_id, p_ok: false,
        p_error: "函式沒有設定 LINE_TODO_CHANNEL_ACCESS_TOKEN", p_permanent: false,
      });
      failed++;
      continue;
    }
    let verdict: "ok" | "retry" | "permanent";
    let accepted409 = false;
    let err = "";
    try {
      const res = await deps.fetch(LINE_PUSH_URL, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": `Bearer ${deps.accessToken}`,
          "X-Line-Retry-Key": row.retry_key,
        },
        body: JSON.stringify({
          to: row.line_user_id,
          messages: built.texts.map((text) => ({ type: "text", text })),
        }),
      });
      verdict = classifyPush(res.status, res.headers);
      // 409＝同一把 retry key 之前已收下；但那一次實際列了哪幾則不知道（重試前內容可能變了），
      // 所以回報空清單：全部當「沒列出」，下個時段重列。寧可重複一次，不可漏。
      accepted409 = res.status === 409 && verdict === "ok";
      if (verdict !== "ok") err = `LINE ${res.status}: ${safeTruncate(await res.text(), 300)}`;
    } catch (e) {
      verdict = "retry";
      err = `連線失敗：${safeTruncate(String((e as Error)?.message ?? e), 300)}`;
    }
    if (verdict === "ok") {
      await deps.rpc("line_todo_notify_mark", {
        p_delivery_id: row.delivery_id, p_ok: true, p_shown_item_ids: accepted409 ? [] : built.shownIds,
      });
      sent++;
    } else {
      await deps.rpc("line_todo_notify_mark", {
        p_delivery_id: row.delivery_id, p_ok: false, p_error: err, p_permanent: verdict === "permanent",
      });
      failed++;
    }
  }
  return { sent, failed, skipped };
}

// ── webhook ─────────────────────────────────────────────────────────────────

interface LineEvent {
  type?: string;
  replyToken?: string;
  source?: { type?: string; userId?: string };
  message?: { type?: string; text?: string };
}

export async function handleWebhook(rawBody: string, deps: Deps): Promise<number> {
  let events: LineEvent[] = [];
  try {
    events = (JSON.parse(rawBody)?.events ?? []) as LineEvent[];
  } catch {
    return 0;
  }
  let bound = 0;
  for (const ev of events) {
    if (ev.type !== "message" || ev.message?.type !== "text") continue;
    if (ev.source?.type !== "user" || !ev.source.userId) continue;
    const text = ev.message.text ?? "";
    if (!looksLikeBindCode(text)) continue; // 不像代碼：不回、不記、不送資料庫
    const ok = await deps.rpc("line_todo_notify_bind", { p_line_user_id: ev.source.userId, p_code: text.trim() });
    if (ok !== true) continue;           // 錯代碼／過期／用過：一樣不回
    bound++;
    if (ev.replyToken && deps.accessToken) {
      try {
        await deps.fetch(LINE_REPLY_URL, {
          method: "POST",
          headers: { "Content-Type": "application/json", "Authorization": `Bearer ${deps.accessToken}` },
          body: JSON.stringify({ replyToken: ev.replyToken, messages: [{ type: "text", text: BIND_OK_TEXT }] }),
        });
      } catch {
        // 綁定已經成功，回覆失敗不影響
      }
    }
  }
  return bound;
}

// ── 入口 ────────────────────────────────────────────────────────────────────

export async function handleRequest(req: Request, deps: Deps): Promise<Response> {
  const log = deps.log ?? ((m: string) => console.error(m));
  if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
  const rawBody = await req.text();

  const signature = req.headers.get("x-line-signature");
  if (signature !== null) {
    if (!deps.channelSecret) {
      log("line-todo-notify: 沒有設定 LINE_TODO_CHANNEL_SECRET");
      return new Response("not configured", { status: 503 });
    }
    if (!(await verifySignature(rawBody, signature, deps.channelSecret))) {
      return new Response("bad signature", { status: 403 });
    }
    try {
      await handleWebhook(rawBody, deps);
    } catch (e) {
      log(`line-todo-notify: webhook 處理失敗：${String((e as Error)?.message ?? e)}`);
    }
    // LINE 只要 200；後台按 Verify 時 events 是空的也要 200
    return new Response("ok", { status: 200 });
  }

  const cron = req.headers.get("x-line-note-secret") ?? "";
  if (!deps.cronSecret || !safeEqual(cron, deps.cronSecret)) {
    return new Response("unauthorized", { status: 401 });
  }
  let action = "";
  try {
    action = JSON.parse(rawBody || "{}")?.action ?? "";
  } catch {
    // 落到下面的 400
  }
  if (action !== "tick") return new Response("bad request", { status: 400 });
  try {
    const r = await runTick(deps);
    return new Response(JSON.stringify(r), { status: 200, headers: { "Content-Type": "application/json" } });
  } catch (e) {
    log(`line-todo-notify: tick 失敗：${String((e as Error)?.message ?? e)}`);
    return new Response("tick failed", { status: 500 });
  }
}

/** 用 service_role 直接打 PostgREST 的 /rpc（不另外載 supabase-js） */
export function makeRpc(supabaseUrl: string, serviceKey: string, f: typeof fetch): Rpc {
  const base = supabaseUrl.replace(/\/+$/, "");
  return async (fn, args) => {
    const res = await f(`${base}/rest/v1/rpc/${fn}`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "apikey": serviceKey,
        "Authorization": `Bearer ${serviceKey}`,
      },
      body: JSON.stringify(args),
    });
    const body = await res.text();
    if (!res.ok) throw new Error(`rpc ${fn} 失敗 ${res.status}: ${body.slice(0, 300)}`);
    return body ? JSON.parse(body) : null;
  };
}
