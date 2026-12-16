// @ts-nocheck — JS 移植，不做型別檢查
// ⚠ 這是 tools/line-note-scraper/src/line.mjs 的 Deno 版（Edge Function 用）。
// 差異：linejs 走 jsr、不用檔案 storage（憑證在 line_note_accounts 的
//       auth_token / refresh_token / token_expire —— 三個都要存，只存 access token
//       等於每 7 天就要人重新掃一次 QR，見 20260920000000）、
// 圖片只收 Uint8Array。REST 探測 / 解析 / 發文邏輯要跟 tools 那邊保持一致，改一邊記得改另一邊。
//
// 記事本不是 Thrift，是 LINE 內部的 JSON REST（myhome / square-note）：
//   群組  GET https://<host>/mh/api/v57/post/list.json?homeId=<c…>&sourceType=TALKROOM
//   社群  GET https://<host>/sn/api/v57/post/list.json?homeId=<m…或 s…>
//   留言  GET …/comment/getList.json?homeId=&contentId=<postId>[&scrollId=]
// 沒有 wire trace，所以 host / 路徑前綴 / channel 都做了候選清單，第一個回 code 0 的就記住。
// ⚠ 不要改用 linejs 內建的 timeline.createPost/listPost —— 它把網址寫死成 legy.line-apps.com
// （LEGY 加密閘道，不吃純 HTTPS JSON），直接 fetch failed。
// deno-lint-ignore-file no-explicit-any

import { loginWithAuthToken, loginWithQR } from "jsr:@evex/linejs@3.5.0";
import { MemoryStorage } from "jsr:@evex/linejs@3.5.0/storage";

export const DEFAULT_DEVICE = Deno.env.get("LINE_DEVICE") || "ANDROIDSECONDARY";

/**
 * 一整組登入憑證。**三個都要存**：
 * - accessToken：打 API 用的，LINE 給 **7 天**就過期
 * - refreshToken：換新 access token 用的，**一年**
 * - expire：access token 到期的 epoch 秒（純參考，linejs 不靠它判斷）
 *
 * 只存 accessToken 的後果見 20260920000000 的檔頭：每 7 天整組停擺、要人重新掃 QR。
 */
export type LineCredential = {
  accessToken: string;
  refreshToken?: string | null;
  expire?: number | null;
};

/** token 換新時回報（accessToken / refreshToken / expire 各自來，拿到哪個就存哪個） */
export type CredentialSink = (patch: Partial<LineCredential>) => void;

/**
 * MemoryStorage + 「有人寫 refreshToken / expire 就通知我」。
 *
 * linejs 的 tryRefreshToken 會把輪替後的 refreshToken 寫回 storage —— Edge Function 用的是
 * MemoryStorage，不接這條線那把新的就跟著 invocation 一起蒸發，下次拿舊的去 refresh 會被拒。
 */
export class PersistingStorage extends MemoryStorage {
  onCredential: CredentialSink | null = null;
  /** E2EE 金鑰有變（登入時 LINE 交過來、或 linejs 自己找回來）就通知我，整包給 */
  onE2EE: ((keys: Record<string, string>) => void) | null = null;
  /** 目前手上的 e2eeKeys:*（讀加密群組聊天要用，20261101000150） */
  e2ee: Record<string, string> = {};
  /** 登入時我們自己餵進去的值，回音不用再存一次 */
  seeded: Record<string, unknown> = {};

  /** 把 DB 裡存的金鑰塞回來（不觸發 onE2EE） */
  async seedE2EE(keys: Record<string, unknown> | null | undefined) {
    for (const [k, v] of Object.entries(keys ?? {})) {
      if (!k.startsWith("e2eeKeys:") || typeof v !== "string") continue;
      this.e2ee[k] = v;
      await super.set(k, v);
    }
  }

  override async set(key: string, value: any): Promise<void> {
    await super.set(key, value);
    if (key.startsWith("e2eeKeys:") && typeof value === "string") {
      if (this.e2ee[key] !== value) {
        this.e2ee[key] = value;
        this.onE2EE?.({ ...this.e2ee });
      }
      return;
    }
    if (this.seeded[key] === value) return;
    if (key === "refreshToken" && typeof value === "string" && value) this.onCredential?.({ refreshToken: value });
    else if (key === "expire" && typeof value === "number") this.onCredential?.({ expire: value });
  }
}

/** 從跑起來的 client 身上把現在這組憑證撿出來（登入完、refresh 完都用這支對帳） */
export async function readCredential(client: any): Promise<LineCredential> {
  const st = client?.base?.storage;
  const get = async (k: string) => { try { return st ? await st.get(k) : undefined; } catch { return undefined; } };
  const refreshToken = await get("refreshToken");
  const expire = await get("expire");
  return {
    accessToken: String(client?.base?.authToken ?? ""),
    refreshToken: typeof refreshToken === "string" && refreshToken ? refreshToken : null,
    expire: typeof expire === "number" ? expire : null,
  };
}

const CHANNEL_IDS = {
  HOME: "1341209850",
  TIMELINE: "1341209950",
  NOTE: "1655599932",
  SQUARE_NOTE: "1657618623",
};

export function log(verbose: any, ...args: any[]) {
  if (verbose) console.log("[line-notes]", ...args);
}

/**
 * 用存在 DB 的憑證登入（每次 Edge Function 冷啟動都會做一次，只有一趟 getProfile）。
 *
 * ⚠ 一定要把 refreshToken 一起傳進來。access token 只有 7 天，過期後 linejs 會在
 * request 層攔下 `MUST_REFRESH_V3_TOKEN` 自動換新再重送 —— 但**只有 storage 裡有
 * refreshToken 才會走那條路**，沒有就直接把錯誤丟出來（就是
 * `Request internal failed, getProfile(/S4) -> {"code":"MUST_REFRESH_V3_TOKEN"…}`
 * 那句，看起來像掉線，其實是到期沒得換）。
 *
 * onCredential 會在 token 換新時被呼叫（cold start 那趟 getProfile 就可能觸發，
 * 所以 sink 必須在 loginWithAuthToken **之前**掛好）。LINE 會輪替 refreshToken，
 * 換到新的沒寫回 DB＝下次拿舊的去換會被拒，等於又要重新掃 QR。
 */
/**
 * 餵給 linejs 的 `fetch`（Thrift 與記事本 REST 都走它）：連線瞬斷時重試。
 *
 * 對 LINE 的 HTTP/2 連線常被對方收掉，下一個請求就直接
 * `error sending request … client error (SendRequest): connection error: stream closed
 * because of a broken pipe`（160ms 內失敗、job 標 failed）。2026-10-07 一天 608 支 job 有 94 支
 * 這樣死掉。原本只重打一次；11/17、11/18 早上各有 8 篇發文是「重打那一次也斷」才失敗的，
 * 所以最多打 FETCH_ATTEMPTS 趟。只對「送不出去」的錯誤重試；HTTP 回了什麼、逾時中止都原樣丟回去。
 */
const TRANSIENT_FETCH_RE = /error sending request|stream closed|broken pipe|connection (reset|closed|error)|ECONNRESET|EPIPE/i;
const FETCH_ATTEMPTS = 3;

/**
 * linejs 的加密閘道（LEGY /enc）一律關掉，Thrift 直接走 TLS 打 legy.line-apps.com。
 *
 * linejs 預設（"auto"）會把帶 JWT 的 talk 請求（登入那趟 getProfile /S4 等）包成加密信封
 * 打 https://gf.line.naver.jp/enc。LINE 在 2026-11-18 把那個閘道收掉了（11/12 起一台一台收，
 * 所以前幾天是早上偶爾一波、11/18 中午後全滅）：不管誰打、打哪個 IP 都回空的 404
 * （`server: legy`，連線上第一個請求另帶 `x-lcr: 386`），linejs 讀不到 Thrift 就丟
 * `Request internal failed: status=404 headers=[["server","legy"]…] body=<>`，
 * 8 個帳號連登入都過不了 —— 一個下午 126 則分享、29 則推廣文、120 則結單提醒沒發。
 * 不是帳號掉線、不是 IPv6、換主機名／釘 IP 都沒用（當天第一版修法就是釘 IPv4 主機名，白做）。
 * 上游：evex-dev/linejs#280；LINE 自己的加密報告也寫了傳輸層已從 LEGY 加密改成 TLS。
 * ⚠ 出事期間不要叫人重新掃 QR：登不進去，還會把手上還能用的 token 登出。
 */
const LINE_LEGY = { encrypted: false } as const;

export function retryingFetch(_verbose = false) {
  return async (info: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    // body 是串流，送過一次就沒了：每一趟都從這份原稿 clone，最後一趟才用掉原稿
    const spare = new Request(info, init);
    for (let i = 1; ; i++) {
      const last = i >= FETCH_ATTEMPTS;
      try {
        return await globalThis.fetch(last ? spare : spare.clone());
      } catch (e) {
        const msg = String((e as any)?.message ?? e);
        const name = (e as any)?.name;
        if (last || name === "AbortError" || name === "TimeoutError" || !TRANSIENT_FETCH_RE.test(msg)) throw e;
        log(true, `fetch 瞬斷，重試（第 ${i} 趟）：${msg.slice(0, 160)}`);
        await new Promise((r) => setTimeout(r, 150 * i));
      }
    }
  };
}

export async function clientFromToken(
  cred: string | LineCredential,
  opts: {
    device?: string; onCredential?: CredentialSink; verbose?: boolean;
    e2eeKeys?: Record<string, unknown> | null; onE2EE?: (keys: Record<string, string>) => void;
  } = {},
): Promise<any> {
  const c: LineCredential = typeof cred === "string" ? { accessToken: cred } : cred;
  if (!c.accessToken) throw new Error("沒有登入 token");

  const storage = new PersistingStorage();
  storage.seeded = { refreshToken: c.refreshToken ?? undefined, expire: c.expire ?? undefined };
  storage.onCredential = opts.onCredential ?? null;
  await storage.seedE2EE(opts.e2eeKeys);
  storage.onE2EE = opts.onE2EE ?? null;

  const client = await loginWithAuthToken({
    accessToken: c.accessToken,
    ...(c.refreshToken ? { refreshToken: c.refreshToken } : {}),
    ...(typeof c.expire === "number" ? { expire: c.expire } : {}),
  }, { device: opts.device ?? DEFAULT_DEVICE, storage, fetch: retryingFetch(opts.verbose), legy: LINE_LEGY });

  client.base.on("update:authtoken", (t: string) => opts.onCredential?.({ accessToken: t }));
  // 上面那行掛得再快也趕不上 loginWithAuthToken 裡面 ready() 觸發的那次 refresh，
  // 所以回來再對一次 —— 沒換過就是 no-op。
  if (client.base.authToken && client.base.authToken !== c.accessToken) {
    opts.onCredential?.({ accessToken: client.base.authToken });
  }
  return client;
}

/**
 * 掃 QR 登入。QR 網址 / PIN 透過 callback 回報（寫進 DB 給後台顯示）。
 * 有 deadline：Edge Function 有時限，掃太慢就放棄，帳號標 error 請使用者再按一次。
 */
export async function loginByQr(opts: {
  onQr: (url: string) => Promise<void> | void;
  onPin: (pin: string) => Promise<void> | void;
  deadlineMs: number;
  device?: string;
}): Promise<any> {
  const login = loginWithQR(
    { onReceiveQRUrl: opts.onQr, onPincodeRequest: opts.onPin },
    // PersistingStorage：登入時 LINE 交過來的 E2EE 私鑰會留在 storage.e2ee，呼叫端用 readE2EEKeys 撿走存 DB
    { device: opts.device ?? DEFAULT_DEVICE, storage: new PersistingStorage(), fetch: retryingFetch(), legy: LINE_LEGY },
  );
  const timeout = new Promise<never>((_, reject) =>
    setTimeout(() => reject(new Error("等太久沒掃 QR，請回後台再按一次「登入」")), opts.deadlineMs));
  return await Promise.race([login, timeout]);
}

/** client 手上的 E2EE 金鑰（沒有就回空物件） */
export function readE2EEKeys(client: any): Record<string, string> {
  const st = client?.base?.storage;
  return st instanceof PersistingStorage ? { ...st.e2ee } : {};
}

// ── 群組聊天室（廠商不發記事本、新品直接貼聊天的那幾家，20261101000150） ──────────────

const CONTENT_TYPE_NAMES: Record<number, string> = { 0: "NONE", 1: "IMAGE", 2: "VIDEO", 3: "AUDIO", 7: "STICKER", 14: "FILE" };
export function chatContentType(m: any): string {
  const t = m?.contentType;
  return typeof t === "number" ? (CONTENT_TYPE_NAMES[t] ?? String(t)) : String(t ?? "");
}

/**
 * 讀一個群組（c…）近 sinceMs 之後的訊息，舊→新排好，文字訊息順手解密。
 * 先 getRecentMessagesV2 拿最新一批，不夠舊再用 getPreviousMessagesV2WithRequest 往回翻。
 * 解不開的（沒有 E2EE 金鑰、群組金鑰拿不到）text 留 null、在 _decErr 寫原因，不整批失敗。
 */
export async function listChatMessages(
  client: any, chatMid: string, opts: { sinceMs: number; max?: number; verbose?: boolean },
): Promise<any[]> {
  const max = opts.max ?? 1000;
  const pageSize = 200;
  const asList = (r: any) => (Array.isArray(r) ? r : (r?.messages ?? r?.messageBoxV2Messages ?? []));
  const all: any[] = asList(await client.base.talk.getRecentMessagesV2({ messageBoxId: chatMid, messagesCount: pageSize } as any));
  const oldestOf = (list: any[]) => list.reduce((a: any, m: any) => (!a || Number(m.createdTime) < Number(a.createdTime) ? m : a), null);
  let oldest = oldestOf(all);
  let lastLen = -1;
  while (oldest && Number(oldest.createdTime) > opts.sinceMs && all.length < max && all.length !== lastLen) {
    lastLen = all.length;
    const page = asList(await client.base.talk.getPreviousMessagesV2WithRequest({
      request: {
        messageBoxId: chatMid,
        endMessageId: { deliveredTime: Number(oldest.deliveredTime ?? oldest.createdTime), messageId: Number(oldest.id) },
        messagesCount: pageSize, withReadCount: false, receivedOnly: false,
      },
      syncReason: 1,
    } as any));
    const seen = new Set(all.map((m: any) => String(m.id)));
    for (const m of page) if (!seen.has(String(m.id))) all.push(m);
    oldest = oldestOf(all);
    log(opts.verbose, `chat ${chatMid}: +${page.length} → ${all.length}`);
  }
  const msgs = all.filter((m: any) => Number(m.createdTime) >= opts.sinceMs)
    .sort((a: any, b: any) => Number(a.createdTime) - Number(b.createdTime));
  for (const m of msgs) {
    if (m.from == null && m.from_ != null) m.from = m.from_;
    if (chatContentType(m) !== "NONE" || !Array.isArray(m.chunks) || !m.chunks.length) continue;
    try { await client.base.e2ee.decryptE2EEMessage(m); }
    catch (e) { m.text = null; m._decErr = String((e as any)?.message ?? e).slice(0, 200); }
  }
  return msgs;
}

/**
 * 把聊天訊息併成「一篇」：同一個人連著發、間隔 ≤ gapMs；已經有圖也有字之後，
 * 種類一換（圖→字、字→圖）就是下一篇（廠商常見「圖圖字 / 圖圖字」或「字圖圖 / 字圖圖」）。
 * 只收文字與圖片，貼圖、檔案、分享卡片都略過。
 */
export function groupChatPosts(msgs: any[], opts: { gapMs?: number; maxPerPost?: number } = {}) {
  const gapMs = opts.gapMs ?? 10 * 60_000;
  const maxPer = opts.maxPerPost ?? 12;
  const groups: any[][] = [];
  let cur: any[] = [];
  const kind = (m: any) => (chatContentType(m) === "IMAGE" ? "img" : "txt");
  for (const m of msgs) {
    const ct = chatContentType(m);
    if (ct !== "NONE" && ct !== "IMAGE") continue;
    if (ct === "NONE" && !String(m.text ?? "").trim()) continue;
    const prev = cur[cur.length - 1];
    const hasBoth = cur.some((x) => kind(x) === "img") && cur.some((x) => kind(x) === "txt");
    const split = !prev || String(prev.from) !== String(m.from) ||
      Number(m.createdTime) - Number(prev.createdTime) > gapMs ||
      cur.length >= maxPer || (hasBoth && kind(prev) !== kind(m));
    if (split && cur.length) { groups.push(cur); cur = []; }
    cur.push(m);
  }
  if (cur.length) groups.push(cur);
  return groups.map((g) => ({
    postId: `chat:${g[0].id}`,
    authorMid: g[0].from ? String(g[0].from) : null,
    createdAt: new Date(Number(g[0].createdTime)).toISOString(),
    updatedAt: new Date(Number(g[g.length - 1].createdTime)).toISOString(),
    text: g.filter((m) => kind(m) === "txt").map((m) => String(m.text).trim()).join("\n\n").slice(0, 8000),
    images: g.filter((m) => kind(m) === "img"),
    undecrypted: g.filter((m) => m._decErr).length,
  }));
}

/** 下載聊天室的一張圖（加密的走 E2EE 解密；官方帳號那種帶 DOWNLOAD_URL 的直接抓） */
export async function downloadChatImage(client: any, m: any): Promise<{ bytes: Uint8Array; type: string }> {
  let blob: Blob | null = null;
  const meta = m.contentMetadata ?? {};
  if (meta.DOWNLOAD_URL) {
    const r = await fetch(meta.DOWNLOAD_URL);
    if (!r.ok) throw new Error(`DOWNLOAD_URL ${r.status}`);
    blob = await r.blob();
  } else if (Array.isArray(m.chunks) && m.chunks.length) {
    blob = await client.base.obs.downloadMediaByE2EE(m);
  } else {
    blob = await client.base.obs.downloadMessageData({ messageId: String(m.id), isSquare: false });
  }
  if (!blob) throw new Error("下載失敗");
  const bytes = new Uint8Array(await blob.arrayBuffer());
  const type = bytes[0] === 0x89 && bytes[1] === 0x50 ? "image/png"
    : bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[8] === 0x57 ? "image/webp"
    : bytes[0] === 0x47 && bytes[1] === 0x49 ? "image/gif" : "image/jpeg";
  return { bytes, type };
}

export function whoami(client: any) {
  const p = client.base.profile ?? {};
  return { mid: p.mid as string, displayName: p.displayName as string };
}

/** 加入中的群組（c…）、社群（s…）與社群聊天室（m…）。 */
export async function listHomes(client: any, verbose = false, diag: Record<string, unknown> = {}) {
  const homes: { kind: string; homeId: string; name: string; squareMid?: string }[] = [];
  // 群組被別人拉進去時只是「邀請」，要接受才算加入；client.fetchJoinedChats() 只回已加入的，
  // 所以店家把小幫手拉進群組後清單永遠看不到（2026-09-25「加了三群但是看不到」）。
  // 這裡順手接受邀請 —— 被拉進去就是要它進去，接受失敗的也照樣列出來。
  try {
    const all = await client.base.talk.getAllChatMids({
      request: { withMemberChats: true, withInvitedChats: true },
      syncReason: "INTERNAL",
    });
    const member: string[] = [...(all?.memberChatMids ?? [])];
    diag.member_chats = member.length;
    diag.invited_chats = (all?.invitedChatMids ?? []).length;
    for (const mid of all?.invitedChatMids ?? []) {
      try {
        await client.base.talk.acceptChatInvitation({ request: { reqSeq: 0, chatMid: mid } });
        log(true, "已接受群組邀請:", mid);
      } catch (e) {
        log(true, `acceptChatInvitation(${mid}) failed:`, (e as any)?.message ?? e);
        diag.accept_error = String((e as any)?.message ?? e).slice(0, 300);
      }
      member.push(mid);
    }
    // getChats 一次最多 100 個（超過回 INVALID_LENGTH，parameterMap.LIMIT=100），而且整批失敗 ——
    // 2026-11-01 高麗菜包身上 186 個聊天，群組一個都列不出來、只剩社群。分批查，單批失敗不拖累其他批。
    for (let i = 0; i < member.length; i += 50) {
      try {
        const { chats } = await client.base.talk.getChats({ chatMids: member.slice(i, i + 50) });
        for (const c of chats ?? []) {
          const mid = String(c.chatMid ?? "");
          if (c.type === "GROUP" || c.type === 0 || mid.startsWith("c")) {
            homes.push({ kind: "group", homeId: mid, name: c.chatName ?? "" });
          }
        }
      } catch (e) {
        log(true, `getChats(${i}~${i + 49}) failed:`, (e as any)?.message ?? e);
        diag.chats_error = String((e as any)?.message ?? e).slice(0, 300);
      }
    }
  } catch (e) {
    log(true, "fetch chats failed:", (e as any)?.message ?? e);
    diag.chats_error = String((e as any)?.message ?? e).slice(0, 300);
  }
  try {
    const squares = await client.fetchJoinedSquares();
    for (const s of squares) homes.push({ kind: "square", homeId: s.raw?.mid, name: s.raw?.name ?? "" });
  } catch (e) {
    log(true, "fetchJoinedSquares failed:", (e as any)?.message ?? e);
    diag.squares_error = String((e as any)?.message ?? e).slice(0, 300);
  }
  // 社群裡的子群（子聊天室，m…）。getJoinedSquareChats 在 /SQ1 一律回 NOT_IMPLEMENTED，
  // 子群從來沒抓到過（2026-09-25「加了三群但是看不到」，那三群是子群）。
  // 改從自己的事件流撈「加入了哪個聊天室」；主聊天室（SQUARE_DEFAULT）就是社群本身，
  // 已經以 s… 列出，略過；一對一的也不是群。
  try {
    const seen = new Set<string>();
    const squareName = new Map(homes.filter((h) => h.kind === "square").map((h) => [h.homeId, h.name]));
    let token = "";
    for (let page = 0; page < 10; page++) {
      const r = await client.base.square.fetchMyEvents({ limit: 200, ...(token ? { continuationToken: token } : {}) });
      for (const e of r?.events ?? []) {
        const c = e?.payload?.notifiedCreateSquareChatMember?.chat;
        if (!c?.squareChatMid || seen.has(c.squareChatMid)) continue;
        seen.add(c.squareChatMid);
        if (c.type === "SQUARE_DEFAULT" || c.type === 4 || c.type === "ONE_ON_ONE" || c.type === 3) continue;
        if (c.state !== undefined && c.state !== "ALIVE" && c.state !== 0) continue;
        // 退出的社群不列（事件流不會告訴我們退出了子群，至少社群要還在）
        if (!squareName.has(c.squareMid)) continue;
        homes.push({ kind: "square_chat", homeId: c.squareChatMid, name: `${squareName.get(c.squareMid)} › ${c.name ?? ""}`, squareMid: c.squareMid });
      }
      token = r?.continuationToken ?? "";
      if (!token) break;
    }
    diag.square_chats = seen.size;
  } catch (e) {
    log(true, "fetchMyEvents failed:", (e as any)?.message ?? e);
    diag.square_chats_error = String((e as any)?.message ?? e).slice(0, 300);
  }
  return homes;
}

// ── 記事本 REST ────────────────────────────────────────────────────────────

function prefixCandidates(homeId) {
  const forced = Deno.env.get("LINE_NOTE_PREFIX");
  if (forced) return [forced];
  const first = String(homeId)[0];
  if (first === "s" || first === "m") return ["/sn", "/mh", "/ext/note/nt"];
  return ["/mh", "/ext/note/nt"];
}

function hostCandidates(client) {
  const forced = Deno.env.get("LINE_NOTE_HOST");
  if (forced) return [forced];
  const ep = client.base.request?.endpoint;
  return [...new Set([ep, "gw.line.naver.jp", "ga2.line.naver.jp"].filter(Boolean))];
}

function channelCandidates(homeId) {
  const forced = Deno.env.get("LINE_NOTE_CHANNEL");
  if (forced) return [forced];
  const first = String(homeId)[0];
  return first === "s" || first === "m"
    ? [CHANNEL_IDS.SQUARE_NOTE, CHANNEL_IDS.HOME, CHANNEL_IDS.TIMELINE, CHANNEL_IDS.NOTE]
    : [CHANNEL_IDS.HOME, CHANNEL_IDS.NOTE, CHANNEL_IDS.TIMELINE, CHANNEL_IDS.SQUARE_NOTE];
}

// ⚠ channel token 是「這個帳號 × 這個 channel」的，**一定要依 client 分開存**。
// 這份模組在 Edge Function 裡跨請求活著，而 line-note-worker 同一個 tick 會依序跑好幾個
// 帳號的 job：之前只用 channelId 當 key，先跑的帳號把 token 放進去，後跑的帳號就拿別人的
// channel token 配自己的 x-line-access 去打 → 記事本 API 整排回 401「發生暫時性錯誤」/
// 「正在更新用戶認證…」（2026-10-07 小幫手三個社群的讀留言全掛，同 tick 前一支是小幫手99號）。
// WeakMap 跟著 client 走：client 換掉（重新登入 / isolate 回收）快取自然跟著消失。
const tokenCache = new WeakMap();
function tokensFor(client) {
  let m = tokenCache.get(client);
  if (!m) { m = new Map(); tokenCache.set(client, m); }
  return m;
}
/** 拿到 401/403 時丟掉這個 client 的該 channel token，下一次重新 issue */
function forgetChannelToken(client, channelId) {
  tokenCache.get(client)?.delete(channelId);
}
async function channelToken(client, channelId, verbose) {
  const cache = tokensFor(client);
  if (cache.has(channelId)) return cache.get(channelId);
  let token;
  try {
    const r = await client.base.channel.approveChannelAndIssueChannelToken({ channelId });
    token = r?.channelAccessToken ?? r?.token;
  } catch (e) {
    log(verbose, `approveChannelAndIssueChannelToken(${channelId}) failed:`, e?.message ?? e);
  }
  if (!token) {
    const r = await client.base.channel.issueChannelToken({ channelId });
    token = r?.token ?? r?.channelAccessToken;
  }
  if (!token) throw new Error(`no channel token for ${channelId}`);
  cache.set(channelId, token);
  return token;
}

// 2026-12-16 起帶照片發文回 code=117「請將LINE更新至最新版本」。當下以為是 linejs 預設的 appVersion 太舊，
// 給 post/create、post/update、照片上傳換了新版本號（#1200、#1201）—— 都沒用，真正原因在照片的存放區
// （見下面 uploadNoteImage）。版本號留著沒拿掉：新存放區＋新版本號是實測發得出去的組合，沒有單獨驗過舊版本號。
const NOTE_POST_APP_VERSION = Deno.env.get("LINE_NOTE_APP_VERSION") || "26.19.2";

// 依 client.base.request（從不被改動）算出換成 appVersion 後的 user-agent／x-line-application。
// systemType = "裝置\t版本\t系統名\t系統版本"，只換第二欄；user-agent 裡第一個符合的同一個版本號一起換。
function versionedAgent(client, appVersion) {
  const { userAgent, systemType } = client.base.request;
  const parts = String(systemType).split("\t");
  const oldVersion = parts[1];
  if (!appVersion || !oldVersion) return { userAgent, systemType };
  parts[1] = appVersion;
  return { userAgent: String(userAgent).replace(oldVersion, () => appVersion), systemType: parts.join("\t") };
}

// 2026-12-16 #1200 只換 post/create、post/update 的版本號，實測帶照片仍 code=117；改為照片上傳也換。
// linejs 的 timeline.uploadNoteMedia 用 timeline.timelineHeaders（initTimeline 第一次呼叫時以舊版建好並快取，
// 同 client 共用），所以這裡不呼叫它、也不去改 timelineHeaders（改了會影響同 client 其他請求／並行上傳），
// 而是逐行照 linejs 3.5.0 的 uploadNoteMedia＋#uploadObjNhn 自己送，只是標頭用複製出來的新物件。
// ⚠ 不動 client.base.request（登入／thrift 照舊）。
export async function uploadNoteImageWithVersion(client, data: Blob) {
  const tl = client.base.timeline;
  await tl.initTimeline(); // 取得 timelineToken、timelineHeaders（只讀，不改）
  // 原版用 md5(`${mid}-${Date.now()}`)；objId 只是用戶端自選的唯一值（32 位 hex），
  // Edge 上不依賴 node:crypto，改用 randomUUID 去掉橫線（同樣 32 位 hex，且同毫秒也不會撞）。
  const oid = crypto.randomUUID().replaceAll("-", "");
  const type = "image"; // 原版：video 才是 mp4，這裡只上傳圖片
  const params = { name: `${oid}.jpg`, oid, type, ver: "2.0" };
  const contentType = "image/jpeg"; // 原版寫死，不看 Blob 的 type
  const body = new Blob([data], { type: contentType });
  const { userAgent, systemType } = versionedAgent(client, NOTE_POST_APP_VERSION);
  const res = await client.base.fetch("https://obs.line-apps.com/myhome/h/upload.nhn", {
    method: "POST",
    headers: {
      ...tl.timelineHeaders,
      "user-agent": userAgent,
      "x-line-application": systemType,
      "content-type": contentType,
      "content-length": String(body.size),
      "x-obs-params": btoa(JSON.stringify(params)),
    },
    body,
  });
  if (res.status !== 201) {
    throw new Error(`Note media upload failed (myhome/h): HTTP ${res.status}`);
  }
  return { objId: oid, objHash: res.headers?.get?.("x-obs-hash") ?? "" };
}

// 2026-12-16 code=117 的真正原因：LINE 不再收「舊存放區（myhome/h）」的照片當記事本附件。
// 換版本號（#1200、#1201）沒用 —— 舊存放區照樣上傳成功（201），是 post/create 看到附件在舊區就回 117。
// 真人 App 的貼文附件長這樣：{ serviceName: "opennote"（社群）／"privnote"（群組）, obsNamespace: "post",
// objectId: 伺服器給的那串 base64（cj0t…） }。實測（社群、社群記事本 channel token）：
//   POST obs.line-apps.com/r/opennote/post/<自選 oid> → 201，x-obs-oid 回伺服器給的 id（不是自選那個）
//   同一個請求換成 timeline channel token（1341209850）或只帶 x-line-access → 401
// 所以 channel token 一定要用「這個 homeId 探路記住的那個 channel」，不能用 linejs 的 timelineHeaders 那把。
function noteMediaService(homeId) {
  const first = String(homeId)[0];
  return first === "s" || first === "m" ? "opennote" : "privnote";
}

/**
 * 上傳一張記事本照片，回可以直接放進 contents.media 的那一項。
 * 先走新存放區；不通（例：群組的 channel 不對）才退回舊存放區 —— 舊的那種 LINE 可能照樣回 117，
 * 但至少錯誤會留在發文那一步，不會靜靜變成沒有圖的貼文。
 * ⚠ 呼叫前要先探過路（noteGet list），routeCache 才有這個 homeId 的 channel。
 */
export async function uploadNoteImage(client, homeId, data: Blob, verbose = false) {
  const tl = client.base.timeline;
  await tl.initTimeline(); // 只借用它的標頭樣板（唯讀）
  const route = routeCache.get(homeId);
  const svc = noteMediaService(homeId);
  if (route) {
    try {
      const oid = crypto.randomUUID().replaceAll("-", "");
      const contentType = data.type === "image/png" ? "image/png" : "image/jpeg";
      const body = new Blob([data], { type: contentType });
      const { userAgent, systemType } = versionedAgent(client, NOTE_POST_APP_VERSION);
      const res = await client.base.fetch(`https://obs.line-apps.com/r/${svc}/post/${oid}`, {
        method: "POST",
        headers: {
          ...tl.timelineHeaders,
          "user-agent": userAgent,
          "x-line-application": systemType,
          "x-line-channeltoken": await channelToken(client, route.channelId, verbose),
          "content-type": contentType,
          "content-length": String(body.size),
          "x-obs-params": btoa(JSON.stringify({ name: `${oid}.${contentType === "image/png" ? "png" : "jpg"}`, oid, type: "image", ver: "2.0" })),
        },
        body,
      });
      await res.body?.cancel?.().catch(() => {});
      const objectId = res.headers?.get?.("x-obs-oid");
      if (res.status === 201 && objectId) {
        return { objectId, type: "PHOTO", obsFace: "[]", serviceName: svc, obsNamespace: "post" };
      }
      log(true, `新存放區上傳失敗（${svc}/post HTTP ${res.status}），退回舊存放區`);
    } catch (e) {
      log(true, `新存放區上傳失敗（${svc}/post：${e?.message ?? e}），退回舊存放區`);
    }
  } else {
    log(true, "沒有探到路由，照片退回舊存放區上傳");
  }
  const { objId } = await uploadNoteImageWithVersion(client, data);
  return { objectId: objId, type: "PHOTO", obsFace: "[]" };
}

/**
 * 唯讀探測（2026-12-16 code=117）：同一張圖對 obs 的各種上傳路徑各傳一次，只回 HTTP 狀態與 x-obs-* 標頭。
 * 只上傳、不發文 —— 沒被貼文引用的物件在 LINE 上誰也看不到。
 */
export async function probeNoteUpload(client, homeId, file: { bytes: Uint8Array; type: string }, opts: any = {}) {
  const tl = client.base.timeline;
  await tl.initTimeline();
  try { await noteGet(client, homeId, "/api/v57/post/list.json", { homeId, sourceType: "TALKROOM", likeLimit: "0", commentLimit: "0" }); } catch { /* 探路失敗照樣試 */ }
  const route = routeCache.get(homeId) ?? null;
  const { userAgent, systemType } = versionedAgent(client, opts.appVersion ?? NOTE_POST_APP_VERSION);
  const ver = { "user-agent": userAgent, "x-line-application": systemType };
  const talk = { ...client.base.request.getHeader("POST"), ...ver };
  delete talk.Host; delete talk.accept; delete talk["accept-encoding"];
  const headerSets: Record<string, any> = {
    tl: { ...tl.timelineHeaders, ...ver },
    talk,
  };
  if (route) headerSets.route = { ...tl.timelineHeaders, ...ver, "x-line-channeltoken": await channelToken(client, route.channelId, false) };
  const first = String(homeId)[0];
  const svcs = opts.svcs ?? (first === "c" ? ["privnote", "opennote"] : ["opennote", "privnote"]);
  const contentType = file.type || "image/jpeg";
  const ext = contentType === "image/png" ? "png" : "jpg";
  const out: any[] = [];
  const one = async (label: string, url: string, hs: string, params: Record<string, unknown>) => {
    try {
      const body = new Blob([file.bytes], { type: contentType });
      const res = await client.base.fetch(url, {
        method: "POST",
        headers: { ...headerSets[hs], "content-type": contentType, "content-length": String(body.size), "x-obs-params": btoa(JSON.stringify(params)) },
        body,
      });
      const hdr: Record<string, string> = {};
      res.headers.forEach((v, k) => { if (/^x-(obs|line)/i.test(k)) hdr[k] = String(v).slice(0, 200); });
      out.push({ label, hs, url: url.replace("https://obs.line-apps.com", ""), status: res.status, hdr, body: (await res.text()).slice(0, 300) });
    } catch (e) {
      out.push({ label, hs, url, error: String(e?.message ?? e).slice(0, 200) });
    }
  };
  const newOid = () => crypto.randomUUID().replaceAll("-", "");
  const want = (label: string) => !opts.only || opts.only.includes(label);
  for (const hs of Object.keys(headerSets)) {
    if (opts.headerSets && !opts.headerSets.includes(hs)) continue;
    if (want("legacy")) { const oid = newOid(); await one("legacy", "https://obs.line-apps.com/myhome/h/upload.nhn", hs, { name: `${oid}.${ext}`, oid, type: "image", ver: "2.0" }); }
    for (const svc of svcs) {
      const extra = opts.extraParams ?? {};
      if (want("r")) await one(`r/${svc}`, `https://obs.line-apps.com/r/${svc}/post`, hs, { name: `${newOid()}.${ext}`, type: "image", ver: "2.0", ...extra });
      if (want("r_oid")) { const oid = newOid(); await one(`r/${svc}/oid`, `https://obs.line-apps.com/r/${svc}/post/${oid}`, hs, { name: `${oid}.${ext}`, oid, type: "image", ver: "2.0", ...extra }); }
      if (want("nhn")) { const oid = newOid(); await one(`nhn/${svc}`, `https://obs.line-apps.com/${svc}/post/upload.nhn`, hs, { name: `${oid}.${ext}`, oid, type: "image", ver: "2.0", ...extra }); }
    }
  }
  return { route, systemType, bytes: file.bytes.byteLength, contentType, results: out };
}

function baseHeaders(client, token, appVersion) {
  const { userAgent, systemType } = versionedAgent(client, appVersion);
  return {
    accept: "application/json",
    "content-type": "application/json",
    "user-agent": userAgent,
    "x-line-application": systemType,
    "x-line-mid": client.base.profile?.mid ?? "",
    "x-line-access": client.base.authToken,
    "x-line-channeltoken": token,
    "x-lal": Deno.env.get("LINE_LANG") || "zh-Hant_TW",
    "x-lsr": Deno.env.get("LINE_REGION") || "TW",
    "x-lpv": "1",
    "x-lhm": "GET",
    "x-line-bdbtemplateversion": "v1",
    "x-line-global-config": "discover.enable=true; follow.enable=true",
  };
}

// 記住第一個打通的組合，之後同一個 homeId 直接用。
const routeCache = new Map();

/**
 * 對記事本 REST 打一次請求。回 { code, message, result }。
 * 會依序試 host × prefix × channel，直到有一組回 code 0，然後記住那組。
 *
 * ⚠ 不要改用 linejs 內建的 timeline.createPost/listPost —— 它把網址寫死成
 * `https://${client.request.endpoint}/…`，而 endpoint 預設是 legy.line-apps.com
 * （LEGY 加密閘道，不吃這種純 HTTPS JSON），直接丟 `fetch failed`。
 */
export async function noteRequest(client, homeId, path, params, { method = "GET", lhm, body, appVersion, verbose = false } = {}) {
  const qs = new URLSearchParams(Object.fromEntries(Object.entries(params ?? {}).filter(([, v]) => v !== undefined && v !== null && v !== "")));
  const tryOne = async (host, prefix, channelId) => {
    const token = await channelToken(client, channelId, verbose);
    const url = `https://${host}${prefix}${path}?${qs}`;
    const res = await client.base.fetch(url, {
      method,
      // x-lhm 預設跟著 HTTP method，但不是每支都一樣 —— post/delete.json 是 POST 卻要送 GET
      // （linejs 的 deletePost/getPost 都這樣，create 才是 POST）。要不一樣就用 lhm 指定。
      headers: { ...baseHeaders(client, token, appVersion), "x-lhm": lhm ?? method },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const text = await res.text();
    // ⚠ 不要叫 body —— 外層參數就叫 body，同一個 scope 會 TDZ 炸掉
    let json;
    try { json = JSON.parse(text); } catch { json = { code: res.status, message: text.slice(0, 200), result: null }; }
    log(verbose, `${res.status} ${url} ch=${channelId} → code=${json?.code} ${json?.message ?? ""}`);
    return { httpStatus: res.status, body: json };
  };

  const cached = routeCache.get(homeId);
  if (cached) {
    let { body } = await tryOne(cached.host, cached.prefix, cached.channelId);
    // channel token 會過期（isolate 活得比它久）：401/403 就丟掉重 issue 再試一次
    if (body && (body.code === 401 || body.code === 403)) {
      forgetChannelToken(client, cached.channelId);
      ({ body } = await tryOne(cached.host, cached.prefix, cached.channelId));
    }
    return body;
  }
  const attempts = [];
  for (const host of hostCandidates(client)) {
    for (const prefix of prefixCandidates(homeId)) {
      for (const channelId of channelCandidates(homeId)) {
        try {
          const { httpStatus, body } = await tryOne(host, prefix, channelId);
          if (body && body.code === 0) {
            routeCache.set(homeId, { host, prefix, channelId });
            log(verbose, `route ok: host=${host} prefix=${prefix} channel=${channelId}`);
            return body;
          }
          attempts.push(`${httpStatus} ${host}${prefix}${path} ch=${channelId} code=${body?.code} ${body?.message ?? ""}`);
        } catch (e) {
          attempts.push(`ERR ${host}${prefix}${path} ch=${channelId}: ${e?.message ?? e}`);
        }
      }
    }
  }
  throw new Error(`記事本 API 全部打不通（homeId=${homeId}）。把下面這段貼回來：\n` + attempts.join("\n"));
}

/** GET 版（大部分呼叫點用這支） */
export async function noteGet(client, homeId, path, params, verbose = false) {
  return await noteRequest(client, homeId, path, params, { method: "GET", verbose });
}

// ── 回應解析（結構沒 wire trace，寫成寬鬆版；raw 一律保留） ──────────────

function pick(obj, ...paths) {
  for (const p of paths) {
    const v = p.split(".").reduce((o, k) => (o == null ? undefined : o[k]), obj);
    if (v !== undefined && v !== null && v !== "") return v;
  }
  return undefined;
}

function toIso(ms) {
  const n = Number(ms);
  if (!Number.isFinite(n) || n <= 0) return null;
  return new Date(n < 1e12 ? n * 1000 : n).toISOString();
}

export function normalizePost(p, homeId) {
  const post = p?.post ?? p; // feeds[] 會包一層 { post: {...} }
  return {
    homeId,
    postId: pick(post, "id", "postInfo.postId", "postId"),
    authorMid: pick(post, "userInfo.mid", "userInfo.writerMid", "postInfo.userInfo.mid", "actorId"),
    authorName: pick(post, "userInfo.nickname", "userInfo.displayName", "postInfo.userInfo.nickname"),
    createdAt: toIso(pick(post, "postInfo.createdTime", "createdTime")),
    updatedAt: toIso(pick(post, "postInfo.updatedTime", "updatedTime")),
    text: pick(post, "contents.text", "contents.textMeta.text", "text") ?? "",
    commentCount: Number(pick(post, "postInfo.commentCount", "commentCount") ?? 0),
    likeCount: Number(pick(post, "postInfo.likeCount", "likeCount") ?? 0),
    raw: post,
  };
}

export function normalizeComment(c, homeId, postId) {
  return {
    homeId,
    postId,
    commentId: pick(c, "id", "commentId"),
    authorMid: pick(c, "userInfo.mid", "userInfo.writerMid", "actorId", "mid"),
    authorName: pick(c, "userInfo.nickname", "userInfo.displayName", "nickname"),
    createdAt: toIso(pick(c, "createdTime", "postInfo.createdTime")),
    text: pick(c, "commentText", "text", "contents.text") ?? "",
    raw: c,
  };
}

function extractPosts(result) {
  if (!result) return [];
  if (Array.isArray(result.posts)) return result.posts;
  if (Array.isArray(result.feeds)) return result.feeds;
  if (Array.isArray(result)) return result;
  return [];
}

function extractComments(result) {
  if (!result) return [];
  if (Array.isArray(result.comments)) return result.comments;
  if (Array.isArray(result.commentList)) return result.commentList;
  if (Array.isArray(result)) return result;
  return [];
}

/** 列貼文，自動翻頁（用最後一篇的 postId + updatedTime 當游標）。 */
export async function listPosts(client, homeId, { limit = 200, since = null, verbose = false, onRaw } = {}) {
  const out = [];
  let postId, updatedTime;
  const sinceMs = since ? new Date(since).getTime() : null;
  for (let page = 0; page < 50 && out.length < limit; page++) {
    const body = await noteGet(client, homeId, "/api/v57/post/list.json", {
      homeId, sourceType: "TALKROOM", likeLimit: "0", commentLimit: "0", postId, updatedTime,
    }, verbose);
    onRaw?.(body);
    const posts = extractPosts(body.result).map((p) => normalizePost(p, homeId));
    if (posts.length === 0) break;
    // ⚠ LINE 的列表是依 updatedTime 排序（翻頁游標就是 updatedTime），所以「早於 since」
    //   要看 updatedAt，不能看 createdAt —— 舊貼文一有新留言就會排到最前面，用 createdAt 判斷
    //   會在第一頁就停掉，後面幾十篇全漏（2026-09-09 抓不到全部貼文就是這個）。
    // ⚠ 而且不能「看到一篇太舊的就整個停」：排序不是嚴格的（置頂／被動到的舊貼文會插在中間），
    //   2026-09-18 松山 9/14、9/17 發的貼文就這樣被擋在後面，永遠列不到。
    //   改成：太舊的、重複的都跳過，整頁沒有一篇新的才停。
    let added = 0;
    for (const p of posts) {
      if (!p.postId || out.some((x) => x.postId === p.postId)) continue;
      const lastTouched = p.updatedAt ?? p.createdAt;
      if (sinceMs && lastTouched && new Date(lastTouched).getTime() < sinceMs) continue;
      out.push(p);
      added++;
    }
    if (added === 0) break;
    const last = posts[posts.length - 1];
    postId = last.postId;
    updatedTime = pick(last.raw, "postInfo.updatedTime", "updatedTime");
    if (!postId || !updatedTime) break;
  }
  return out.slice(0, limit);
}

/** 列一篇貼文的全部留言，用 scrollId 翻頁。 */
export async function listComments(client, homeId, postId, { verbose = false, onRaw } = {}) {
  const out = [];
  let scrollId;
  for (let page = 0; page < 200; page++) {
    const body = await noteGet(client, homeId, "/api/v57/comment/getList.json", {
      homeId, contentId: postId, limit: "50", scrollId,
    }, verbose);
    onRaw?.(body);
    const comments = extractComments(body.result).map((c) => normalizeComment(c, homeId, postId));
    if (comments.length === 0) break;
    let added = 0;
    for (const c of comments) {
      if (out.some((x) => x.commentId === c.commentId)) continue;
      out.push(c);
      added++;
    }
    const next = pick(body.result, "scrollId", "nextScrollId", "cursor", "nextCursor");
    if (!next || next === scrollId || added === 0) break;
    scrollId = next;
  }
  return out;
}

// ── 發文 ───────────────────────────────────────────────────────────────────

/**
 * 在記事本發一篇貼文（文字 + 可選圖片）。走 linejs 內建的 createPost：
 * 群組 → /mh/api/v57/post/create.json、社群（s…）→ /sn/…，
 * 圖片先上傳到 obs（myhome/h）拿 objId 再掛進 contents.media。
 * @param {object} opts
 * @param {string} opts.text
 * @param {Uint8Array[]} [opts.images]  JPEG bytes（上傳時 content-type 固定 image/jpeg）
 */
/**
 * 在某則留言上按表情（笑臉）。likeType 1003 = 笑
 * （1001 讚 / 1002 愛心 / 1003 笑 / 1004 驚 / 1005 哭 / 1006 怒）。
 * contentId 放**留言 id**；actorId 是自己的 mid。走跟讀留言同一套 host/prefix/channel 探測。
 */
export async function likeComment(client, homeId, commentId, { likeType = "1003", sourceType = "TIMELINE", verbose = false } = {}) {
  const res = await noteRequest(client, homeId, "/api/v57/like/create.json",
    { homeId, sourceType },
    {
      method: "POST",
      body: { contentId: String(commentId), actorId: client.base.profile?.mid ?? "", likeType: String(likeType), sharable: false },
      verbose,
    });
  if (!res || res.code !== 0) {
    throw new Error(`按表情失敗：code=${res?.code} ${res?.message ?? ""}`);
  }
  return res;
}

/**
 * 刪掉記事本上的一篇貼文（社群成員就看不到了）。
 * 端點與參數比照 linejs 的 timeline.deletePost：homeId / postId 走 query string、
 * 沒有 body、而且 **x-lhm 要送 "GET"**（跟 create.json 不一樣）。
 * 走跟讀貼文同一套 host/prefix/channel 探測，不用 linejs 那條寫死 legy 的路。
 */
export async function deleteNotePost(client, homeId, postId, { sourceType, verbose = false } = {}) {
  if (!postId) throw new Error("沒有貼文 id，無法刪除");

  // 先用唯讀的 list 把路由（host/prefix/channel）探出來並記住，delete 才不會拿**破壞性**的
  // 請求去一組一組試。萬一某組真的刪掉了卻回非 0，探測會繼續往下試、最後回報失敗，
  // 而貼文其實已經不見了 —— 那是最難查的一種狀況。（createNotePost 也是同樣的理由。）
  try {
    await noteGet(client, homeId, "/api/v57/post/list.json",
      { homeId, sourceType: sourceType ?? "TALKROOM", likeLimit: "0", commentLimit: "0" }, verbose);
  } catch (e) {
    log(verbose, "探路用的 list 失敗（照樣試刪除）:", e?.message ?? e);
  }

  const res = await noteRequest(client, homeId, "/api/v57/post/delete.json",
    { homeId, postId: String(postId) }, { method: "POST", lhm: "GET", verbose });
  if (!res || res.code !== 0) {
    throw new Error(`刪除貼文失敗：code=${res?.code} ${res?.message ?? ""}`);
  }
  return res;
}

/**
 * 下載記事本貼文的圖片（廠商群組爬取用，20261101000080）。
 * 讀到的貼文 media 是 { objectId, serviceName: "privnote", obsNamespace: "post", preferCdn: true, … }，
 * 圖就在 CDN：https://obs.line-scdn.net/r/<serviceName>/<obsNamespace>/<objectId>，不用登入
 * （2026-11-01 實測 200 image/jpeg）。先前猜 myhome/post、只帶登入標頭全部 400 / 404 ——
 * 路徑要照 media 自己給的 serviceName / obsNamespace，舊資料沒存 serviceName 時退用 privnote。
 * CDN 不行才退回帶登入標頭打 obs.line-apps.com 同一路徑。
 */
export async function downloadNoteImage(
  client, media: { objectId: string; serviceName?: string | null; obsNamespace?: string | null }, verbose = false,
): Promise<{ bytes: Uint8Array; type: string; route: string }> {
  const svc = media.serviceName || "privnote";
  const ns = media.obsNamespace || "post";
  const path = `r/${svc}/${ns}/${media.objectId}`;
  const tries: { url: string; auth: boolean }[] = [
    { url: `https://obs.line-scdn.net/${path}`, auth: false },
    { url: `https://obs.line-apps.com/${path}`, auth: true },
  ];
  const errs: string[] = [];
  for (const t of tries) {
    try {
      const res = t.auth
        ? await client.base.fetch(t.url, { method: "GET", headers: client.base.request.getHeader("GET") })
        : await fetch(t.url);
      const type = (res.headers.get("content-type") ?? "").split(";")[0].trim();
      if (res.ok && type.startsWith("image/")) {
        return { bytes: new Uint8Array(await res.arrayBuffer()), type, route: t.url.replace(media.objectId, "{oid}") };
      }
      errs.push(`${res.status} ${type || "-"} ${t.url.slice(0, 40)}`);
    } catch (e) {
      errs.push(`${(e as any)?.message ?? e}`.slice(0, 120));
    }
  }
  log(verbose, `圖片下載失敗 ${media.objectId}:`, errs.join(" | "));
  throw new Error(`圖片下載失敗：${errs.join(" | ")}`);
}

export async function createNotePost(client, homeId, { text, images = [], sourceType, verbose = false } = {}) {
  if (!text && images.length === 0) throw new Error("貼文至少要有文字或圖片");

  // 先打一次 list 把路由（host/prefix/channel）探出來並記住，create 才不會在探路
  // 的過程中對不同前綴各發一篇（重複貼文）。照片上傳也要用探到的那個 channel，所以排在上傳之前。
  try {
    await noteGet(client, homeId, "/api/v57/post/list.json",
      { homeId, sourceType: sourceType ?? "TALKROOM", likeLimit: "0", commentLimit: "0" }, verbose);
  } catch (e) {
    log(verbose, "探路用的 list 失敗（照樣試發文）:", e?.message ?? e);
  }

  // 圖片上傳失敗就跳過那一張，不要讓整篇貼文因為一張圖掛掉。
  const media = [];
  for (const file of images) {
    try {
      // images 可以是 Uint8Array（當 JPEG）或 { bytes, type } —— PNG 也要能上傳，
      // 宣告錯的 MIME 會被 obs 退掉。
      const bytes = file?.bytes ?? file;
      const type = file?.type || "image/jpeg";
      const item = await uploadNoteImage(client, homeId, new Blob([bytes], { type }), verbose);
      media.push(item);
      log(verbose, `uploaded <${bytes.byteLength} bytes, ${type}> → ${item.serviceName ?? "myhome"} ${item.objectId}`);
    } catch (e) {
      log(true, `圖片上傳失敗，這張跳過：${e?.message ?? e}`);
    }
  }

  // ⚠ 不要帶 textStyle（linejs 的 createPost 會塞 backgroundColor）：2026-09-18 起 LINE 對它回
  //   code=118「『純文字』功能已停止提供使用。請刪除背景設定並重新發布貼文」，連帶 8 張圖的
  //   貼文也一起被退（同一份 body 9/17 還發得出去）。只留 mediaStyle。
  const body = {
    postInfo: { readPermission: { type: "ALL", gids: [] } },
    contents: {
      contentsStyle: {
        mediaStyle: { displayType: "GRID_1_A" },
      },
      stickers: [],
      locations: [],
      media,
      ...(text ? { text } : {}),
    },
  };
  const res = await noteRequest(client, homeId, "/api/v57/post/create.json",
    { homeId, sourceType: sourceType ?? "TALKROOM" }, { method: "POST", body, appVersion: NOTE_POST_APP_VERSION, verbose });
  log(verbose, "createPost →", JSON.stringify(res).slice(0, 500));
  if (!res || res.code !== 0) {
    throw new Error(`發文失敗：code=${res?.code} ${res?.message ?? ""}\n${JSON.stringify(res).slice(0, 800)}`);
  }
  // 回應裡貼文長在哪一層沒有 wire trace：線上發了 38 篇（2026-09-11 ～ 09-17）沒有一篇從
  // result.post / result 撿到 id（line_post_id 全部 NULL → 讀不到留言、+1 全漏）。
  // 多試幾個常見的包法；還是撿不到的話呼叫端要自己用 list 對回來（worker 的 jobPost）。
  const r = res.result;
  const post = r?.post ?? r?.feed?.post ?? r?.feeds?.[0]?.post ?? r?.posts?.[0] ?? r?.feeds?.[0] ?? r;
  const out = normalizePost(post, homeId);
  if (!out.postId) out.postId = pick(r, "postId", "id", "post.id", "feed.post.id") ?? undefined;
  out.rawCreate = res;
  return out;
}


// ── 分享到聊天 ─────────────────────────────────────────────────────────────

/**
 * 記事本貼文要分享到哪個聊天室。群組（c…）的記事本就長在那個群組上，直接用 homeId；
 * 社群（s…）的記事本掛在整個社群上，要另外找出聊天室（m…）：
 * 先挑社群的主聊天室（SQUARE_DEFAULT），沒有才用這個帳號在該社群唯一加入的那一間。
 * 加入了好幾間又分不出主聊天室 → 回 null，寧可不發也不要發錯間。
 */
export async function resolveShareChatMid(client, homeId, verbose = false) {
  const id = String(homeId);
  if (id[0] === "c" || id[0] === "m") return id;
  if (id[0] !== "s") return null;
  // ⚠ 不要用 getJoinedSquareChats：LINE 已經把它下架了，回 NOT_IMPLEMENTED
  //   （2026-09-24 第一篇分享就是這樣沒發出去）。getJoinableSquareChats 也不行 ——
  //   它只列「還沒加入」的，已經在裡面的主聊天室永遠不會出現（實測回空）。
  //   所以改從自己的事件流（fetchMyEvents）撿出有出現過的聊天室 mid，再逐一 getSquareChat
  //   問它屬於哪個社群、是不是主聊天室（SQUARE_DEFAULT）。
  const mids = new Set();
  const walk = (v, depth = 0) => {
    if (!v || depth > 8) return;
    if (Array.isArray(v)) { for (const x of v) walk(x, depth + 1); return; }
    if (typeof v === "object") {
      for (const [k, x] of Object.entries(v)) {
        if (k === "squareChatMid" && typeof x === "string" && x.startsWith("m")) mids.add(x);
        else walk(x, depth + 1);
      }
    }
  };
  let token = "";
  for (let i = 0; i < 5; i++) {
    let r;
    try {
      r = await client.base.square.fetchMyEvents({ syncToken: "", continuationToken: token || undefined, limit: 100 });
    } catch (e) {
      log(true, `fetchMyEvents 失敗：${e?.message ?? e}`);
      break;
    }
    walk(r);
    token = r?.continuationToken ?? "";
    if (!token) break;
  }
  const chats = [];
  for (const mid of [...mids].slice(0, 60)) {
    try {
      const r = await client.base.square.getSquareChat({ squareChatMid: mid });
      const c = r?.squareChat;
      if (c?.squareMid === id) chats.push(c);
    } catch (e) {
      log(verbose, `getSquareChat(${mid}) 失敗：${e?.message ?? e}`);
    }
  }
  const isDefault = (c) => c?.type === "SQUARE_DEFAULT" || c?.type === 4;
  const hit = chats.find(isDefault) ?? (chats.length === 1 ? chats[0] : null);
  const summary = chats.map((c) => `${c.squareChatMid}(${c.type}${c.name ? " " + c.name : ""})`).join(", ") || "（沒有）";
  log(verbose, `社群 ${id} 的聊天室：${summary} → ${hit?.squareChatMid ?? "無法判定"}`);
  if (!hit) throw new Error(`找不到要分享的聊天室。事件流裡看到 ${mids.size} 間聊天室，屬於社群 ${id} 的：${summary}`);
  return hit.squareChatMid;
}

/**
 * 把記事本貼文用 LINE 原生的「分享貼文」卡片發到聊天室（同手機上按「分享到聊天」）。
 * 端點比照 linejs 的 timeline.sharePost：POST …/api/v57/post/sendPostToTalk.json，
 * body { postId, receiveMids }；路由走跟發文同一套探測。
 */
export async function sharePostToChat(client, homeId, postId, { chatMid, sourceType, verbose = false } = {}) {
  if (!postId) throw new Error("沒有貼文 id，無法分享");
  const to = chatMid ?? await resolveShareChatMid(client, homeId, verbose);
  if (!to) throw new Error("找不到要分享的聊天室（這個帳號在該社群加入了多間聊天室，分不出主聊天室）");

  // 同 createNotePost：先用唯讀 list 把路由探出來，分享才不會一組一組試、發出好幾張卡片。
  try {
    await noteGet(client, homeId, "/api/v57/post/list.json",
      { homeId, sourceType: sourceType ?? "TALKROOM", likeLimit: "0", commentLimit: "0" }, verbose);
  } catch (e) {
    log(verbose, "探路用的 list 失敗（照樣試分享）:", e?.message ?? e);
  }

  const res = await noteRequest(client, homeId, "/api/v57/post/sendPostToTalk.json",
    {}, { method: "POST", body: { postId: String(postId), receiveMids: [to] }, verbose });
  if (!res || res.code !== 0) {
    throw new Error(`分享貼文到聊天失敗：code=${res?.code} ${res?.message ?? ""}`);
  }
  const messageId = await captureShareMessageId(client, to, postId, verbose);
  return { chatMid: to, messageId, res };
}

// ── 改貼文 ─────────────────────────────────────────────────────────────────

/**
 * 改掉記事本上已經發出去的那篇（品項 / 金額打錯時從系統改完再更新回去）。
 * 端點比照 linejs 的 timeline.updatePost：POST …/api/v57/post/update.json?homeId=，
 * postInfo 帶 postId + editableContents ["ALL"]，contents 跟發文同一套。
 * 圖片一律重新上傳（update 的 media 是整組覆蓋，不帶就等於把原本的圖拿掉）。
 * 同 createNotePost：不要帶 textStyle / backgroundColor（2026-09-18 起 code=118）。
 */
export async function updateNotePost(client, homeId, postId, { text, images = [], sourceType, verbose = false } = {}) {
  if (!postId) throw new Error("沒有貼文 id，無法更新");
  if (!text && images.length === 0) throw new Error("貼文至少要有文字或圖片");

  // 先用唯讀 list 探路（理由同 createNotePost / deleteNotePost）；照片上傳要用探到的 channel，所以排在上傳之前
  try {
    await noteGet(client, homeId, "/api/v57/post/list.json",
      { homeId, sourceType: sourceType ?? "TALKROOM", likeLimit: "0", commentLimit: "0" }, verbose);
  } catch (e) {
    log(verbose, "探路用的 list 失敗（照樣試更新）:", e?.message ?? e);
  }

  const media = [];
  for (const file of images) {
    try {
      const bytes = file?.bytes ?? file;
      const type = file?.type || "image/jpeg";
      const item = await uploadNoteImage(client, homeId, new Blob([bytes], { type }), verbose);
      media.push(item);
      log(verbose, `uploaded <${bytes.byteLength} bytes, ${type}> → ${item.serviceName ?? "myhome"} ${item.objectId}`);
    } catch (e) {
      log(true, `圖片上傳失敗，這張跳過：${e?.message ?? e}`);
    }
  }

  const body = {
    postInfo: { postId: String(postId), editableContents: ["ALL"], readPermission: { homeID: homeId } },
    contents: {
      contentsStyle: { mediaStyle: { displayType: "GRID_1_A" } },
      stickers: [],
      locations: [],
      media,
      ...(text ? { text } : {}),
    },
  };
  const res = await noteRequest(client, homeId, "/api/v57/post/update.json",
    { homeId }, { method: "POST", body, appVersion: NOTE_POST_APP_VERSION, verbose });
  log(verbose, "updatePost →", JSON.stringify(res).slice(0, 500));
  if (!res || res.code !== 0) {
    throw new Error(`更新貼文失敗：code=${res?.code} ${res?.message ?? ""}\n${JSON.stringify(res).slice(0, 800)}`);
  }
  return res;
}

// ── 留言 ───────────────────────────────────────────────────────────────────

/**
 * 在貼文底下留言（結單通知用）。端點比照 linejs 的 timeline.createComment：
 * POST …/api/v57/comment/create.json?homeId=&sourceType=，body { commentText, contentId, contentsList }。
 * 走跟讀留言同一套 host/prefix/channel 探測。
 */
export async function createNoteComment(client, homeId, postId, text, { sourceType = "TIMELINE", verbose = false } = {}) {
  if (!postId) throw new Error("沒有貼文 id，無法留言");
  if (!text) throw new Error("留言不能是空的");
  // 先用唯讀 list 探路（理由同 createNotePost）：留言是會寫東西的請求，不要拿它一組一組試路由
  try {
    await noteGet(client, homeId, "/api/v57/post/list.json",
      { homeId, sourceType: "TALKROOM", likeLimit: "0", commentLimit: "0" }, verbose);
  } catch (e) {
    log(verbose, "探路用的 list 失敗（照樣試留言）:", e?.message ?? e);
  }
  const res = await noteRequest(client, homeId, "/api/v57/comment/create.json",
    { homeId, sourceType },
    { method: "POST", body: { commentText: String(text), contentId: String(postId), contentsList: [] }, verbose });
  if (!res || res.code !== 0) {
    throw new Error(`留言失敗：code=${res?.code} ${res?.message ?? ""}`);
  }
  return res;
}

// ── 發聊天訊息 ─────────────────────────────────────────────────────────────

/** 對聊天室發一段文字。社群聊天室（m…）走 square.sendMessage，群組（c…）走 talk.sendMessage。 */
export async function sendChatText(client, chatMid, text) {
  if (!chatMid) throw new Error("沒有聊天室 mid，無法發訊息");
  if (!text) throw new Error("訊息不能是空的");
  const id = String(chatMid);
  if (id[0] === "m") {
    return await client.base.square.sendMessage({ squareChatMid: id, text: String(text) });
  }
  return await client.base.talk.sendMessage({ to: id, text: String(text) });
}

// ── 分享訊息的 id（刪貼文時收回用） ──────────────────────────────────────

/**
 * 分享完馬上問聊天室的最後一則訊息：是「貼文分享」（POSTNOTIFICATION）而且 postEndUrl 帶的
 * postId 對得上，就是我們剛發的那張卡片。sendPostToTalk 的回應本身沒有訊息 id。
 * 只支援社群聊天室（m…）；群組（c…）回 null。
 */
export async function captureShareMessageId(client, chatMid, linePostId, verbose = false) {
  const id = String(chatMid ?? "");
  if (id[0] !== "m") return null;
  try {
    const r = await client.base.square.getSquareChat({ squareChatMid: id });
    const m = r?.squareChatStatus?.lastMessage?.message;
    const url = String(m?.contentMetadata?.postEndUrl ?? m?.contentMetadata?.["push-action-uri"] ?? "");
    const ct = String(m?.contentType ?? "");
    if (m?.id && (ct === "POSTNOTIFICATION" || ct === "17") && url.includes(`postId=${linePostId}`)) {
      log(verbose, `分享訊息 id：${m.id}`);
      return String(m.id);
    }
    log(verbose, `最後一則不是這篇的分享（ct=${ct}）`);
  } catch (e) {
    log(verbose, `讀聊天室最後一則失敗：${e?.message ?? e}`);
  }
  return null;
}

/** 收回聊天室裡的一則訊息（社群走 square.unsendMessage、群組走 talk.unsendMessage） */
export async function unsendChatMessage(client, chatMid, messageId) {
  const id = String(chatMid ?? "");
  if (!messageId) throw new Error("沒有訊息 id");
  if (id[0] === "m") {
    return await client.base.square.unsendMessage({ messageId: String(messageId), squareChatMid: id });
  }
  return await client.base.talk.unsendMessage({ messageId: String(messageId) });
}
