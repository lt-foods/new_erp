// ─────────────────────────────────────────────────────────────────────────────
// Edge Function: line-note-worker
//
// LINE 記事本整合的「worker」，排程版。取代 tools/line-note-scraper/src/worker.mjs
// 那支要一直開著的程序 —— 每個工作都只是幾秒鐘的事，不需要常駐。
//
//   { action: "tick" }                 pg_cron 每分鐘打一次（header x-line-note-secret）
//                                      → 到 read_times 就排 read；撿 line_note_jobs 裡
//                                        queued 的工作跑（logout / list_homes / post / read / crawl）
//   { action: "login", account_id }    後台按「登入」直接呼叫（Authorization: 使用者 JWT）
//                                      → 掃 QR，QR 圖 / PIN 寫進 line_note_accounts 給後台顯示，
//                                        掃完把 token 存進 DB，之後 tick 都用那把 token
//   { action: "run" }                  後台按「立即讀取／發文」後順手叫一下，不用等下一分鐘
//
// token 失效（帳號 error）→ 後台再按一次登入就好。
//
// 跟 worker.mjs 的差異：
//   - 沒有檔案 storage，token 只在 DB
//   - 沒有 sharp：圖片只帶原本就是 JPEG 的（PNG / WebP 略過）
//   - 有時間預算：tick 跑到 ~100 秒就停，剩下的下一分鐘再撿（Edge Function 有 wall-clock 上限）
// ─────────────────────────────────────────────────────────────────────────────
// deno-lint-ignore-file no-explicit-any

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.8";
import QRCode from "npm:qrcode@1.5.4";
import { corsHeaders } from "../_shared/cors.ts";
import {
  clientFromToken, createNoteComment, createNotePost, deleteNotePost, downloadNoteImage, likeComment, type LineCredential, listComments, listHomes,
  listPosts, loginByQr, probeNoteUpload, readCredential, readE2EEKeys, listChatMessages, groupChatPosts, downloadChatImage, resolveShareChatMid, sendChatText, sharePostToChat, unsendChatMessage, updateNotePost, whoami,
} from "../_shared/lineNote.ts";
import { extractPostTag, matchCampaign, normalizeForMatch, normalizeParseConfig, parseNoteComment, postTitle } from "../_shared/lineNoteParse.ts";
import { buildShopLink, renderPostText, TZ } from "../_shared/lineNoteRender.ts";

const SUPABASE_URL = requireEnv("SUPABASE_URL");
const SERVICE_KEY = requireEnv("SUPABASE_SERVICE_ROLE_KEY");
const CRON_SECRET = Deno.env.get("LINE_NOTE_CRON_SECRET") ?? "";
const VERBOSE = !!Deno.env.get("VERBOSE");
const TICK_BUDGET_MS = Number(Deno.env.get("LINE_NOTE_TICK_BUDGET_MS") || 100_000);
const LOGIN_DEADLINE_MS = Number(Deno.env.get("LINE_NOTE_LOGIN_DEADLINE_MS") || 110_000);
// 按笑臉的截止時間：從**這一次 invocation 開始**算起（tick 的 started），不是從 isolate 啟動算起。
// 比 TICK_BUDGET_MS 多一點，讓讀完留言之後還有時間把該按的按完。
const REACT_BUDGET_MS = Number(Deno.env.get("LINE_NOTE_REACT_BUDGET_MS") || 120_000);
const MAX_POST_IMAGES = Number(Deno.env.get("LINE_POST_MAX_IMAGES") || 10);
const PRODUCTS_BUCKET = Deno.env.get("PRODUCTS_BUCKET") || "products";
// 貼文裡的商城連結用的會員站網址。跟 line-webhook / admin-line-push 同一個 env
// （線上早就設好了）；沒設或不是 https 時 buildShopLink 自己會把那一行收掉。
const MEMBER_BASE = (Deno.env.get("MEMBER_FRONT_BASE_URL") ?? "").replace(/\/+$/, "");

// LINE 對短時間大量「分享到聊天室」的帳號會暫時封鎖社群功能：
//   code=403「因違反服務條款，您已被限制使用社群。」（errorExtraInfo.userRestrictionInfo）
// 2026-10-08 08:00 結單提醒一口氣分享 234 則，三個帳號各送 ~43 則（97 秒）後同時被擋，
// 約 5 分鐘自己解除；但 worker 照樣一張一張撿，排在後面的 78 篇開團貼文全被標失敗、沒人重發。
// 所以：撞到就整個帳號停 10 分鐘（send_paused_until），撞到的工作退回排隊、不標失敗；
// 分享到聊天室的工作每個帳號每分鐘最多 chat_per_min 則（發文本身每分鐘 ~25 篇從沒被擋過，不限）。
// 同一天補發時同一個帳號連發 ~15 篇後也會回 code=701「請稍後再重新發布貼文」，一樣是叫我們慢一點：停 2 分鐘。
const SEND_KINDS = ["post", "share", "remind", "close", "reopen", "refresh", "promo"];
const CHAT_KINDS = ["remind", "share", "promo"];
// 「每帳號每 remind_every_min 分鐘一則」那條慢速間隔：結單提醒和開團推廣文共用（兩種都是文字＋卡片）
const SLOW_CHAT_KINDS = ["remind", "promo"];
// 每帳號每分鐘幾則改由 line_note_accounts.chat_per_min 決定（後台可調，20261012000000）；
// 10/12 用寫死的 12 還是被擋，預設降到 5。讀不到那欄時用這個值。
const CHAT_PER_MIN_DEFAULT = 5;
// 結單提醒另外再慢：同一個帳號每 remind_every_min 分鐘才一則（20261021000000）。
// 10/15、10/19、10/21 都是早上結單提醒照每分鐘 5 則連打 15～20 分鐘、累積 ~70 張後被鎖，
// 每分鐘幾則擋不住，要把整段拉長（07:00 開始，結單幾乎都是 23:59，來得及）。讀不到那欄時用這個值。
const REMIND_EVERY_MIN_DEFAULT = 2;
const RESTRICT_GIVE_UP_MS = 6 * 3600_000;   // 排進來 6 小時還送不出去就標失敗，交給人看
const RESTRICT_HINT = "LINE 暫時不收（被暫時限制使用社群／請稍後再發／連線被 LINE 退回），系統會先停這個帳號一陣子再自動重試，不用手動重發";
// LINE 的閘道把請求整個退回來（404、沒有內容）：連登入那一趟都沒進去，什麼都還沒送出。
// 2026-11-18 LINE 收掉加密閘道那天整個下午都是這句（見 _shared/lineNote.ts 的 LINE_LEGY），
// 當時是直接標失敗：126 則分享、29 則推廣文、120 則結單提醒就這樣沒發。現在跟「被限制」同一套處理：
// 帳號停 2 分鐘、工作退回排隊，通了自己會跑，6 小時還不通才標失敗。
const LEGY_REJECT_RE = /Request internal failed: status=404 headers=\[\["server","legy"\]/;
/** LINE 叫我們慢一點（或暫時不收）的錯誤 → 這個帳號要停多久；其他錯誤回 null */
function lineBackoffMs(msg: string): number | null {
  if (/限制使用社群|userRestrictionInfo/.test(msg)) return 10 * 60_000;
  if (/code=701\b|請稍後再重新發布/.test(msg)) return 2 * 60_000;
  if (LEGY_REJECT_RE.test(msg)) return 2 * 60_000;
  return null;
}
const isLineBackoff = (msg: string) => lineBackoffMs(msg) !== null;

const log = (...a: any[]) => console.log(new Date().toISOString(), ...a);

// 發文 / 預覽都走這一支：商城連結的 base 是 env 給的，payload RPC 不知道站台網址。
// 少帶一次 = 那一篇貼文就沒有連結，所以不要直接呼叫 renderPostText。
const renderPost = (payload: any) => renderPostText({ ...payload, site_url: MEMBER_BASE });

// ── PostgREST（service_role，跟 worker.mjs 同一套 helper，方便對照） ────────
async function rest(pathAndQuery: string, opts: { method?: string; body?: unknown; prefer?: string } = {}) {
  const method = opts.method ?? "GET";
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${pathAndQuery}`, {
    method,
    headers: {
      apikey: SERVICE_KEY,
      Authorization: `Bearer ${SERVICE_KEY}`,
      "Content-Type": "application/json",
      Prefer: opts.prefer ?? (method === "GET" ? "" : "return=representation"),
    },
    body: opts.body === undefined ? undefined : JSON.stringify(opts.body),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`${method} ${pathAndQuery} → ${res.status} ${text.slice(0, 300)}`);
  return text ? JSON.parse(text) : null;
}
const rpc = (name: string, args: unknown) => rest(`rpc/${name}`, { method: "POST", body: args, prefer: "" });
const patch = (table: string, filter: string, body: unknown) => rest(`${table}?${filter}`, { method: "PATCH", body });

// ── LINE client（一次 invocation 內快取；token 在 DB） ─────────────────────
const clients = new Map<number, any>();
async function loadAccount(id: number) {
  const rows = await rest(`line_note_accounts?id=eq.${id}&select=*`);
  if (!rows?.[0]) throw new Error(`account ${id} not found`);
  return rows[0];
}
// 憑證換新就寫回 DB。access token 只有 7 天，靠 refresh token（一年）自動換 ——
// **換到的新 refresh token 沒存回去就等於沒換**，下次拿舊的去 refresh 會被 LINE 拒，
// 又要人重新掃 QR（2026-09-20 那次停擺就是整組憑證只存了 access token）。
function credentialFields(c: Partial<LineCredential>): Record<string, unknown> {
  const body: Record<string, unknown> = {};
  if (c.accessToken) body.auth_token = c.accessToken;
  if (c.refreshToken) body.refresh_token = c.refreshToken;
  if (typeof c.expire === "number") body.token_expire = c.expire;
  return body;
}

/** 對帳一次並且**等它寫完**：Edge Function 隨時可能收工，fire-and-forget 會把新 token 丟掉 */
async function persistCredential(account: any, client: any) {
  const cur = await readCredential(client);
  const body: Record<string, unknown> = {};
  if (cur.accessToken && cur.accessToken !== account.auth_token) body.auth_token = cur.accessToken;
  if (cur.refreshToken && cur.refreshToken !== account.refresh_token) body.refresh_token = cur.refreshToken;
  if (typeof cur.expire === "number" && cur.expire !== account.token_expire) body.token_expire = cur.expire;
  if (Object.keys(body).length === 0) return false;
  await patch("line_note_accounts", `id=eq.${account.id}`, body);
  Object.assign(account, body.auth_token ? { auth_token: body.auth_token } : {},
    body.refresh_token ? { refresh_token: body.refresh_token } : {},
    body.token_expire !== undefined ? { token_expire: body.token_expire } : {});
  log(`🔑 帳號 ${account.id} 的登入憑證已更新（${Object.keys(body).join("/")}）`);
  return true;
}

async function clientFor(account: any) {
  if (clients.has(account.id)) return clients.get(account.id);
  if (!account.auth_token) throw new Error(`帳號「${account.label}」還沒登入`);
  const client = await clientFromToken(
    { accessToken: account.auth_token, refreshToken: account.refresh_token, expire: account.token_expire },
    {
      // 一次 invocation 內再換 token 時用（cold start 那次由下面的 persistCredential 收）
      onCredential: (c) => {
        const body = credentialFields(c);
        if (Object.keys(body).length) patch("line_note_accounts", `id=eq.${account.id}`, body).catch(() => {});
      },
      // E2EE 金鑰（讀加密群組聊天用，20261101000150）：DB 有就塞回去；linejs 自己找到新的就存回 DB
      e2eeKeys: account.e2ee_keys ?? null,
      onE2EE: (keys) => {
        account.e2ee_keys = keys;
        patch("line_note_accounts", `id=eq.${account.id}`, { e2ee_keys: keys }).catch(() => {});
      },
    },
  );
  await persistCredential(account, client);
  clients.set(account.id, client);
  return client;
}

// LINE 只讓**原作者**改／刪自己的貼文、只讓**原發送者**收回自己送出的訊息。社群換綁帳號之後
// （2026-10-06 泰山／松山／三峽從「小幫手99號」改綁「小幫手」），拿社群現在的帳號去動舊貼文一律
// 403「您沒有執行此操作的權限」—— 讀留言、按讚、留言用哪個會員帳號都行，所以只有這幾條路會中。
// 當時 332 篇還在開的貼文是別的帳號發的。
// 做法：從 line_note_jobs 找這篇 kind=post（改／刪）或 kind=share（收回卡片）跑成功的那支，
// 用它的 account_id；找不到（9/9 之前的舊資料、讀留言時撿回來的貼文）或那個帳號已登出才退回社群現在的帳號。
async function actorAccountId(postId: number, kind: "post" | "share", fallback: number): Promise<number> {
  const rows = await rest(
    `line_note_jobs?post_id=eq.${postId}&kind=eq.${kind}&status=eq.done&select=account_id&order=finished_at.desc&limit=1`,
  ).catch(() => null);
  const id = Number(rows?.[0]?.account_id);
  if (!id || id === Number(fallback)) return fallback;
  const acct = (await rest(`line_note_accounts?id=eq.${id}&select=id,status,auth_token`).catch(() => null))?.[0];
  if (!acct?.auth_token || acct.status !== "active") return fallback;
  log(`👤 貼文 ${postId} 當初是帳號 ${id} ${kind === "post" ? "發的" : "分享的"}，用它來動（社群現在綁 ${fallback}）`);
  return id;
}

// ── 登入（後台按鈕直接呼叫） ────────────────────────────────────────────────
// ⚠ 同一個帳號可能同時有兩趟登入在跑（連點兩下、兩個分頁；2026-10-05「小幫手99號」
//   兩趟差 14 秒）。先掃完的那趟把帳號寫成 active，後到的那趟等到 deadline 才 timeout，
//   原本會無條件把帳號蓋成 error ——「等太久沒掃 QR」—— 其實 token 好端端的，但排程只撿
//   status='active' 的帳號，整組社群就這樣停擺。所以：
//   1. 已經有一趟在等 QR（running 的 login job 還沒過 deadline）就不要再開第二趟；
//   2. QR / PIN / timeout 的寫回一律只在帳號還是 pending_qr 時才寫，別去動別人剛登成功的結果。
async function doLogin(accountId: number) {
  const account = await loadAccount(accountId);
  if (account.status === "pending_qr") {
    const since = new Date(Date.now() - LOGIN_DEADLINE_MS).toISOString();
    const running = await rest(
      `line_note_jobs?account_id=eq.${accountId}&kind=eq.login&status=eq.running&started_at=gte.${encodeURIComponent(since)}&select=id&limit=1`,
    );
    if (running?.[0]) {
      log(`[login ${account.label}] 已有 job#${running[0].id} 在等 QR，不再開第二趟`);
      return { ok: true, pending: true, job_id: running[0].id };
    }
  }
  await patch("line_note_accounts", `id=eq.${accountId}`, {
    status: "pending_qr", qr_image: null, qr_url: null, pin_code: null, last_error: null,
  });
  const job = (await rest("line_note_jobs", {
    method: "POST",
    body: { tenant_id: account.tenant_id, kind: "login", account_id: accountId, status: "running", started_at: new Date().toISOString() },
  }))?.[0];
  try {
    const client = await loginByQr({
      deadlineMs: LOGIN_DEADLINE_MS,
      async onQr(url) {
        let qr_image: string | null = null;
        try { qr_image = await QRCode.toDataURL(url, { width: 320, margin: 1 }); } catch (e) { log("qrcode 產圖失敗:", (e as any)?.message ?? e); }
        await patch("line_note_accounts", `id=eq.${accountId}&status=eq.pending_qr`, { qr_url: url, qr_image, pin_code: null });
        log(`[login ${account.label}] QR 已送到後台`);
      },
      async onPin(pin) {
        await patch("line_note_accounts", `id=eq.${accountId}&status=eq.pending_qr`, { pin_code: pin });
      },
    });
    const me = whoami(client);
    // ⚠ refresh_token 一定要跟著存。只存 auth_token 的話 7 天後 access token 到期就沒得換，
    //   帳號整組停擺、只能再叫人掃一次 QR（2026-09-20 的 MUST_REFRESH_V3_TOKEN）。
    const cred = await readCredential(client);
    // E2EE 私鑰：登入這一刻 LINE 才會交過來，沒存就讀不了加密的群組聊天（20261101000150）
    const e2ee = readE2EEKeys(client);
    if (!Object.keys(e2ee).length) log(`⚠ 帳號 ${accountId} 登入成功但沒拿到 E2EE 金鑰，加密的群組聊天會讀不到`);
    await patch("line_note_accounts", `id=eq.${accountId}`, {
      status: "active", line_mid: me.mid, display_name: me.displayName,
      ...(Object.keys(e2ee).length ? { e2ee_keys: e2ee } : {}),
      ...credentialFields({ ...cred, accessToken: cred.accessToken || client.base.authToken }),
      qr_image: null, qr_url: null, pin_code: null, last_error: null, last_seen_at: new Date().toISOString(),
    });
    if (!cred.refreshToken) log(`⚠ 帳號 ${accountId} 登入成功但沒拿到 refresh token，7 天後會需要重新掃 QR`);
    // 登入完馬上把這個帳號的群組／社群拉進來，店家不用再自己按一次同步
    let synced: any = null;
    try { synced = await syncCommunities(accountId, await listHomes(client, VERBOSE)); }
    catch (e) { log("登入後同步社群失敗（略過）:", (e as any)?.message ?? e); }
    if (job) await patch("line_note_jobs", `id=eq.${job.id}`, { status: "done", result: { ...me, sync: synced }, finished_at: new Date().toISOString() });
    return { ok: true, ...me, sync: synced };
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    // 只在「還在等這趟的 QR」時才標 error；另一趟已經登成功（active）就不要蓋掉它
    await patch("line_note_accounts", `id=eq.${accountId}&status=eq.pending_qr`, { status: "error", last_error: msg.slice(0, 1000), qr_image: null, qr_url: null, pin_code: null });
    if (job) await patch("line_note_jobs", `id=eq.${job.id}`, { status: "failed", error: msg.slice(0, 2000), finished_at: new Date().toISOString() });
    return { ok: false, error: msg };
  }
}

// ── 工作 ────────────────────────────────────────────────────────────────────
async function jobLogout(job: any) {
  const account = await loadAccount(job.account_id);
  const client = clients.get(account.id) ?? (account.auth_token ? await clientFor(account).catch(() => null) : null);
  if (client) { try { await client.base.auth.logoutZ(); } catch { /* token 可能早就失效，略過 */ } }
  clients.delete(account.id);
  await patch("line_note_accounts", `id=eq.${account.id}`, {
    status: "logged_out", auth_token: null, refresh_token: null, token_expire: null,
    qr_image: null, qr_url: null, pin_code: null, last_error: null,
  });
  return { ok: true };
}

async function jobListHomes(job: any) {
  const account = await loadAccount(job.account_id);
  const client = await clientFor(account);
  // diag：各來源抓到幾個／哪一段失敗，清單少東西時直接看 line_note_jobs.result 就知道卡在哪
  const diag: Record<string, unknown> = {};
  const homes = await listHomes(client, VERBOSE, diag);
  return { homes, diag, sync: await syncCommunities(job.account_id, homes) };
}

// 社群清單跟著帳號走：帳號加入的群組／社群自己出現在後台，不用手動貼 homeId。
// 新長出來的一律是關的（不監聽、不自動發文）—— 備用帳號身上常有私人群組。
// 既有的只更新名字，設定一個字都不動；店家刪掉過的不會再長回來。
async function syncCommunities(accountId: number, homes: any[]) {
  try {
    const r = await rpc("rpc_line_note_community_sync", {
      p_account_id: accountId,
      p_homes: (homes ?? []).map((h: any) => ({ homeId: h.homeId, name: h.name, kind: h.kind })),
    });
    const row = Array.isArray(r) ? r[0] : r;
    log(`社群同步：新增 ${row?.out_added ?? 0}、更新 ${row?.out_updated ?? 0}、略過 ${row?.out_skipped ?? 0}`);
    return row ?? null;
  } catch (e) {
    log("社群同步失敗（略過，不影響列清單）:", (e as any)?.message ?? e);
    return null;
  }
}

function resolveImageUrl(p: unknown): string | null {
  if (!p || typeof p !== "string") return null;
  if (/^https?:\/\//i.test(p)) return p;
  return `${SUPABASE_URL}/storage/v1/object/public/${PRODUCTS_BUCKET}/${p.replace(/^\/+/, "")}`;
}

// 沒有 sharp：只帶原本就是 JPEG 的圖（PNG / WebP 略過並記 log）
// 要附哪些圖：團封面 + 每個品項的商品圖（同一張只算一次 —— 一個商品底下的品項常常共用圖）
function postImageUrls(payload: any): string[] {
  const urls: string[] = [];
  const push = (u: unknown) => { const r = resolveImageUrl(u); if (r && !urls.includes(r)) urls.push(r); };
  push(payload.campaign?.cover_image_url);
  for (const it of payload.items ?? []) for (const img of it.images ?? []) push(img);
  return urls.slice(0, MAX_POST_IMAGES);
}

async function collectPostImages(payload: any): Promise<{ bytes: Uint8Array; type: string }[]> {
  if (Deno.env.get("LINE_POST_NO_IMAGE")) return [];
  const out: { bytes: Uint8Array; type: string }[] = [];
  for (const url of postImageUrls(payload)) {
    try {
      const r = await fetch(url);
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      // JPEG 以外也收 PNG（線上商品圖有 496 張 PNG）。GIF / WebP LINE 記事本吃不到，跳過。
      const ct = (r.headers.get("content-type") ?? "").toLowerCase();
      const type = /jpe?g/.test(ct) || /\.jpe?g(\?|$)/i.test(url) ? "image/jpeg"
                 : /png/.test(ct) || /\.png(\?|$)/i.test(url) ? "image/png"
                 : null;
      if (!type) { log(`圖片格式不支援（${ct}），略過：${url}`); continue; }
      out.push({ bytes: new Uint8Array(await r.arrayBuffer()), type });
    } catch (e) {
      log(`圖片略過 ${url}：${(e as any)?.message ?? e}`);
    }
  }
  return out;
}

async function jobPost(job: any) {
  const cur = await rest(`line_note_posts?id=eq.${job.post_id}&select=id,tenant_id,community_id,campaign_id,status,line_post_id,share_state`);
  if (cur?.[0]?.status === "posted") return { skipped: "already posted", postId: cur[0].line_post_id };
  const payload = await rpc("rpc_line_note_post_payload", { p_post_id: job.post_id });
  if (!payload) throw new Error(`post ${job.post_id} not found`);
  const account = await loadAccount(payload.account_id);
  const client = await clientFor(account);
  let text = renderPost(payload);
  const images = await collectPostImages(payload);
  try {
    // 發之前先掃一次記事本：小幫手已經手貼過這團（開團前先貼、或兩邊同時動手）就不再發第二篇，
    // 直接把那篇認進來（比對規則跟 discoverPosts 同一套）。老闆 9/27：「掃一下記事本有沒有
    // 重覆的，有的話就不發記事本」。掃失敗照常發文 —— 漏掃頂多重複一篇，不發才是漏單。
    const dup = cur?.[0]
      ? await findExistingCampaignPost(client, payload.home_id, cur[0]).catch((e) => { log("掃重複貼文失敗（照常發文）:", (e as any)?.message ?? e); return null; })
      : null;
    let post: any = null;
    let postId: string | null = null;
    let resolved: string | null = null;
    let postedAt = new Date().toISOString();
    if (dup) {
      postId = String(dup.postId);
      text = String(dup.text ?? text);
      postedAt = dup.createdAt ?? postedAt;
      resolved = "adopted";
      log(`記事本已有這團的貼文 ${postId}，不再發、直接認進來：${postTitle(text)}`);
      // discoverPosts 可能先把它存成「未認出團」了，那筆刪掉，免得同一篇兩列
      await rest(`line_note_posts?community_id=eq.${cur[0].community_id}&line_post_id=eq.${postId}&status=eq.unlinked&id=neq.${job.post_id}`,
        { method: "DELETE", prefer: "return=minimal" }).catch((e) => log(`清重複的未認出紀錄失敗（略過）：${(e as any)?.message ?? e}`));
    } else {
      post = await createNotePost(client, payload.home_id, { text, images, verbose: VERBOSE });
      // create.json 的回應撿不到貼文 id 時（線上 9/11 ～ 9/17 發的 38 篇全是這樣），馬上用 list 把
      // 剛發的那篇對回來 —— 沒有 line_post_id 就讀不到留言，客人的 +1 一則都不會變成訂單。
      postId = post.postId ? String(post.postId) : null;
      if (!postId) {
        postId = await findPostIdByText(client, payload.home_id, text).catch((e) => { log("補對貼文 id 失敗:", (e as any)?.message ?? e); return null; });
        resolved = postId ? "list" : null;
      }
    }
    // 分享到聊天室：社群節奏是「立刻」才在這裡順手分享；其他節奏由 _line_note_release_scheduled
    // 依時段放行（share_state='scheduled' → 'sharing' + share 工作 → jobShare）。
    // 分享失敗不算發文失敗（貼文已經在記事本上了），錯誤留在畫面上就好。
    // 已標 posted 的工作不會重跑（上面的 skipped），所以不會重複分享。
    let shareError: string | null = null;
    let sharedTo: string | null = null;
    const cm = (await rest(`line_note_communities?home_id=eq.${encodeURIComponent(payload.home_id)}&account_id=eq.${payload.account_id}&select=id,home_id,share_chat_mid,post_mode&limit=1`))?.[0]
      ?? { id: job.community_id, home_id: payload.home_id, share_chat_mid: null, post_mode: "immediate" };
    const shareNow = postId && cur?.[0]?.share_state !== "scheduled" && cm.post_mode === "immediate";
    if (shareNow) {
      try {
        const r = await shareWithMemo(client, cm, postId);
        sharedTo = r.chatMid;
        await recordShare(job.post_id, r);
      } catch (e) {
        shareError = String((e as any)?.message ?? e);
        log("分享貼文到聊天失敗:", shareError);
      }
    }
    // 分享時被 LINE 限制：帳號先停，後面排隊的工作才不會繼續硬打
    if (shareError && isLineBackoff(shareError)) await pauseAccount(payload.account_id, shareError);
    await patch("line_note_posts", `id=eq.${job.post_id}`, {
      status: "posted", line_post_id: postId, text, posted_at: postedAt,
      ...(shareNow ? (sharedTo ? { share_state: "shared", shared_at: new Date().toISOString() } : { share_state: "failed" }) : {}),
      // 還是沒有 id：貼文已經在 LINE 上了，先標 posted，錯誤留在畫面上；下次讀取 discoverPosts
      // 會用 🔖 團號把 id 補回來，補到才開始讀留言。
      last_error: !postId
        ? "發文成功但沒拿到 LINE 貼文 id；下次讀取會用 🔖 團號自動補認，補到前讀不到留言（也沒分享到聊天）"
        : shareError ? `發文成功，但分享到聊天失敗：${shareError}`.slice(0, 1000) : null,
    });
    return {
      postId, title: postTitle(text), images: images.length, sharedTo,
      ...(shareError ? { shareError: shareError.slice(0, 300) } : {}),
      ...(resolved ? { resolved } : {}),
      // 留一份回應的樣子，下次才對得出 id 到底長在哪一層
      ...(dup || post?.postId ? {} : { createRaw: JSON.stringify(post?.rawCreate ?? null).slice(0, 600) }),
    };
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    // 被 LINE 暫時限制：維持「排隊中」，runJob 會把工作退回去、等帳號解禁再發（放棄時才由 runJob 標失敗）
    await patch("line_note_posts", `id=eq.${job.post_id}`, isLineBackoff(msg)
      ? { status: "queued", text, last_error: RESTRICT_HINT }
      : { status: "failed", text, last_error: msg.slice(0, 1000) });
    throw e;
  }
}

// 記事本上有沒有「已經是這一團」的貼文（小幫手手貼的）。
// 只看最近 7 天被動過的貼文（老闆 9/27：7 天就好）；比對走 discoverPosts 那一套兩池規則（先開團中／已收單，
// 再已結單），命中的團要剛好是這一列的團才算。已經認給別團／別列的貼文跳過。
const DUP_SCAN_DAYS = 7;
async function findExistingCampaignPost(client: any, homeId: string, row: any): Promise<any | null> {
  if (!row?.campaign_id || !row?.tenant_id) return null;
  const cand = await loadCandidates(row.tenant_id);
  const since = new Date(Date.now() - DUP_SCAN_DAYS * 86400_000).toISOString();
  const posts = await listPosts(client, homeId, { limit: 60, since, verbose: VERBOSE });
  const taken = new Set<string>(
    ((await rest(`line_note_posts?community_id=eq.${row.community_id}&campaign_id=not.is.null&line_post_id=not.is.null&id=neq.${row.id}&select=line_post_id`)) ?? [])
      .map((p: any) => String(p.line_post_id)));
  for (const n of posts) {
    if (!n.postId || taken.has(String(n.postId))) continue;
    const hit = matchTwoPass(String(n.text ?? ""), n.createdAt, cand);
    if (hit && Number(hit.id) === Number(row.campaign_id)) return n;
  }
  return null;
}

// 剛發出去的貼文在 list 裡長什麼樣：先認 🔖 團號章（系統發的一定有），沒章就比整篇內文。
// 只看最近 10 分鐘內建立的，免得對到小幫手先前手貼的同一團。
async function findPostIdByText(client: any, homeId: string, text: string): Promise<string | null> {
  const tag = extractPostTag(text);
  const want = normalizeForMatch(text);
  const posts = await listPosts(client, homeId, { limit: 30, verbose: VERBOSE });
  const cutoff = Date.now() - 10 * 60_000;
  const hit = posts.find((p: any) => {
    if (!p.postId) return false;
    const created = Date.parse(p.createdAt ?? "") || 0;
    if (created && created < cutoff) return false;
    const pt = String(p.text ?? "");
    return tag ? extractPostTag(pt) === tag : normalizeForMatch(pt) === want;
  });
  if (hit) log(`用 list 補對到剛發的貼文 id：${hit.postId}`);
  return hit ? String(hit.postId) : null;
}

// 刪掉 LINE 上那篇貼文，成功才連後台紀錄一起清掉。
//
// 順序不能反：先清紀錄再刪 LINE，萬一 LINE 那邊失敗（帳號掉線最常見），
// 貼文還躺在社群裡收留言，後台卻已經看不到它 —— 那些留言之後會被 discoverPosts
// 當成新貼文重新認一次，變成沒人管的孤兒。
//
// 反過來（LINE 刪掉了、清紀錄失敗）頂多留一列指向不存在貼文的紀錄，
// 使用者再按一次「只清後台紀錄」就好，不會有人撲空。
async function deletePost(postId: number, callerTenant: string | null) {
  const rows = await rest(
    `line_note_posts?id=eq.${postId}` +
    `&select=id,tenant_id,line_post_id,share_message_ids,line_note_communities(home_id,account_id,share_from_community_id)`);
  const post = rows?.[0];
  if (!post) return { ok: false, error: "找不到這篇貼文" };
  // service_role 沒有 RLS，跨 tenant 的檢查只能自己來
  if (callerTenant && post.tenant_id !== callerTenant) return { ok: false, error: "這篇貼文不屬於你的帳戶" };
  if (!post.line_post_id) return { ok: false, error: "這篇沒有發到 LINE（沒有貼文 id），直接清紀錄就好", noLinePost: true };

  // 分享到聊天室的卡片先收回（記得住 id 的才收得回；收不回不擋刪貼文，卡片點進去會是「貼文已刪除」）
  let unsent = 0, unsendFailed = 0;
  try {
    const commAcct = post.line_note_communities.account_id;
    const sharer = await clientFor(await loadAccount(await actorAccountId(postId, "share", commAcct)));
    ({ unsent, failed: unsendFailed } = await recallShares(sharer, post.share_message_ids));
    // 子群列的 line_post_id 是母社群那篇：只收回分享卡片，記事本貼文留給母社群那一列管
    if (!post.line_note_communities.share_from_community_id) {
      const author = await clientFor(await loadAccount(await actorAccountId(postId, "post", commAcct)));
      await deleteNotePost(author, post.line_note_communities.home_id, post.line_post_id, { verbose: VERBOSE });
    }
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    await patch("line_note_posts", `id=eq.${postId}`, { last_error: msg.slice(0, 1000) }).catch(() => {});
    return { ok: false, error: msg };
  }
  await rest(`line_note_jobs?post_id=eq.${postId}&status=in.(queued,running)`, { method: "DELETE", prefer: "return=minimal" }).catch(() => {});
  await rest(`line_note_posts?id=eq.${postId}`, { method: "DELETE", prefer: "return=minimal" });
  log(`🗑 貼文 ${postId}（LINE ${post.line_post_id}）已從記事本刪除，後台紀錄一併清掉；收回分享 ${unsent} 則${unsendFailed ? `、失敗 ${unsendFailed} 則` : ""}`);
  return { ok: true, linePostId: post.line_post_id, unsent, unsendFailed };
}

// 把分享到聊天室的卡片收回。回 unsent / failed 數與**還收不回的那幾則**（留在紀錄上，下次再試）。
// 2026-09-25 實測：LINE 對「分享貼文」卡片的 unsend 回 ILLEGAL_ARGUMENT（一般文字收得回）、
// destroyMessage 要社群管理員（小幫手不是 → FORBIDDEN）。先收回、不行再試刪除；都不行就留著，
// 刪貼文的話卡片點進去會是「貼文已刪除」。小幫手升成社群管理員後 destroy 那條就通了。
async function recallShares(client: any, ids: unknown): Promise<{ unsent: number; failed: number; remaining: any[] }> {
  let unsent = 0, failed = 0;
  const remaining: any[] = [];
  for (const m of (Array.isArray(ids) ? ids : [])) {
    try { await unsendChatMessage(client, m.chat, m.id); unsent++; continue; }
    catch (e) { log(`收回分享訊息 ${m.id} 失敗：${(e as any)?.message ?? e}`); }
    try {
      if (String(m.chat)[0] === "m") { await client.base.square.destroyMessage({ squareChatMid: m.chat, messageId: String(m.id) }); unsent++; continue; }
    } catch (e) { log(`刪除分享訊息 ${m.id} 失敗：${(e as any)?.message ?? e}`); }
    failed++;
    remaining.push(m);
  }
  return { unsent, failed, remaining };
}

// 只收回聊天室的分享卡片、記事本貼文留著（老闆 9/27：分享要能手動、也要能回收）。
// 後台直接呼叫、當場回結果。收回後 share_state 退回 none（等於「未分享」，可以再按分享）；
// 一則都收不回就維持 shared，錯誤寫在 last_error。
async function unsharePost(postId: number, callerTenant: string | null) {
  const rows = await rest(`line_note_posts?id=eq.${postId}&select=id,tenant_id,share_state,share_message_ids,line_note_communities(account_id)`);
  const post = rows?.[0];
  if (!post) return { ok: false, error: "找不到這篇貼文" };
  if (callerTenant && post.tenant_id !== callerTenant) return { ok: false, error: "這篇貼文不屬於你的帳戶" };
  const ids = Array.isArray(post.share_message_ids) ? post.share_message_ids : [];
  if (ids.length === 0) {
    return { ok: false, error: "後台沒有記到這篇分享出去的訊息（9/25 之前分享的、或分享時沒抓到訊息 id），收不回來，只能到 LINE 手動收回" };
  }
  try {
    const client = await clientFor(await loadAccount(await actorAccountId(postId, "share", post.line_note_communities.account_id)));
    const r = await recallShares(client, ids);
    if (r.unsent === 0) {
      const msg = `收回分享失敗：${r.failed} 則都收不回（LINE 不讓小幫手收回這種卡片；升成社群管理員就可以）`;
      await patch("line_note_posts", `id=eq.${postId}`, { last_error: msg.slice(0, 1000) }).catch(() => {});
      return { ok: false, error: msg, ...r };
    }
    await patch("line_note_posts", `id=eq.${postId}`, {
      share_message_ids: r.remaining,
      ...(r.remaining.length === 0 ? { share_state: "none", shared_at: null } : {}),
      last_error: r.failed ? `收回分享：${r.unsent} 則收回、${r.failed} 則收不回`.slice(0, 1000) : null,
    });
    log(`↩ 貼文 ${postId} 收回分享 ${r.unsent} 則${r.failed ? `、失敗 ${r.failed} 則` : ""}`);
    return { ok: true, unsent: r.unsent, failed: r.failed };
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    await patch("line_note_posts", `id=eq.${postId}`, { last_error: `收回分享失敗：${msg}`.slice(0, 1000) }).catch(() => {});
    return { ok: false, error: msg };
  }
}

// 回收貼文：LINE 上那篇刪掉、分享卡片收回，但後台紀錄**留著**（status='recalled'、line_post_id 清空），
// 留言與已加的單都還在，這個社群可以直接再發一次（同一列會被 rpc_line_note_queue_post(s) 覆寫成 queued）。
// 跟「刪除貼文」的差別就是不清紀錄。老闆 9/27：「發出也要可以回收」。
// 順序同 deletePost：LINE 先刪、成功才改紀錄。子群那幾列的 line_post_id 是母社群這篇 → 一起收回分享、標回收。
async function recallPost(postId: number, callerTenant: string | null) {
  const rows = await rest(
    `line_note_posts?id=eq.${postId}` +
    `&select=id,tenant_id,line_post_id,share_message_ids,line_note_communities(home_id,account_id,share_from_community_id)`);
  const post = rows?.[0];
  if (!post) return { ok: false, error: "找不到這篇貼文" };
  if (callerTenant && post.tenant_id !== callerTenant) return { ok: false, error: "這篇貼文不屬於你的帳戶" };
  if (!post.line_post_id) return { ok: false, error: "這篇沒有發到 LINE（沒有貼文 id），沒有東西可以回收" };
  if (post.line_note_communities.share_from_community_id) return { ok: false, error: "這是子群的分享列，記事本貼文在母社群那一列；要收回子群的卡片請按「回收分享」" };

  let unsent = 0, unsendFailed = 0, subRows = 0;
  try {
    const commAcct = post.line_note_communities.account_id;
    const client = await clientFor(await loadAccount(await actorAccountId(postId, "share", commAcct)));
    const r = await recallShares(client, post.share_message_ids);
    unsent += r.unsent; unsendFailed += r.failed;
    // 子群列：同一篇的分享卡片一起收（各列的卡片是各自那趟 share job 的帳號送的）
    const subs = (await rest(`line_note_posts?line_post_id=eq.${encodeURIComponent(post.line_post_id)}&id=neq.${postId}&select=id,share_message_ids`)) ?? [];
    for (const sub of subs) {
      const subClient = await clientFor(await loadAccount(await actorAccountId(sub.id, "share", commAcct)));
      const rs = await recallShares(subClient, sub.share_message_ids);
      unsent += rs.unsent; unsendFailed += rs.failed;
      await patch("line_note_posts", `id=eq.${sub.id}`, {
        status: "recalled", line_post_id: null, share_state: "none", shared_at: null, share_message_ids: rs.remaining,
        last_error: rs.failed ? `回收：${rs.failed} 則分享卡片收不回`.slice(0, 1000) : null,
      }).catch(() => {});
      subRows++;
    }
    const author = await clientFor(await loadAccount(await actorAccountId(postId, "post", commAcct)));
    await deleteNotePost(author, post.line_note_communities.home_id, post.line_post_id, { verbose: VERBOSE });
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    await patch("line_note_posts", `id=eq.${postId}`, { last_error: msg.slice(0, 1000) }).catch(() => {});
    return { ok: false, error: msg };
  }
  await rest(`line_note_jobs?post_id=eq.${postId}&status=in.(queued,running)`, { method: "DELETE", prefer: "return=minimal" }).catch(() => {});
  await patch("line_note_posts", `id=eq.${postId}`, {
    status: "recalled", line_post_id: null, share_state: "none", shared_at: null, share_message_ids: [],
    last_error: unsendFailed ? `已回收（LINE 貼文 ${post.line_post_id} 已刪除）；${unsendFailed} 則分享卡片收不回`.slice(0, 1000) : null,
  });
  log(`↩ 貼文 ${postId}（LINE ${post.line_post_id}）已回收：記事本刪除、收回分享 ${unsent} 則${unsendFailed ? `、失敗 ${unsendFailed} 則` : ""}${subRows ? `、子群列 ${subRows}` : ""}`);
  return { ok: true, linePostId: post.line_post_id, unsent, unsendFailed, subRows };
}

// 品項 / 金額改了，把 LINE 上那篇改成現在的內容（文字重算、圖片重傳）。
// 後台直接呼叫、當場回結果（跟 deletePost 一樣不排 job）：改錯要馬上知道。
// 只動貼文本體，line_post_id 不變，底下的留言、已加的單都不受影響。
async function updatePost(postId: number, callerTenant: string | null) {
  const rows = await rest(`line_note_posts?id=eq.${postId}&select=id,tenant_id,status,line_post_id,line_note_communities(share_from_community_id)`);
  const post = rows?.[0];
  if (!post) return { ok: false, error: "找不到這篇貼文" };
  if (callerTenant && post.tenant_id !== callerTenant) return { ok: false, error: "這篇貼文不屬於你的帳戶" };
  if (!post.line_post_id) return { ok: false, error: "這篇還沒發到 LINE（沒有貼文 id），沒有東西可以更新" };
  if (post.line_note_communities?.share_from_community_id) return { ok: false, error: "這是子群的分享，貼文本體在母社群那一列，請更新那一篇" };

  const payload = await rpc("rpc_line_note_post_payload", { p_post_id: postId });
  if (!payload) return { ok: false, error: "讀不到這篇貼文的內容" };
  const text = renderPost(payload);
  try {
    const account = await loadAccount(await actorAccountId(postId, "post", payload.account_id));
    const client = await clientFor(account);
    const images = await collectPostImages(payload);
    await updateNotePost(client, payload.home_id, post.line_post_id, { text, images, verbose: VERBOSE });
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    await patch("line_note_posts", `id=eq.${postId}`, { last_error: `更新貼文失敗：${msg}`.slice(0, 1000) }).catch(() => {});
    return { ok: false, error: msg };
  }
  await patch("line_note_posts", `id=eq.${postId}`, { text, last_error: null });
  log(`✏️ 貼文 ${postId}（LINE ${post.line_post_id}）已更新成最新內容`);
  return { ok: true, title: postTitle(text) };
}

// 子群（share_from_community_id 有值）：貼文在母社群的記事本上，分享的路由要走母社群的 home，
// 收的聊天室就是子群自己的 mid（m…／c…）。回 null = 不是子群。
type ShareCommunity = { id: number; home_id: string; share_chat_mid?: string | null; share_from_community_id?: number | null };
async function subChatTarget(c: ShareCommunity): Promise<{ homeId: string; chatMid: string } | null> {
  if (!c.share_from_community_id) return null;
  const parent = (await rest(`line_note_communities?id=eq.${c.share_from_community_id}&select=home_id`))?.[0];
  if (!parent?.home_id) throw new Error("找不到母社群，無法分享到子群");
  return { homeId: parent.home_id, chatMid: c.home_id };
}

// 分享到聊天室：社群的主聊天室找一次很貴（事件流 + 逐一 getSquareChat），找到就記在社群列上。
// 用記住的那間分享失敗（聊天室被刪／換了）→ 清掉重找一次。
async function shareWithMemo(client: any, community: ShareCommunity, linePostId: string) {
  const sub = await subChatTarget(community);
  if (sub) return await sharePostToChat(client, sub.homeId, linePostId, { chatMid: sub.chatMid, verbose: VERBOSE });
  const memo = community.share_chat_mid ?? null;
  try {
    const r = await sharePostToChat(client, community.home_id, linePostId, { chatMid: memo ?? undefined, verbose: VERBOSE });
    if (!memo && r.chatMid !== community.home_id) {
      await patch("line_note_communities", `id=eq.${community.id}`, { share_chat_mid: r.chatMid }).catch(() => {});
    }
    return r;
  } catch (e) {
    if (!memo) throw e;
    log(`用記住的聊天室 ${memo} 分享失敗，重找一次：${(e as any)?.message ?? e}`);
    await patch("line_note_communities", `id=eq.${community.id}`, { share_chat_mid: null }).catch(() => {});
    const r = await sharePostToChat(client, community.home_id, linePostId, { verbose: VERBOSE });
    if (r.chatMid !== community.home_id) {
      await patch("line_note_communities", `id=eq.${community.id}`, { share_chat_mid: r.chatMid }).catch(() => {});
    }
    return r;
  }
}

// 分享出去的那則訊息記在貼文上，刪貼文時收回
async function recordShare(postId: number, r: { chatMid: string; messageId?: string | null }) {
  if (!r?.messageId) return;
  await rpc("_line_note_append_share_msg", { p_post_id: postId, p_chat: r.chatMid, p_msg: r.messageId }).catch((e) => log(`記分享訊息 id 失敗：${(e as any)?.message ?? e}`));
}

// 把已經發出去的貼文（再）分享到聊天室：後台「分享到聊天室」鈕／發文當下分享失敗時的補救入口，後台直接呼叫。
async function sharePost(postId: number, callerTenant: string | null, body: any = {}) {
  const rows = await rest(`line_note_posts?id=eq.${postId}&select=id,tenant_id,line_post_id,last_error,line_note_communities(id,home_id,account_id,share_chat_mid,share_from_community_id)`);
  const post = rows?.[0];
  if (!post) return { ok: false, error: "找不到這篇貼文" };
  if (callerTenant && post.tenant_id !== callerTenant) return { ok: false, error: "這篇貼文不屬於你的帳戶" };
  if (!post.line_post_id) return { ok: false, error: "這篇還沒發到 LINE（沒有貼文 id），沒有東西可以分享" };
  try {
    const account = await loadAccount(post.line_note_communities.account_id);
    const r = await shareWithMemo(await clientFor(account), post.line_note_communities, post.line_post_id);
    await recordShare(postId, r);
    await patch("line_note_posts", `id=eq.${postId}`, {
      share_state: "shared", shared_at: new Date().toISOString(),
      ...(String(post.last_error ?? "").includes("分享到聊天失敗") ? { last_error: null } : {}),
    }).catch(() => {});
    log(`📨 貼文 ${postId}（LINE ${post.line_post_id}）已分享到 ${r.chatMid}`);
    return { ok: true, chatMid: r.chatMid, ...(body?.debug ? { raw: r.res } : {}) };
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    await patch("line_note_posts", `id=eq.${postId}`, { share_state: "failed", last_error: `分享到聊天失敗：${msg}`.slice(0, 1000) }).catch(() => {});
    return { ok: false, error: msg };
  }
}

// 節奏放行的分享（_line_note_release_scheduled 排的 kind='share'）：把已經在記事本上的貼文分享到聊天室。
async function jobShare(job: any) {
  const rows = await rest(`line_note_posts?id=eq.${job.post_id}&select=id,tenant_id,line_post_id,share_state,group_buy_campaigns(name,status),line_note_communities(id,home_id,account_id,share_chat_mid,share_from_community_id)`);
  const p = rows?.[0];
  if (!p) throw new Error(`post ${job.post_id} not found`);
  if (p.share_state === "shared") return { skipped: "already shared" };
  if (!p.line_post_id) {
    await patch("line_note_posts", `id=eq.${p.id}`, { share_state: "failed", last_error: "沒有 LINE 貼文 id，無法分享到聊天" }).catch(() => {});
    return { skipped: "no_line_post_id" };
  }
  if (p.group_buy_campaigns?.status !== "open") {
    await patch("line_note_posts", `id=eq.${p.id}`, { share_state: "skipped" }).catch(() => {});
    return { skipped: `campaign ${p.group_buy_campaigns?.status}` };
  }
  const client = await clientFor(await loadAccount(p.line_note_communities.account_id));
  try {
    const r = await shareWithMemo(client, p.line_note_communities, p.line_post_id);
    await recordShare(p.id, r);
    await patch("line_note_posts", `id=eq.${p.id}`, { share_state: "shared", shared_at: new Date().toISOString(), last_error: null });
    log(`📨 貼文 ${p.id}（${p.group_buy_campaigns?.name ?? ""}）依節奏分享到 ${r.chatMid}`);
    return { shared: true, chatMid: r.chatMid };
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    // 被 LINE 暫時限制：維持 sharing，runJob 退回排隊等解禁（放棄時才由 runJob 標失敗）
    await patch("line_note_posts", `id=eq.${p.id}`, isLineBackoff(msg)
      ? { last_error: `分享到聊天：${RESTRICT_HINT}` }
      : { share_state: "failed", last_error: `分享到聊天失敗：${msg}`.slice(0, 1000) }).catch(() => {});
    throw e;
  }
}

// 後台「解析規則」分頁存的設定。每篇讀留言時現查（不放模組層級：isolate 會跨請求重用，
// 快取起來的話改完規則要等 isolate 換掉才生效）。查不到＝預設規則。
async function loadParseConfig(tenantId: string) {
  const rows = await rest(`line_note_parse_settings?tenant_id=eq.${tenantId}&select=config`).catch(() => null);
  return normalizeParseConfig(Array.isArray(rows) ? rows[0]?.config : null);
}

async function readPost(client: any, post: any) {
  const comments = await listComments(client, post.home_id, post.line_post_id, { verbose: VERBOSE });
  const parseCfg = await loadParseConfig(post.tenant_id);
  if (comments.length) {
    const rows = comments.map((c: any) => {
      const parsed = parseNoteComment(c.text, c.authorName ?? "", parseCfg);
      return {
        tenant_id: post.tenant_id, post_id: post.id, line_comment_id: String(c.commentId ?? ""),
        commenter_id: c.authorMid ?? null, commenter_name: c.authorName ?? null, text: c.text ?? "",
        commented_at: c.createdAt ?? null, member_no_hint: parsed.memberNo, parsed: parsed.orders,
      };
    }).filter((r: any) => r.line_comment_id);
    await rest(`line_note_comments?on_conflict=post_id,line_comment_id`, {
      method: "POST", body: rows, prefer: "resolution=ignore-duplicates,return=minimal",
    });
  }
  // 解析規則升級後，先前被判成「非下單」（parsed 空）的留言要有機會翻案：
  // upsert 是 ignore-duplicates，舊留言存的 parsed 不會自己更新（例：2026-09-14 前
  // 「加1」「打1」解析不出來）。這裡只動 parsed 還是空的 no_order 列，重解析出東西才退回
  // pending 讓下面那段照常加單；人工標過的 ignored/resolved 不碰。
  const stale = await rest(
    `line_note_comments?post_id=eq.${post.id}&status=eq.no_order` +
    `&select=id,text,commenter_name,parsed`).catch(() => []);
  for (const c of stale ?? []) {
    if (Array.isArray(c.parsed) && c.parsed.length) continue;
    const p = parseNoteComment(c.text ?? "", c.commenter_name ?? "", parseCfg);
    if (!p.orders.length) continue;
    await patch("line_note_comments", `id=eq.${c.id}`, {
      parsed: p.orders, member_no_hint: p.memberNo, status: "pending", error: null, processed_at: null,
    }).catch(() => {});
  }
  // 小幫手宣布結單之後，這篇就不再自動加單、也不再讀（詳見 detectClosing）
  const closer = await detectClosing(post);
  const pendingAll = await rest(
    `line_note_comments?post_id=eq.${post.id}&status=eq.pending` +
    `&select=id,commented_at&order=commented_at.asc,id.asc`);
  // 結單之後才進來的留言不自動加單，留在「待處理」讓小幫手自己判斷要不要補。
  // 宣告本身也不進加單流程（「結單囉 A+1」這種寫法不該被當成訂單）。
  const pending = closer
    ? (pendingAll ?? []).filter((c: any) => Number(c.id) !== Number(closer.id) && beforeOrSame(c, closer))
    : (pendingAll ?? []);
  const late = Math.max((pendingAll?.length ?? 0) - pending.length - (closer ? 1 : 0), 0);
  let ordered = 0, other = 0;
  for (const c of pending ?? []) {
    try {
      const r = await rpc("rpc_line_note_apply_comment", { p_comment_id: c.id });
      const st = Array.isArray(r) ? r[0]?.out_status : r?.out_status;
      if (st === "ordered") ordered++; else other++;
    } catch (e) {
      other++;
      await patch("line_note_comments", `id=eq.${c.id}`, { status: "error", error: String((e as any)?.message ?? e).slice(0, 1000) }).catch(() => {});
    }
  }
  const upd: Record<string, unknown> = {
    last_read_at: new Date().toISOString(), comment_count: comments.length, last_error: null,
  };
  if (closer) {
    upd.status = "closed";
    upd.closed_at = new Date().toISOString();
    upd.closed_reason = String(closer.text ?? "").slice(0, 200);
    upd.closed_comment_id = closer.id;
    // 宣告本身不是訂單，別讓它一直躺在「待處理」
    if (closer.status === "pending") {
      await patch("line_note_comments", `id=eq.${closer.id}`,
        { status: "ignored", resolution_note: "結單宣告，這篇貼文停止自動加單" }).catch(() => {});
    }
    log(`貼文 ${post.id} 讀到結單宣告，停止自動讀取：${String(closer.text ?? "").slice(0, 40)}`);
  }
  await patch("line_note_posts", `id=eq.${post.id}`, upd);
  return { comments: comments.length, pending: pending?.length ?? 0, ordered, other, closed: !!closer, late };
}

// 「結單」判定。誤判的代價是整團安靜地停止爬，所以只認宣告句 ——
// 客人問「什麼時候結單？」「還沒結單嗎」不算。
// 判過的結果寫回 is_closing_notice（NULL=沒判過 / TRUE=是 / FALSE=後台按過恢復讀取），
// 沒有這個三態的話，恢復讀取後下一次讀留言會立刻再撞到同一則、又關掉。
const CLOSE_RE = /結單|收單|截單|關單|關團|封單/;
const CLOSE_ASK_RE = /[?？]|嗎|呢|吧|何時|什麼時候|幾點|還沒|沒有|可以|要不要|是不是|準備|快要/;

function isClosingText(text: string): boolean {
  const t = String(text ?? "").replace(/\s+/g, "");
  return CLOSE_RE.test(t) && !CLOSE_ASK_RE.test(t);
}

function beforeOrSame(a: any, b: any): boolean {
  const ta = Date.parse(a.commented_at ?? "") || 0;
  const tb = Date.parse(b.commented_at ?? "") || 0;
  return ta !== tb ? ta < tb : Number(a.id) <= Number(b.id);
}

async function detectClosing(post: any): Promise<any | null> {
  const rows = await rest(
    `line_note_comments?post_id=eq.${post.id}&is_closing_notice=not.is.false` +
    `&select=id,text,status,commented_at,is_closing_notice&order=commented_at.asc,id.asc`);
  // 團關掉又重開（20260929030000）：重開之前的留言（含系統自己那則「本團已結單」）不算結單宣告，
  // 否則下一次讀取就又把這篇關回去。
  const reopened = Date.parse(post.reopened_at ?? "") || 0;
  let hit: any = null;
  for (const c of rows ?? []) {
    if (reopened && (Date.parse(c.commented_at ?? "") || 0) <= reopened) continue;
    if (c.is_closing_notice !== true && !isClosingText(c.text)) continue;
    if (c.is_closing_notice !== true) {
      await patch("line_note_comments", `id=eq.${c.id}`, { is_closing_notice: true }).catch(() => {});
    }
    hit = c;
    break;                                                 // 最早那則才算，後面的不用再看
  }
  return hit;
}

const REACT_BATCH = 80;                                  // 一次讀取最多按幾則（一則約 0.3 秒）
const REACT_MAX_MISS = 5;
const REACT_GIVE_UP = 3;                                 // 同一則連按 3 輪都失敗就放棄（客人多半把留言刪了）                                // 連續幾則按不動就停手（多半是 LINE 擋次數）

// 收到單的留言回按一個笑臉，讓客人知道「你的 +1 我收到了」。
// 只按 ordered / duplicate / resolved —— unmatched、error 還沒處理完，按了會讓客人以為收到了。
// 按過的記 reacted_at，下次讀留言不會重按。單一則失敗不影響其他則，也不影響讀留言本身。
//
// 兩件事情不能改回去：
//   1. **截止時間由呼叫端帶進來**（那一次 invocation 的預算），不可以寫成模組層級的
//      `const REACT_DEADLINE = Date.now() + 100_000` —— 模組是 isolate 啟動時求值一次，
//      isolate 會被下一分鐘的 tick 重複使用，於是「預算」從讀留言開始的那一刻就已經
//      用掉大半、甚至早就過期（那時整個按表情環節等於默默關掉）。
//   2. **一個社群挑一次、由新到舊**，不要擺在每篇貼文的讀取迴圈裡各挑各的。
//      擺在迴圈裡的話預算一定是在前面幾篇燒光，排在後面（= 最新那幾團）的貼文永遠輪不到：
//      2026-09-20 三峽店就是這樣，9/14 之後 53 則加單成功卻一個笑臉都沒有，最新那篇
//      （post 693、8 張新單）連續 6 天每次都排在隊伍最後，一次都沒按到。
//      由新到舊是因為「剛留言的那個人」才是還在等回應的人。
//
// LINE 對按表情有短時間內的次數上限：2026-09-20 補按積欠的笑臉時，**一輪剛好 30 則**
// 之後全部退 `code=115 無法對此記事本送出回應`，3 分鐘後再跑又能再按 30 則。
// 所以連續退件就停手（剩下的 reacted_at 還是 NULL，下次讀留言自然會接著按），
// 硬打下去只是把時間花在必然失敗的請求上。
async function reactPending(client: any, homeId: string, query: string, reactUntil: number) {
  const rows = await rest(
    `line_note_comments?${query}&reacted_at=is.null&react_failed_at=is.null&status=in.(ordered,duplicate,resolved)` +
    `&order=commented_at.desc&limit=${REACT_BATCH}`);
  const list: any[] = rows ?? [];
  const { reacted } = await likeEach(client, homeId, list, reactUntil);
  return { reacted, left: list.length - reacted };
}

// 一則一則按、按到才記 reacted_at（記了下次就不會再按同一則）。
// 讀留言的批次與後台「已解決」的補按共用這一支 —— 上面那段次數上限的教訓只想再學一次。
async function likeEach(client: any, homeId: string, list: any[], until: number) {
  let reacted = 0, miss = 0;
  for (let i = 0; i < list.length; i++) {
    // 時間到就留給下一輪接手（reacted_at 是 NULL 的還在，不會漏）
    if (Date.now() > until) { log(`按表情時間到，剩下 ${list.length - i} 則留到下一輪`); break; }
    const c = list[i];
    if (!c.line_comment_id) continue;
    try {
      await likeComment(client, homeId, c.line_comment_id, { verbose: VERBOSE });
      await patch("line_note_comments", `id=eq.${c.id}`, { reacted_at: new Date().toISOString() });
      reacted++;
      miss = 0;
    } catch (e) {
      log(`留言 ${c.line_comment_id} 按表情失敗（略過）：${(e as any)?.message ?? e}`);
      // 失敗計數：3 次就放棄（react_failed_at），tick 不再為了它每分鐘叫醒 worker（20260924090000）
      const fails = Number(c.react_fail_count ?? 0) + 1;
      await patch("line_note_comments", `id=eq.${c.id}`, {
        react_fail_count: fails, ...(fails >= REACT_GIVE_UP ? { react_failed_at: new Date().toISOString() } : {}),
      }).catch(() => {});
      if (++miss >= REACT_MAX_MISS) {
        log(`連續 ${miss} 則按不動（多半是 LINE 擋次數），剩下 ${list.length - i - 1} 則留到下一輪`);
        break;
      }
    }
  }
  return { reacted };
}

// ── 後台按「已解決」→ 補按笑臉 ─────────────────────────────────────────────
//
// 小幫手自己把留言處理掉（加單頁手動加、或線下處理）之後按「已解決」，客人那則留言
// 一樣要收到笑臉 —— 對客人來說「已解決」跟機器人自己加成單沒有差別。
//
// 為什麼不靠讀留言那條路就好：reactPending 的母體是「這個社群、read_days 內」，
// 而「已解決」最常見的情境正是補處理幾天前那則看不懂的留言 —— 貼文早就掉出時間窗
// （甚至團已結單、那篇不會再被讀），reacted_at 就永遠停在 NULL，客人等於沒收到回應。
// 所以另開一條每分鐘都會跑的補按，不依賴 read job。
//
// 「按過就不要再按」由 reacted_at IS NULL 擋（退回未處理再重按一次「已解決」也不會重按笑臉）。
// 母體刻意收得很窄：只有 status='resolved'（人按的）且 resolved_at 在回溯窗內。
// 不是把所有陳年未按的翻出來補 —— 那會讓兩星期前的舊留言忽然冒出表情。
const SWEEP_WINDOW_MS = 24 * 3600_000;   // 回溯窗：worker 停擺一整天也接得回來
const SWEEP_BATCH = 20;                  // 一次 tick 最多補幾則（每分鐘都會再來）
const SWEEP_BUDGET_MS = 15_000;          // 自己的小預算，不跟讀留言搶時間

async function reactResolved(until: number) {
  const since = new Date(Date.now() - SWEEP_WINDOW_MS).toISOString();
  const rows = await rest(
    `line_note_comments?select=id,line_comment_id,post_id,react_fail_count&reacted_at=is.null&react_failed_at=is.null&status=eq.resolved` +
    `&resolved_at=gte.${since}&line_comment_id=not.is.null&order=resolved_at.desc&limit=${SWEEP_BATCH}`);
  const reacted = await likeByCommunity(rows ?? [], until, SWEEP_BATCH);
  if (reacted) log(`😄 補按「已解決」的笑臉 ${reacted} 則`);
  return { resolved_reacted: reacted };
}

// ── 每分鐘補按「加單成功」的笑臉 ───────────────────────────────────────────
//
// 原本只有 read job 讀完留言才順手按（reactPending），一天只有 read_times 那幾輪，
// 而 LINE 一輪最多讓按 30 則（見上面 reactPending 的說明）→ 一天最多 ~150 則。
// 2026-09-23 平鎮一個社群一週就有 634 則加成單卻沒笑臉，積欠只會越滾越大，
// 客人看到「機器人加單了卻沒按笑臉」。
// 所以跟「已解決」一樣每分鐘補一點：每輪最多 PENDING_PER_TICK 則（五個社群共用
// 同一個小幫手帳號，LINE 的次數上限是跟著帳號走的，10/分 ≈ 30/3 分，剛好不撞牆）。
// 母體跟 reactPending 一樣限定 read_days（7 天）內，免得翻出陳年舊留言冒出表情。
const PENDING_WINDOW_MS = 7 * 86400_000;
const PENDING_PER_TICK = 10;

async function reactOrdered(until: number) {
  const since = new Date(Date.now() - PENDING_WINDOW_MS).toISOString();
  // 多抓一些，關了笑臉的社群被濾掉之後還湊得滿一輪
  const rows = await rest(
    `line_note_comments?select=id,line_comment_id,post_id,react_fail_count&reacted_at=is.null&react_failed_at=is.null&status=in.(ordered,duplicate)` +
    `&commented_at=gte.${since}&line_comment_id=not.is.null&order=commented_at.desc&limit=${PENDING_PER_TICK * 4}`);
  const reacted = await likeByCommunity(rows ?? [], until, PENDING_PER_TICK);
  if (reacted) log(`😄 補按加單成功的笑臉 ${reacted} 則`);
  return { ordered_reacted: reacted };
}

// 留言 → 貼文 → 社群（home_id / 帳號 / 開關）一次查完，同社群收成一組按（LINE client 建一次就好）。
// 關掉笑臉（react_on_confirm=false）或沒有 home_id 的社群跳過；最多按 cap 則。
async function likeByCommunity(list: any[], until: number, cap: number) {
  if (list.length === 0) return 0;
  const postIds = [...new Set(list.map((c) => c.post_id).filter(Boolean))];
  const posts = postIds.length === 0 ? [] : await rest(
    `line_note_posts?id=in.(${postIds.join(",")})&select=id,line_note_communities(id,home_id,account_id,react_on_confirm)`);
  const communityOf = new Map<number, any>();
  for (const p of posts ?? []) communityOf.set(Number(p.id), p.line_note_communities);
  const groups = new Map<number, { community: any; items: any[] }>();
  let picked = 0;
  for (const c of list) {
    if (picked >= cap) break;
    const community = communityOf.get(Number(c.post_id));
    if (!community?.home_id || community.react_on_confirm === false) continue;
    let g = groups.get(community.id);
    if (!g) { g = { community, items: [] }; groups.set(community.id, g); }
    g.items.push(c);
    picked++;
  }
  let reacted = 0;
  for (const g of groups.values()) {
    if (Date.now() > until) break;
    try {
      const client = await clientFor(await loadAccount(g.community.account_id));
      reacted += (await likeEach(client, g.community.home_id, g.items, until)).reacted;
    } catch (e) {
      log(`補按笑臉失敗（略過）community#${g.community.id}：${(e as any)?.message ?? e}`);
    }
  }
  return reacted;
}

// 讀一次 LINE 的貼文列表（read_days 內被動過的貼文）。認貼文（discoverPosts）用它，
// 「這篇從上次抓完之後有沒有人再留言」（unchangedSince）也用它 —— 一趟列表、兩件事。
// ── 記事本上的影片貼文（20261122000010） ────────────────────────────────────
// 後台商品頁「從 LINE 記事本挑影片」的清單。貼文的 contents.media 裡 type=VIDEO 的那幾個：
// { type:"VIDEO", serviceName:"opennote", obsNamespace:"post", objectId, width, height }，
// 檔案在 https://obs.line-scdn.net/r/<serviceName>/<obsNamespace>/<objectId>（不用登入，2026-11-22 實測）。
// 只記「哪一篇有哪支影片」，不下載檔案。同一支重複看到 → 只更新 last_seen_at 與文字。
// 三段會被拼成網址，格式不對的直接丟掉（表上也有同樣的 CHECK）。
function noteVideoRows(c: { id: number; tenant_id: string }, notes: any[]) {
  const rows: Record<string, unknown>[] = [];
  const now = new Date().toISOString();
  for (const n of notes ?? []) {
    if (!n?.postId) continue;
    const media = Array.isArray(n.raw?.contents?.media) ? n.raw.contents.media : [];
    for (const m of media) {
      if (String(m?.type ?? "") !== "VIDEO" || !m?.objectId) continue;
      const objectId = String(m.objectId);
      const serviceName = String(m.serviceName || "opennote");
      const obsNamespace = String(m.obsNamespace || "post");
      if (!/^[A-Za-z0-9_-]{8,200}$/.test(objectId) || !/^[a-z0-9_]{1,40}$/.test(serviceName) || !/^[a-z0-9_]{1,40}$/.test(obsNamespace)) continue;
      rows.push({
        tenant_id: c.tenant_id, community_id: c.id, line_post_id: String(n.postId),
        object_id: objectId, service_name: serviceName, obs_namespace: obsNamespace,
        width: Number.isFinite(Number(m.width)) && Number(m.width) > 0 ? Math.round(Number(m.width)) : null,
        height: Number.isFinite(Number(m.height)) && Number(m.height) > 0 ? Math.round(Number(m.height)) : null,
        author_name: n.authorName ? String(n.authorName).slice(0, 80) : null,
        // 依「字」切，不能用 slice 依 UTF-16 單位切：切在表情符號中間會留下半個，Postgres 不收
        text: Array.from(String(n.text ?? "")).slice(0, 300).join("") || null,
        posted_at: n.createdAt ?? null,
        last_seen_at: now,
      });
    }
  }
  return rows;
}
async function recordNoteVideos(c: { id: number; tenant_id: string }, notes: any[]): Promise<number> {
  // 同一批裡不能有重複的鍵（ON CONFLICT DO UPDATE 同一列被碰兩次整批會失敗）
  const byKey = new Map<string, Record<string, unknown>>();
  for (const r of noteVideoRows(c, notes)) byKey.set(`${r.line_post_id}|${r.object_id}`, r);
  const rows = [...byKey.values()];
  if (rows.length === 0) return 0;
  await rest("line_note_videos?on_conflict=community_id,line_post_id,object_id", {
    method: "POST", body: rows, prefer: "resolution=merge-duplicates,return=minimal",
  });
  return rows.length;
}

// 後台按「去 LINE 再讀一次」：每個有在讀留言的社群各列一次記事本（只列貼文，不讀留言、不發文），
// 把最近 3 天的影片貼文記下來。剛貼的影片不用等下一輪讀留言就挑得到。
// 一個社群一次 list.json（跟每天的廠商爬取同一個量級）；整趟最多跑 45 秒，沒跑完的下一輪讀留言會補上。
async function syncNoteVideos(callerTenant: string | null, communityId: number | null) {
  const filter = communityId ? `id=eq.${communityId}` : "listen_enabled=eq.true";
  const communities = ((await rest(`line_note_communities?${filter}&share_from_community_id=is.null&select=id,tenant_id,home_id,home_name,account_id&order=id.asc`)) ?? [])
    .filter((c: any) => !callerTenant || c.tenant_id === callerTenant);
  const until = Date.now() + 45_000;
  const since = new Date(Date.now() - 3 * 86400_000).toISOString();
  let videos = 0, done = 0;
  const errors: string[] = [];
  for (const c of communities) {
    if (Date.now() > until) break;
    try {
      const client = await clientFor(await loadAccount(c.account_id));
      const notes = await listPosts(client, c.home_id, { limit: 80, since, verbose: VERBOSE });
      videos += await recordNoteVideos(c, notes);
      done++;
    } catch (e) {
      errors.push(`${c.home_name}：${String((e as any)?.message ?? e).slice(0, 160)}`);
    }
  }
  return { ok: errors.length === 0 || done > 0, communities: communities.length, read: done, videos, errors };
}

async function listRecentNotes(client: any, community: any) {
  const since = new Date(Date.now() - community.read_days * 86400_000).toISOString();
  // limit 要蓋得住 read_days 內的貼文量：松山一天 ~28 篇、7 天近 200 篇，
  // 100 只看得到最近被留言碰過的那一半，前面的（9/11 ～ 9/14 那 13 篇）永遠補不到 id。
  return await listPosts(client, community.home_id, { limit: 300, since, verbose: VERBOSE });
}

// ── 貼文 ↔ 團 的候選池 ──────────────────────────────────────────────────────
//
// 兩池分開、**先開團中／已收單、認不到才找已結單的**，順序不能倒過來也不能合成一池：
// 同一個商品每隔幾週就重開一團，名字一模一樣 —— 合成一池的話新舊兩團同分（matchCampaign
// 同分就不猜、回 null），本來認得出來的貼文反而變成「未認出團」，留言就沒人讀了。
//
// 為什麼要有第二池：候選原本只有 open/closed，而團一鎖定（= 結單，線上 2,757 團裡
// 絕大多數都在這個狀態）就從候選裡消失 —— 小幫手手貼的貼文只要拖到結單後才被讀到，
// 就永遠卡在「未認出團」，而且後台「指定團」也只列 open/closed，連手動指定都指不了。
// 2026-09-21 三峽 50 則 / 松山 36 則未認出團裡，有 32 則是這種（例：#686「蒜味排骨酥600g/包」
// ↔ GRP-20260910-007 已鎖定）。
//
// 已結單那池**不拿品項商品名當比對鍵**（只用團名 / 團號），而且限「貼文前後那一陣子開的團」：
// 認錯一個還開著的團會把客人的 +1 加到別團上，認錯一個已結單的團只是掛錯名字，
// 但舊團同名的機會比新團高得多，所以這池要比第一池嚴。
const ENDED_STATUSES = "locked,ordered,receiving,ready,completed";
const ENDED_FETCH_DAYS = 45;        // 候選池：最近 45 天開的團
const ENDED_BEFORE_DAYS = 30;       // 每則貼文只比對「貼文前 30 天」開的團
const ENDED_AFTER_DAYS = 7;         // 先貼文、幾天後才在系統開團的也算（實測 -0.1 天很常見）
const RELINK_DAYS = 30;             // 重新認一次庫裡 30 天內的未認出貼文
const RELINK_LIMIT = 200;

async function loadCandidates(tenantId: string) {
  const live = await rest(`group_buy_campaigns?tenant_id=eq.${tenantId}&status=in.(open,closed)` +
    `&select=id,name,campaign_no,status,campaign_items(skus(product_name))&order=id.desc&limit=300`);
  const ended = await rest(`group_buy_campaigns?tenant_id=eq.${tenantId}&status=in.(${ENDED_STATUSES})` +
    `&created_at=gte.${new Date(Date.now() - ENDED_FETCH_DAYS * 86400_000).toISOString()}` +
    `&select=id,name,campaign_no,status,created_at&order=id.desc&limit=2000`);
  return { live: live ?? [], ended: ended ?? [] };
}

/** 已結單那池限「這則貼文前後那一陣子開的團」，免得去中到三個月前的同名舊團 */
function endedNear(ended: any[], postedAt: string | null | undefined) {
  const t = Date.parse(String(postedAt ?? "")) || Date.now();
  return ended.filter((c: any) => {
    const ct = Date.parse(c.created_at ?? "") || 0;
    return ct >= t - ENDED_BEFORE_DAYS * 86400_000 && ct <= t + ENDED_AFTER_DAYS * 86400_000;
  });
}

/** 先開團中／已收單，認不到才找已結單的（順序見上面） */
function matchTwoPass(text: string, postedAt: string | null | undefined, cand: { live: any[]; ended: any[] }) {
  return matchCampaign(text, cand.live) ?? matchCampaign(text, endedNear(cand.ended, postedAt));
}

/** 團已經結單的貼文不用再讀留言（加不了單），直接收成 closed —— 跟 jobRead 的判準同一套 */
const postStatusFor = (campaign: any) => (["open", "closed"].includes(campaign?.status) ? "posted" : "closed");

// 認貼文：小幫手手貼的團也綁進來（比對規則見 matchCampaign）
async function discoverPosts(client: any, community: any, notes: any[]) {
  const cand = await loadCandidates(community.tenant_id);
  if (notes.length === 0) return await relinkStored(community, cand);
  const known = await rest(`line_note_posts?community_id=eq.${community.id}&select=id,status,line_post_id,campaign_id,group_buy_campaigns(campaign_no)`);
  const knownByLineId = new Map((known ?? []).filter((p: any) => p.line_post_id).map((p: any) => [p.line_post_id, p]));
  // 團號 → 後台紀錄（不限團的狀態：已鎖定／已結算的團也要補得到）
  const knownByCampaignNo = new Map(
    (known ?? []).filter((p: any) => p.campaign_id && p.group_buy_campaigns?.campaign_no)
      .map((p: any) => [normalizeForMatch(p.group_buy_campaigns.campaign_no), p]));
  let linked = 0;
  for (const n of notes) {
    if (!n.postId) continue;
    const lineId = String(n.postId);
    const text = String(n.text ?? "");
    const seen = knownByLineId.get(lineId);

    // 系統自己發的文（文末有 🔖 團號章）但發文當下沒拿到貼文 id → 用章把 id 補回紀錄上。
    // 舊行為：那一團已有 status=posted 的紀錄就 continue，永遠補不到；紀錄一直沒有
    // line_post_id，留言就一直讀不到（2026-09-15 松山早上那批 24 篇、12 則 +1 全漏）。
    // 團不在候選池裡（超出「已結單」那池的時間窗）會被認成 unlinked 再存一筆重複的，
    // 這裡順手把那筆重複的清掉。
    const tag = extractPostTag(text);
    const orig = tag ? knownByCampaignNo.get(normalizeForMatch(tag)) : null;
    if (orig && !orig.line_post_id && ["posted", "closed", "failed"].includes(orig.status) && (!seen || seen.id !== orig.id)) {
      const upd: Record<string, unknown> = { line_post_id: lineId, last_error: null };
      if (n.createdAt) upd.posted_at = n.createdAt;
      if (orig.status === "failed") upd.status = "posted";        // 後台記失敗，LINE 上其實有
      await patch("line_note_posts", `id=eq.${orig.id}`, upd);
      orig.line_post_id = lineId;
      knownByLineId.set(lineId, orig);
      if (seen && seen.status === "unlinked") {
        await rest(`line_note_posts?id=eq.${seen.id}&status=eq.unlinked`, { method: "DELETE", prefer: "return=minimal" })
          .catch((e) => log(`清重複的未認出紀錄 ${seen.id} 失敗（略過）：${(e as any)?.message ?? e}`));
      }
      linked++;
      log(`🔗 補上貼文 id ${lineId} → 紀錄 ${orig.id}（團號 ${tag}）`);
      continue;
    }

    const hit = matchTwoPass(text, n.createdAt, cand);
    if (seen) {
      // 已經認過的不用再看；還沒認出團的每次都再試一次（團可能後來才改名／才開）
      if (seen.campaign_id || !hit) continue;
      // 那一團已經有別的貼文了 → 這則是重複的，維持 unlinked 讓人自己處理
      if ((known ?? []).some((p: any) => p.campaign_id === hit.id)) continue;
      await patch("line_note_posts", `id=eq.${seen.id}`, { campaign_id: hit.id, status: postStatusFor(hit) });
      seen.campaign_id = hit.id;
      linked++;
      log(`🔗 補認到貼文 ${n.postId} → 團 ${hit.campaign_no} ${hit.name}（${hit.status}）`);
      continue;
    }

    // 認不出來也要留一筆：舊行為是只印一行 log 就跳過，後台完全看不到這則存在，
    // 店家只會發現「留言沒變成訂單」卻查不出為什麼（松山「雲林小農🍀阿土伯」那則，7 則留言）。
    if (!hit) {
      log(`認不出貼文 ${n.postId}：${postTitle(text)}`);
      await rest("line_note_posts", {
        method: "POST", prefer: "return=minimal",
        body: {
          tenant_id: community.tenant_id, community_id: community.id, campaign_id: null,
          status: "unlinked", line_post_id: String(n.postId), text,
          posted_at: n.createdAt ?? new Date().toISOString(),
        },
      }).catch((e) => log(`存未認出貼文失敗（略過）：${(e as any)?.message ?? e}`));
      continue;
    }
    const existing = (known ?? []).find((p: any) => p.campaign_id === hit.id);
    const row = { status: postStatusFor(hit), line_post_id: String(n.postId), text, posted_at: n.createdAt ?? new Date().toISOString(), last_error: null };
    if (existing) {
      if (existing.status === "posted") continue;
      await patch("line_note_posts", `id=eq.${existing.id}`, row);
    } else {
      await rest("line_note_posts", { method: "POST", body: { tenant_id: community.tenant_id, community_id: community.id, campaign_id: hit.id, ...row }, prefer: "return=minimal" });
    }
    linked++;
    log(`🔗 認到貼文 ${n.postId} → 團 ${hit.campaign_no} ${hit.name}（${hit.status}）`);
  }
  return linked + await relinkStored(community, cand);
}

// 庫裡的「未認出團」貼文重認一次。
//
// 上面那一輪只看得到 LINE 列表回來的貼文，而列表只回 read_days（預設 7 天）內被動過的
// —— 所以**貼文只要放過 7 天沒人留言，就再也沒有任何路徑會重試比對**，永遠留在
// 「未認出團」那一格。2026-09-21 三峽 / 松山那 86 則裡最舊的是 9/4，早就掉出視窗了。
// 這一步不打 LINE，只拿庫裡存的內文重跑一次比對，順便把上面新加的「已結單」那池補上。
async function relinkStored(community: any, cand: { live: any[]; ended: any[] }) {
  const rows = await rest(`line_note_posts?community_id=eq.${community.id}&status=eq.unlinked&campaign_id=is.null` +
    `&posted_at=gte.${new Date(Date.now() - RELINK_DAYS * 86400_000).toISOString()}` +
    `&select=id,text,posted_at&order=id.desc&limit=${RELINK_LIMIT}`);
  if (!rows?.length) return 0;
  // 同一個社群同一團只能有一則貼文（UNIQUE (community_id, campaign_id)）—— 撞到的留著不動，
  // 讓人自己去看是不是重複貼了
  const taken = new Set<number>(
    ((await rest(`line_note_posts?community_id=eq.${community.id}&campaign_id=not.is.null&select=campaign_id`)) ?? [])
      .map((p: any) => p.campaign_id));
  let linked = 0;
  for (const p of rows) {
    const hit = matchTwoPass(String(p.text ?? ""), p.posted_at, cand);
    if (!hit || taken.has(hit.id)) continue;
    await patch("line_note_posts", `id=eq.${p.id}`, { campaign_id: hit.id, status: postStatusFor(hit) });
    taken.add(hit.id);
    linked++;
    log(`🔗 重認舊貼文 ${p.id} → 團 ${hit.campaign_no} ${hit.name}（${hit.status}）`);
  }
  return linked;
}

// 「這篇貼文從上次抓完留言之後，還有沒有人動過」。
//
// LINE 的貼文列表本來就是依 updatedTime 排序 —— 舊貼文一有新留言就跳到最前面，listPosts 的翻頁
// 靠的就是它（見 lineNote.ts）。所以「updatedTime 早於我們上次抓留言的時間」＝ 那次之後沒人留過言，
// 這篇可以不用再向 LINE 抓一次（三峽一輪 96 篇、約 36 秒，通常三分之二的貼文都沒動過）。
// 不能只比留言數：「刪一則、又新增一則」留言數不變，但新增那則會把 updatedTime 推前，照樣抓得到。
// 留言數還是一起比（多一道保險：就算哪天 updatedTime 的行為變了，多一則少一則也擋得住）。
// 留 10 分鐘餘裕給 LINE 與 DB 之間的時鐘差、以及「抓完留言」到「寫 last_read_at」之間的空檔。
const UNCHANGED_MARGIN_MS = 10 * 60_000;
function unchangedSince(note: any, post: any): boolean {
  const touchedAt = Date.parse(note?.updatedAt ?? "") || 0;
  const readAt = Date.parse(post?.last_read_at ?? "") || 0;
  if (!touchedAt || !readAt) return false;
  return touchedAt < readAt - UNCHANGED_MARGIN_MS && Number(note.commentCount) === Number(post.comment_count);
}
function taipeiDate(d: string | Date): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: TZ, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(d));
}

async function jobRead(job: any, reactUntil = Date.now() + REACT_BUDGET_MS) {
  let discovered = 0;
  let sinceFilter = "";
  let community: any = null;
  const touched = new Map<string, any>();                    // line_post_id → 列表上的那篇（updatedAt / commentCount）
  if (!job.post_id && job.community_id) {
    const c = (await rest(`line_note_communities?id=eq.${job.community_id}&select=id,tenant_id,home_id,account_id,read_days,react_on_confirm,last_read_at`))?.[0];
    community = c ?? null;
    if (c) {
      const client = await clientFor(await loadAccount(c.account_id));
      try {
        const notes = await listRecentNotes(client, c);
        for (const n of notes) if (n.postId) touched.set(String(n.postId), n);
        // 順手記下影片貼文（同一份列表，不多打 LINE）。記不到不能影響下面認貼文／讀留言。
        await recordNoteVideos(c, notes).catch((e) => log("記影片貼文失敗（略過）:", (e as any)?.message ?? e));
        discovered = await discoverPosts(client, c, notes);
      } catch (e) { log("認貼文失敗（略過）:", (e as any)?.message ?? e); }
      sinceFilter = `&posted_at=gte.${new Date(Date.now() - c.read_days * 86400_000).toISOString()}`;
    }
  }
  // 沒動過的貼文不重抓，但三種情況照舊全抓：
  //   - 單篇讀取／後台手動按的（created_by 有值）：人按的就是要它現在真的去看一次
  //   - 每天第一輪（上一輪是不同的台北日期）：全抓一次當保險，萬一列表的 updatedTime 哪次沒跟上，最多延遲一天
  const fullRead = !!job.post_id || !!job.created_by || !community?.last_read_at ||
    taipeiDate(community.last_read_at) !== taipeiDate(new Date());
  const filter = job.post_id ? `id=eq.${job.post_id}` : `community_id=eq.${job.community_id}${sinceFilter}`;
  const posts = await rest(`line_note_posts?${filter}&status=eq.posted&select=id,tenant_id,line_post_id,community_id,last_read_at,reopened_at,comment_count,group_buy_campaigns(status),line_note_communities(id,home_id,account_id,react_on_confirm,read_days,share_from_community_id)&order=id.asc`);
  const out: any[] = [];
  let skipped = 0;
  for (const p of posts ?? []) {
    const cst = p.group_buy_campaigns?.status;
    if (cst && !["open", "closed"].includes(cst)) { await patch("line_note_posts", `id=eq.${p.id}`, { status: "closed" }); continue; }
    // 子群的分享列：貼文本體（和留言）在母社群那一列，line_post_id 是同一篇。拿子群聊天室的 m… 當 homeId
    // 去打 comment/getList 只會回 501/404 整組「全部打不通」（2026-10-07 ①›③ 那列按「立即讀取」就這樣紅著）。
    // 留言由母社群那列讀，這裡直接跳過、順手把先前留下的假錯誤清掉。
    if (p.line_note_communities?.share_from_community_id) {
      if (fullRead) await patch("line_note_posts", `id=eq.${p.id}`, { last_error: null }).catch(() => {});
      out.push({ post_id: p.id, skipped: "sub_chat_share" });
      continue;
    }
    // 沒有貼文 id 讀不到留言：contentId 空的 getList 路由快取熱的時候回空陣列（看起來像 0 則留言）、
    // 冷的時候整組報「全部打不通」—— 兩種都是假象。標清楚原因，等 discoverPosts 補到 id 再讀。
    if (!p.line_post_id) {
      await patch("line_note_posts", `id=eq.${p.id}`, {
        last_error: "還沒對到 LINE 上的貼文 id（發文時沒拿到）；讀取時會用 🔖 團號自動補認，補到才讀得到留言",
      }).catch(() => {});
      out.push({ post_id: p.id, skipped: "no_line_post_id" });
      continue;
    }
    if (!fullRead && unchangedSince(touched.get(String(p.line_post_id)), p)) {
      skipped++;
      out.push({ post_id: p.id, skipped: "unchanged" });
      continue;
    }
    const client = await clientFor(await loadAccount(p.line_note_communities.account_id));
    try {
      out.push({ post_id: p.id, ...(await readPost(client, { ...p, home_id: p.line_note_communities.home_id })) });
    } catch (e) {
      await patch("line_note_posts", `id=eq.${p.id}`, { last_error: String((e as any)?.message ?? e).slice(0, 1000) });
      out.push({ post_id: p.id, error: String((e as any)?.message ?? e) });
    }
  }
  if (job.community_id) await patch("line_note_communities", `id=eq.${job.community_id}`, { last_read_at: new Date().toISOString(), last_error: null });
  // 讀完才按笑臉：整個社群一次挑（含已結單的貼文 —— 那些不會再被讀，留在迴圈裡就永遠按不到），
  // 母體限定跟讀取同一個時間窗，免得翻出兩星期前的舊留言忽然冒出表情。
  let react = { reacted: 0, left: 0 };
  try {
    const c0 = community ?? posts?.[0]?.line_note_communities;
    if (c0?.home_id && c0.react_on_confirm !== false) {
      const scope = job.post_id
        ? `select=id,line_comment_id,react_fail_count&post_id=eq.${job.post_id}`
        : `select=id,line_comment_id,react_fail_count,line_note_posts!line_note_comments_post_id_fkey!inner(community_id)` +
          `&line_note_posts.community_id=eq.${job.community_id}` +
          `&or=(commented_at.gte.${new Date(Date.now() - (c0.read_days ?? 7) * 86400_000).toISOString()},commented_at.is.null)`;
      const client = await clientFor(await loadAccount(c0.account_id));
      react = await reactPending(client, c0.home_id, scope, reactUntil);
    }
  } catch (e) {
    log("按表情整批失敗（略過，不影響讀留言）:", (e as any)?.message ?? e);
  }
  if (skipped) log(`${posts.length} 篇裡 ${skipped} 篇從上次抓完之後沒人動過，這輪沒重抓`);
  return { discovered, full_read: fullRead, skipped, ...react, posts: out };
}

// 客人收單時間到（_line_note_enqueue_due_closes 排的）：先把截止前的留言讀最後一輪，
// 再到貼文底下留「結單」，然後把這篇標成已結束（之後不再自動加單、也不再讀）。
// 留言失敗不標結束、close_notified_at 也不寫 → 下一分鐘會再排一次；連續失敗的話錯誤留在貼文列上。
const DEFAULT_CLOSE_COMMENT = "⏰ 本團已結單，感謝大家的支持！之後想加購請私訊小幫手 🙏";
async function jobClose(job: any) {
  const rows = await rest(`line_note_posts?id=eq.${job.post_id}&select=id,tenant_id,line_post_id,community_id,status,close_notified_at,last_read_at,reopened_at,comment_count,group_buy_campaigns(name,status),line_note_communities(id,home_id,account_id,react_on_confirm,read_days,close_comment)`);
  const p = rows?.[0];
  if (!p) throw new Error(`post ${job.post_id} not found`);
  if (p.close_notified_at) return { skipped: "already notified" };
  // 團被改成草稿／取消就不留言；開團中（客人收單到）、已結束（手動關團，20260927040000）都留
  if (["draft", "cancelled"].includes(String(p.group_buy_campaigns?.status))) return { skipped: `campaign ${p.group_buy_campaigns?.status}` };
  const manual = job?.payload?.trigger === "manual_close";
  if (!p.line_post_id) return { skipped: "no_line_post_id" };
  const client = await clientFor(await loadAccount(p.line_note_communities.account_id));
  const post = { ...p, home_id: p.line_note_communities.home_id };
  let read: any = null;
  if (p.status === "posted") {
    try { read = await readPost(client, post); }
    catch (e) { log(`結單前最後一輪讀留言失敗（照樣留言）：${(e as any)?.message ?? e}`); }
  }
  const text = String(p.line_note_communities.close_comment ?? "").trim() || DEFAULT_CLOSE_COMMENT;
  try {
    await createNoteComment(client, post.home_id, p.line_post_id, text, { verbose: VERBOSE });
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    // 被 LINE 暫時限制不算失敗：不寫 close_notified_at，runJob 會退回排隊等帳號解禁再留言
    if (isLineBackoff(msg)) throw e;
    // 失敗就不再重試（close_notified_at 寫下去，tick 才不會每分鐘再排一次 —— 9/24 一篇被刪的貼文
    // 就這樣連排了 200 次，探路時撞到的 401 還把帳號標成錯誤）。原因留在貼文列上，人看得到。
    const deleted = /已被刪除|code=404/.test(msg);
    await patch("line_note_posts", `id=eq.${p.id}`, {
      close_notified_at: new Date().toISOString(),
      last_error: (deleted ? "LINE 上的貼文已被刪除，無法留言結單" : `結單留言失敗：${msg}`).slice(0, 1000),
      ...(deleted && p.status === "posted"
        ? { status: "closed", closed_at: new Date().toISOString(), closed_reason: "LINE 上的貼文已被刪除" } : {}),
    }).catch(() => {});
    if (deleted) return { closed: false, deleted: true };
    throw e;
  }
  const now = new Date().toISOString();
  await patch("line_note_posts", `id=eq.${p.id}`, {
    close_notified_at: now, last_error: null,
    ...(p.status === "posted"
      ? { status: "closed", closed_at: now, closed_reason: manual ? "團已手動關閉，系統已留言結單" : "客人收單時間到，系統已留言結單" } : {}),
  });
  log(`⏰ 貼文 ${p.id}（${p.group_buy_campaigns?.name ?? ""}）已留言結單`);
  return { closed: true, comment: text.slice(0, 60), read };
}

// 團關掉又重新開團（trg_line_note_on_campaign_reopen，20260929030000 排的）：
// DB 已經把貼文退回 posted；這裡先把貼文內容更新成最新（關團前後常常補了照片／改了品項），
// 再留一則「重新開放」—— LINE 上還掛著「本團已結單」，不留客人不會再 +1。
// 更新失敗照樣留言（留言才是讓客人回來的那一步）。
const REOPEN_COMMENT = "🔓 本團重新開放下單！想要的好鄰居請繼續留言「+數量」喔 🙏";
async function jobReopen(job: any) {
  const rows = await rest(`line_note_posts?id=eq.${job.post_id}&select=id,tenant_id,line_post_id,status,group_buy_campaigns(name,status),line_note_communities(home_id,account_id)`);
  const p = rows?.[0];
  if (!p) throw new Error(`post ${job.post_id} not found`);
  if (p.group_buy_campaigns?.status !== "open") return { skipped: `campaign ${p.group_buy_campaigns?.status}` };
  if (p.status !== "posted") return { skipped: `post ${p.status}` };
  if (!p.line_post_id) return { skipped: "no_line_post_id" };
  const updated = await updatePost(p.id, null).catch((e) => ({ ok: false, error: String((e as any)?.message ?? e) }));
  const client = await clientFor(await loadAccount(p.line_note_communities.account_id));
  await createNoteComment(client, p.line_note_communities.home_id, p.line_post_id, REOPEN_COMMENT, { verbose: VERBOSE });
  log(`🔓 貼文 ${p.id}（${p.group_buy_campaigns?.name ?? ""}）團重新開放，已更新內容並留言`);
  return { reopened: true, updated: updated.ok, ...(updated.ok ? {} : { updateError: String((updated as any).error ?? "").slice(0, 200) }) };
}

// 手機團控改了結單時間（trg_line_note_on_campaign_deadline，20260929040000 排的）：
// 把貼文改成最新內容，跟後台「更新貼文」按鈕同一支。團已經不是開團中就不動。
async function jobRefresh(job: any) {
  const rows = await rest(`line_note_posts?id=eq.${job.post_id}&select=id,status,group_buy_campaigns(status)`);
  const p = rows?.[0];
  if (!p) throw new Error(`post ${job.post_id} not found`);
  if (p.group_buy_campaigns?.status !== "open") return { skipped: `campaign ${p.group_buy_campaigns?.status}` };
  if (p.status !== "posted") return { skipped: `post ${p.status}` };
  const r = await updatePost(p.id, null);
  if (!r.ok) throw new Error(String((r as any).error ?? "更新貼文失敗"));
  return { refreshed: true, title: (r as any).title };
}

// 結單當天早上（_line_note_enqueue_due_reminds 排的）：把今天要結單的貼文再分享到聊天室一次。
// 社群有設 remind_message 的話，當天第一篇分享前先發那段文字（一天只發一次）。
const DEFAULT_REMIND_MESSAGE = "好鄰居們早安~~再看一眼，今日結單商品喔～走過路過不要錯過！喜歡的商品，好鄰居記得登記下單喔！！也可以新系統商城下單喔～\nhttps://new-erp-admin.vercel.app/shop";
async function jobRemind(job: any) {
  const rows = await rest(`line_note_posts?id=eq.${job.post_id}&select=id,tenant_id,line_post_id,remind_shared_at,group_buy_campaigns(name,status,customer_end_at),line_note_communities(id,home_id,account_id,share_chat_mid,share_from_community_id,remind_message,remind_message_sent_on)`);
  const p = rows?.[0];
  if (!p) throw new Error(`post ${job.post_id} not found`);
  if (p.remind_shared_at) return { skipped: "already reminded" };
  // 排進來之後團被改成草稿／結單了就不提醒（9/25 紅龍米漢堡：08:00 排進去、跑的時候已是草稿）
  if (p.group_buy_campaigns?.status !== "open") return { skipped: `campaign ${p.group_buy_campaigns?.status}` };
  // 結單提醒慢慢發（每帳號每 N 分鐘一則），排到的時候團可能已經過了結單時間、還沒被翻成 closed
  const endAt = Date.parse(p.group_buy_campaigns?.customer_end_at ?? "");
  if (endAt <= Date.now()) return { skipped: "campaign ended" };
  if (!p.line_post_id) return { skipped: "no_line_post_id" };
  const c = p.line_note_communities;
  const client = await clientFor(await loadAccount(c.account_id));
  // 子群：貼文在母社群，路由走母社群 home、發到子群自己的聊天室
  const sub = await subChatTarget(c);
  const homeId: string = sub?.homeId ?? c.home_id;
  let chatMid: string | null = sub?.chatMid ?? c.share_chat_mid ?? null;
  if (!chatMid) {
    chatMid = await resolveShareChatMid(client, c.home_id, VERBOSE);
    if (chatMid && chatMid !== c.home_id) await patch("line_note_communities", `id=eq.${c.id}`, { share_chat_mid: chatMid }).catch(() => {});
  }
  const today = taipeiDate(new Date());
  let textSent = false;
  const msg = String(c.remind_message ?? "").trim() || DEFAULT_REMIND_MESSAGE;
  if (c.remind_message_sent_on !== today) {
    // 先佔位再發：同一分鐘好幾篇一起排進來時，只有第一篇發得出文字
    const claimed = await patch("line_note_communities",
      `id=eq.${c.id}&remind_message_sent_on=not.eq.${today}`, { remind_message_sent_on: today }).catch(() => null);
    const claimed2 = claimed?.length ? claimed
      : await patch("line_note_communities", `id=eq.${c.id}&remind_message_sent_on=is.null`, { remind_message_sent_on: today }).catch(() => null);
    if (claimed2?.length) {
      try { await sendChatText(client, chatMid, msg); textSent = true; }
      catch (e) { log(`結單提醒文字發送失敗（照樣分享卡片）：${(e as any)?.message ?? e}`); }
    }
  }
  const r = await sharePostToChat(client, homeId, p.line_post_id, { chatMid, verbose: VERBOSE });
  await recordShare(p.id, r);
  await patch("line_note_posts", `id=eq.${p.id}`, { remind_shared_at: new Date().toISOString(), share_state: "shared", shared_at: new Date().toISOString() });
  log(`🔔 貼文 ${p.id}（${p.group_buy_campaigns?.name ?? ""}）結單提醒已分享到 ${r.chatMid}`);
  return { reminded: true, chatMid: r.chatMid, textSent };
}

// 開團推廣文（rpc_line_note_queue_promo 排的，一個社群一筆）：先送推廣文字，再接這團在該社群的記事本貼文卡片。
// 動作跟結單提醒一樣，節流也共用（帳號暫停、每分鐘分享額度、每帳號每 N 分鐘一則）。
// 文字送出去就記在工作的 payload 上：卡片那步被 LINE 要求暫緩 → runJob 退回排隊，重跑時不會再送一次文字。
async function jobPromo(job: any) {
  const promo = (await rest(`line_note_promos?id=eq.${job.promo_id}&select=id,campaign_id,text,with_card,with_link,group_buy_campaigns(id,name,status,customer_end_at,end_at,sales_channel,is_for_shop)`))?.[0];
  if (!promo) return { skipped: "promo deleted" };
  const g = promo.group_buy_campaigns;
  // 排進來之後團被關／改草稿、或慢慢排到的時候已經過了收單時間：不推了
  if (g?.status !== "open") return { skipped: `campaign ${g?.status}` };
  const endAt = Date.parse(g?.customer_end_at ?? g?.end_at ?? "");
  if (endAt && endAt <= Date.now()) return { skipped: "campaign ended" };
  const c = (await rest(`line_note_communities?id=eq.${job.community_id}&select=id,home_id,share_chat_mid,share_from_community_id`))?.[0];
  if (!c) return { skipped: "community deleted" };
  const client = await clientFor(await loadAccount(job.account_id));
  // 子群：推廣文送到子群自己的聊天室，卡片路由走母社群 home（同 jobRemind）
  const sub = await subChatTarget(c);
  const homeId: string = sub?.homeId ?? c.home_id;
  let chatMid: string | null = sub?.chatMid ?? c.share_chat_mid ?? null;
  if (!chatMid) {
    chatMid = await resolveShareChatMid(client, c.home_id, VERBOSE);
    if (chatMid && chatMid !== c.home_id) await patch("line_note_communities", `id=eq.${c.id}`, { share_chat_mid: chatMid }).catch(() => {});
  }

  let text = String(promo.text ?? "").trim();
  const link = promo.with_link ? buildShopLink(g, MEMBER_BASE) : "";
  if (link && !text.includes(link.slice(link.indexOf("https://")))) text = `${text}\n${link}`;
  const payload = job.payload ?? {};
  if (!payload.text_sent_at) {
    const sent = await sendChatText(client, chatMid, text);
    const done = { ...payload, text_sent_at: new Date().toISOString(), chat: chatMid, text_message_id: sent?.createdSquareMessage?.message?.id ?? null };
    await patch("line_note_jobs", `id=eq.${job.id}`, { payload: done });
    job.payload = done;
  }

  let card = false;
  let cardError: string | null = null;
  const post = promo.with_card
    ? (await rest(`line_note_posts?community_id=eq.${c.id}&campaign_id=eq.${promo.campaign_id}&status=eq.posted&line_post_id=not.is.null&select=id,line_post_id&limit=1`))?.[0]
    : null;
  if (post) {
    try {
      const r = await sharePostToChat(client, homeId, post.line_post_id, { chatMid, verbose: VERBOSE });
      await recordShare(post.id, r);
      // 卡片已經在聊天室了：節奏分享不要再發一張（scheduled／sharing 的那幾篇會被 jobShare 跳過）
      await patch("line_note_posts", `id=eq.${post.id}`, { share_state: "shared", shared_at: new Date().toISOString() }).catch(() => {});
      card = true;
    } catch (e) {
      const msg = String((e as any)?.message ?? e);
      if (isLineBackoff(msg)) throw e;
      // 文字已經送出去了，卡片失敗不算整筆失敗（同 jobPost 的分享失敗）
      cardError = msg.slice(0, 300);
      log(`推廣文卡片分享失敗（文字已送出）：${msg}`);
    }
  }
  log(`📣 推廣文 ${promo.id}（${g?.name ?? ""}）已送到 ${chatMid}${card ? "＋貼文卡片" : ""}`);
  return { promoted: true, chatMid, card, ...(promo.with_card && !post ? { noPost: true } : {}), ...(cardError ? { cardError } : {}) };
}

// ── 廠商群組記事本爬取（20261101000040） ─────────────────────────────────────
// pg_cron 'line-note-crawl' 每天台北 01:13 對勾了「爬選品」的群組各排一筆 crawl；後台按「立即讀取」也會排。
// 只列貼文（list.json），不讀留言、不按讚、不發文 —— 一個群組一天一次 list，對 LINE 的量比讀留言還小。
// 解析交給 Claude Code 排程（scripts/supplier-note-routine.mjs），這裡只負責存原文。
function noteMedia(raw: any): unknown[] {
  const m = raw?.contents?.media;
  if (!Array.isArray(m)) return [];
  // 整個物件留著（LINE 回的欄位不固定，下載圖片要用到的可能藏在別的欄位），太大的截掉
  return m.slice(0, 20).map((x: any) => {
    const json = JSON.stringify(x ?? {});
    return json.length <= 2000 ? x : { objectId: x?.objectId ?? null, type: x?.type ?? null, obsNamespace: x?.obsNamespace ?? null, _truncated: json.slice(0, 2000) };
  });
}
async function jobCrawl(job: any) {
  const rows = await rest(`line_note_communities?id=eq.${Number(job.community_id)}&select=id,home_id,home_name,crawl_enabled,crawl_days,crawl_chat`);
  const c = rows?.[0];
  if (!c) throw new Error(`community ${job.community_id} not found`);
  if (!c.crawl_enabled) return { skipped: "這個群組已經取消爬選品" };
  const client = await clientFor(await loadAccount(job.account_id));
  const days = Math.min(Math.max(Number(c.crawl_days) || 3, 1), 14);
  const since = new Date(Date.now() - days * 86400_000).toISOString();
  const notes = await listPosts(client, c.home_id, { limit: 150, since, verbose: VERBOSE });
  const posts = notes.map((n: any) => ({
    postId: n.postId == null ? null : String(n.postId),
    authorMid: n.authorMid ?? null,
    authorName: n.authorName ?? null,
    createdAt: n.createdAt ?? null,
    updatedAt: n.updatedAt ?? null,
    text: String(n.text ?? "").slice(0, 8000),
    commentCount: Number(n.commentCount ?? 0),
    likeCount: Number(n.likeCount ?? 0),
    media: noteMedia(n.raw),
  })).filter((p: any) => p.postId);
  const r = await rpc("rpc_line_note_market_ingest", { p_community_id: c.id, p_posts: posts });
  // 圖跟著抓（20261101000080）：存進 products 儲存桶 supplier-notes/<群組>/<貼文>/<n>.<副檔名>，
  // 候選池顯示、半夜 Claude 看圖讀品名價格、之後轉成商品都用這份。一次 job 最多抓 60 秒，
  // 沒抓完的下一次讀取（或下一個 crawl job）接著抓。
  const images = await fetchMarketPostImages(client, c.id, Date.now() + 60_000);
  // 聊天室（20261101000150）：廠商不發記事本、新品直接貼聊天的群組
  let chat: unknown = null;
  if (c.crawl_chat) {
    try { chat = await crawlChat(client, c, Date.parse(since), Date.now() + 70_000); }
    catch (e) { chat = { error: String((e as any)?.message ?? e).slice(0, 500) }; }
  }
  // 讀完馬上叫 market-ai（Cloudflare）把新貼文整理成品項，不用等 5 分鐘一次的排程（20261101000090）。
  // 不等它跑完：waitUntil 讓請求在這支回應之後繼續送完。
  if (CRON_SECRET) {
    const kick = fetch(`${SUPABASE_URL}/functions/v1/market-ai`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-line-note-secret": CRON_SECRET },
      body: JSON.stringify({ action: "tick" }),
    }).then((res) => res.body?.cancel()).catch(() => {});
    (globalThis as any).EdgeRuntime?.waitUntil?.(kick);
  }
  return { home: c.home_name, listed: notes.length, ...(Array.isArray(r) ? r[0] : r), images, chat };
}

/**
 * 讀群組聊天室近 N 天的訊息 → 併成「篇」→ 跟記事本一樣丟 rpc_line_note_market_ingest。
 * line_post_id = 'chat:<第一則訊息 id>'；圖片趁訊息還在手上就抓（加密的圖要原訊息才解得開，
 * 所以不走 fetchMarketPostImages 那條「之後再補抓」的路）。
 */
async function crawlChat(client: any, c: any, sinceMs: number, until: number) {
  const msgs = await listChatMessages(client, c.home_id, { sinceMs, max: 1500, verbose: VERBOSE });
  const groups = groupChatPosts(msgs)
    // 太短又沒圖的（「好的」「收到」）不是新品
    .filter((g) => g.images.length > 0 || g.text.replace(/\s/g, "").length >= 8);
  const undecrypted = msgs.filter((m: any) => m._decErr).length;
  const posts = groups.filter((g) => g.text.trim()).map((g) => ({
    postId: g.postId, authorMid: g.authorMid, authorName: null, createdAt: g.createdAt, updatedAt: g.updatedAt,
    text: g.text, commentCount: 0, likeCount: 0,
    media: g.images.map((m: any) => ({ type: "PHOTO", talkMessageId: String(m.id) })),
  }));
  const r = posts.length ? await rpc("rpc_line_note_market_ingest", { p_community_id: c.id, p_posts: posts }) : null;

  // 圖：只抓還沒抓過的那幾篇
  const byPost = new Map(groups.map((g) => [g.postId, g.images]));
  const pending = posts.length
    ? await rest(`line_note_market_posts?community_id=eq.${c.id}&line_post_id=like.chat:*&image_paths=is.null&select=id,line_post_id`)
    : [];
  let saved = 0, failed = 0, done = 0, lastError: string | null = null;
  for (const p of pending ?? []) {
    if (Date.now() > until) break;
    const imgs = (byPost.get(p.line_post_id) ?? []).slice(0, MAX_IMAGES_PER_POST);
    const paths: string[] = [];
    for (let i = 0; i < imgs.length && Date.now() <= until; i++) {
      try {
        const img = await downloadChatImage(client, imgs[i]);
        const ext = img.type === "image/png" ? "png" : img.type === "image/webp" ? "webp" : img.type === "image/gif" ? "gif" : "jpg";
        const path = `supplier-notes/${c.id}/${p.id}/${i}.${ext}`;
        const up = await fetch(`${SUPABASE_URL}/storage/v1/object/${PRODUCTS_BUCKET}/${path}`, {
          method: "POST",
          headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, "Content-Type": img.type, "x-upsert": "true" },
          body: img.bytes,
        });
        if (!up.ok) throw new Error(`storage ${up.status} ${(await up.text()).slice(0, 120)}`);
        paths.push(path);
        saved++;
      } catch (e) {
        failed++;
        lastError = String((e as any)?.message ?? e).slice(0, 300);
      }
    }
    if (paths.length < imgs.length && Date.now() > until) break;
    await patch("line_note_market_posts", `id=eq.${p.id}`, {
      image_paths: paths,
      image_error: paths.length < imgs.length ? (lastError ?? "部分圖片沒抓到") : null,
    });
    done++;
  }
  return {
    messages: msgs.length, undecrypted, dec_error: msgs.find((m: any) => m._decErr)?._decErr ?? null,
    posts: posts.length, ...(Array.isArray(r) ? r[0] : (r ?? {})),
    images: { posts: done, saved, failed, last_error: lastError },
  };
}

const MAX_IMAGES_PER_POST = 8;
async function fetchMarketPostImages(client: any, communityId: number, until: number) {
  const posts = await rest(`line_note_market_posts?community_id=eq.${communityId}&image_paths=is.null&line_post_id=not.like.chat:*&select=id,media&order=posted_at.desc.nullslast&limit=40`);
  let saved = 0, failed = 0, done = 0, route: string | null = null, lastError: string | null = null;
  for (const p of posts ?? []) {
    if (Date.now() > until) break;
    const photos = (Array.isArray(p.media) ? p.media : []).filter((m: any) => m?.objectId && (m.type ?? "PHOTO") === "PHOTO").slice(0, MAX_IMAGES_PER_POST);
    const paths: string[] = [];
    for (let i = 0; i < photos.length; i++) {
      if (Date.now() > until) break;
      try {
        const img = await downloadNoteImage(client, {
          objectId: String(photos[i].objectId), serviceName: photos[i].serviceName, obsNamespace: photos[i].obsNamespace,
        }, VERBOSE);
        route = img.route;
        const ext = img.type === "image/png" ? "png" : img.type === "image/webp" ? "webp" : "jpg";
        const path = `supplier-notes/${communityId}/${p.id}/${i}.${ext}`;
        const up = await fetch(`${SUPABASE_URL}/storage/v1/object/${PRODUCTS_BUCKET}/${path}`, {
          method: "POST",
          headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, "Content-Type": img.type, "x-upsert": "true" },
          body: img.bytes,
        });
        if (!up.ok) throw new Error(`storage ${up.status} ${(await up.text()).slice(0, 120)}`);
        paths.push(path);
        saved++;
      } catch (e) {
        failed++;
        lastError = String((e as any)?.message ?? e).slice(0, 300);
      }
    }
    // 中途時間到、這篇沒抓完：不寫，下次整篇重抓（x-upsert 會覆蓋）
    if (paths.length < photos.length && Date.now() > until) break;
    await patch("line_note_market_posts", `id=eq.${p.id}`, {
      image_paths: paths,
      image_error: paths.length < photos.length ? (lastError ?? "部分圖片沒抓到") : null,
    });
    done++;
  }
  return { posts: done, saved, failed, route, last_error: lastError };
}

const HANDLERS: Record<string, (job: any, reactUntil: number) => Promise<unknown>> = {
  logout: jobLogout, list_homes: jobListHomes, post: jobPost, read: jobRead, close: jobClose, remind: jobRemind, share: jobShare, reopen: jobReopen, refresh: jobRefresh,
  promo: jobPromo, crawl: jobCrawl,
};

// LINE 叫我們慢一點：這個帳號的發文／分享／留言類工作先停 lineBackoffMs（讀留言照跑）。
// 寫進 DB 而不是放模組層級：下一分鐘的 tick 可能是另一個 isolate。
async function pauseAccount(accountId: number, msg: string) {
  const until = new Date(Date.now() + (lineBackoffMs(msg) ?? 10 * 60_000)).toISOString();
  log(`⏸ 帳號 ${accountId} 被 LINE 要求暫緩，發文／分享停到 ${until}：${msg.slice(0, 120)}`);
  await patch("line_note_accounts", `id=eq.${accountId}`, { send_paused_until: until })
    .catch((e) => log(`記錄帳號暫停失敗（略過）：${(e as any)?.message ?? e}`));
}

// 這一輪不能撿的（帳號, 工作種類）：暫停中的帳號不送任何東西；這一分鐘分享額度用完的帳號不再分享；
// 結單提醒還沒到下一則時間的帳號不撿提醒（其他工作照跑）。
// 撈不到就當作沒有限制 —— 頂多跟以前一樣硬打，不能因此整個排程停擺。
// pausedHere：這一輪 tick 自己撞到的帳號。send_paused_until 萬一沒寫進去，也不能馬上又把剛退回的那筆撿回來重打。
async function blockedJobFilter(pausedHere: Set<number>): Promise<string> {
  const now = Date.now();
  const paused = ((await rest(`line_note_accounts?send_paused_until=gt.${encodeURIComponent(new Date(now).toISOString())}&select=id`)
    .catch(() => [])) ?? []).map((a: any) => Number(a.id));
  for (const id of pausedHere) if (!paused.includes(id)) paused.push(id);
  const minute = encodeURIComponent(`"${new Date(Math.floor(now / 60_000) * 60_000).toISOString()}"`);
  const recent = (await rest(`line_note_jobs?kind=in.(${CHAT_KINDS.join(",")})&or=(status.eq.running,finished_at.gte.${minute})&select=account_id`)
    .catch(() => [])) ?? [];
  const sent = new Map<number, number>();
  for (const r of recent) sent.set(Number(r.account_id), (sent.get(Number(r.account_id)) ?? 0) + 1);
  // 結單提醒／推廣文：每個帳號最後一則真的分享出去的時間（跑到一半的算現在）。跳過的（已提醒過、團已結單）沒送東西，不算。
  const since = encodeURIComponent(`"${new Date(now - 30 * 60_000).toISOString()}"`);
  const reminds = (await rest(`line_note_jobs?kind=in.(${SLOW_CHAT_KINDS.join(",")})&or=(status.eq.running,finished_at.gte.${since})&select=account_id,status,finished_at,result`)
    .catch(() => [])) ?? [];
  const lastRemind = new Map<number, number>();
  for (const r of reminds) {
    const t = r.status === "running" ? now : r.result?.reminded || r.result?.promoted ? Date.parse(r.finished_at) : 0;
    if (t > (lastRemind.get(Number(r.account_id)) ?? 0)) lastRemind.set(Number(r.account_id), t);
  }
  const limits = new Map<number, number>();
  const remindEvery = new Map<number, number>();
  const ids = [...new Set([...sent.keys(), ...lastRemind.keys()])];
  if (ids.length) {
    const rows = (await rest(`line_note_accounts?id=in.(${ids.join(",")})&select=id,chat_per_min,remind_every_min`).catch(() => [])) ?? [];
    for (const a of rows) {
      limits.set(Number(a.id), Number(a.chat_per_min) || CHAT_PER_MIN_DEFAULT);
      remindEvery.set(Number(a.id), Number(a.remind_every_min) || REMIND_EVERY_MIN_DEFAULT);
    }
  }
  const chatFull = [...sent]
    .filter(([id, n]) => n >= (limits.get(id) ?? CHAT_PER_MIN_DEFAULT) && !paused.includes(id)).map(([id]) => id);
  // 對齊整分鐘（tick 每分鐘一次）：每 N 分鐘一則 = 這一分鐘和前 N-1 分鐘都沒發過才撿
  const minuteStart = Math.floor(now / 60_000) * 60_000;
  const remindWait = [...lastRemind]
    .filter(([id, t]) => t >= minuteStart - ((remindEvery.get(id) ?? REMIND_EVERY_MIN_DEFAULT) - 1) * 60_000 && !paused.includes(id))
    .map(([id]) => id);
  const clauses: string[] = [];
  if (paused.length) clauses.push(`not.and(account_id.in.(${paused.join(",")}),kind.in.(${SEND_KINDS.join(",")}))`);
  if (chatFull.length) clauses.push(`not.and(account_id.in.(${chatFull.join(",")}),kind.in.(${CHAT_KINDS.join(",")}))`);
  if (remindWait.length) clauses.push(`not.and(account_id.in.(${remindWait.join(",")}),kind.in.(${SLOW_CHAT_KINDS.join(",")}))`);
  return clauses.length ? `&and=(${clauses.join(",")})` : "";
}

async function claimNextJob(pausedHere: Set<number>) {
  const blocked = await blockedJobFilter(pausedHere);
  const pick = async (kindFilter: string) =>
    (await rest(`line_note_jobs?status=eq.queued&${kindFilter}${blocked}&select=*&order=created_at.asc,id.asc&limit=1`))?.[0];
  // 推廣文是有人剛按下去在等的：先撿，不要排在早上幾十則結單提醒後面等一兩個小時。
  // 節流照算（blocked 一樣套上去），只是同一條慢速間隔裡輪到它先。
  // login 不在排程裡跑（要等人掃 QR，會把整個 tick 卡住 110 秒），只走後台按鈕 → action=login
  const job = (await pick("kind=eq.promo")) ?? (await pick("kind=neq.login"));
  if (!job) return null;
  const claimed = await patch("line_note_jobs", `id=eq.${job.id}&status=eq.queued`, { status: "running", started_at: new Date().toISOString() });
  return claimed?.[0] ?? null;
}

async function runJob(job: any, reactUntil: number) {
  log(`▶ job#${job.id} ${job.kind} account=${job.account_id} community=${job.community_id ?? "-"} post=${job.post_id ?? "-"}`);
  try {
    const result = await HANDLERS[job.kind](job, reactUntil);
    await patch("line_note_jobs", `id=eq.${job.id}`, { status: "done", result, finished_at: new Date().toISOString() });
    // 跑得起來就代表帳號是通的：之前被標 error 的（多半是 token 到期，現在會自動換）要自己回到
    // active，否則後台一直寫「錯誤」、「登出」鈕也不見，只有重新掃 QR 才清得掉。
    if (job.account_id) {
      await patch("line_note_accounts", `id=eq.${job.account_id}&status=eq.error`, { status: "active", last_error: null }).catch(() => {});
      await patch("line_note_accounts", `id=eq.${job.account_id}`, { last_seen_at: new Date().toISOString() }).catch(() => {});
    }
    log(`✔ job#${job.id}`, JSON.stringify(result).slice(0, 300));
    return { id: job.id, kind: job.kind, ok: true };
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    // 被 LINE 暫時限制：帳號先停、工作退回排隊（各 handler 已經把貼文列維持在排隊中／分享中），解禁後自己會跑。
    // 排進來太久的就不等了，照一般失敗處理 —— 但帳號**一樣要停**：2026-10-12 只有「退回排隊」那條會停，
    // 超過 6 小時的舊工作標失敗後馬上撿下一筆，14:06～15:18 在被限制中對 LINE 連打 ~560 次，限制拖了好幾個小時。
    const backoff = !!(isLineBackoff(msg) && job.account_id && SEND_KINDS.includes(job.kind));
    if (backoff) await pauseAccount(job.account_id, msg);
    if (backoff && Date.now() - Date.parse(job.created_at) < RESTRICT_GIVE_UP_MS) {
      await patch("line_note_jobs", `id=eq.${job.id}`, { status: "queued", started_at: null, error: msg.slice(0, 2000) });
      return { id: job.id, kind: job.kind, ok: false, paused: true, error: msg.slice(0, 200) };
    }
    log(`✖ job#${job.id}`, msg.slice(0, 500));
    await patch("line_note_jobs", `id=eq.${job.id}`, { status: "failed", error: msg.slice(0, 2000), finished_at: new Date().toISOString() });
    // 工作死了貼文列不能還掛著「排隊中／分享中」：jobPost 在 try 之前就丟出來的錯（登入、網路）
    // 原本會讓貼文永遠停在排隊中、也沒有工作在跑（10/7 南平、六甲各一篇）。標失敗，後台才看得到、能重發。
    if (job.kind === "post" && job.post_id) {
      await patch("line_note_posts", `id=eq.${job.post_id}&status=eq.queued`, { status: "failed", last_error: msg.slice(0, 1000) }).catch(() => {});
    } else if (job.kind === "share" && job.post_id) {
      await patch("line_note_posts", `id=eq.${job.post_id}&share_state=eq.sharing`, { share_state: "failed", last_error: `分享到聊天失敗：${msg}`.slice(0, 1000) }).catch(() => {});
    }
    // 「記事本 API 全部打不通」是路由探測的彙整訊息，裡面夾雜的 401 多半是 LINE 的暫時性錯誤，不是帳號掉線
    if (/還沒登入|NotAuthorized|token|401/i.test(msg) && !/全部打不通/.test(msg) && job.account_id) {
      clients.delete(job.account_id);
      await patch("line_note_accounts", `id=eq.${job.account_id}`, { status: "error", last_error: loginErrorHint(msg).slice(0, 1000) }).catch(() => {});
    }
    return { id: job.id, kind: job.kind, ok: false, paused: backoff || undefined, error: msg.slice(0, 200) };
  }
}

// linejs 丟出來的原句（`Request internal failed, getProfile(/S4) -> {"code":…}`）
// 後台看了也不知道要做什麼，補一句該做的事。MUST_REFRESH_V3_TOKEN 走到這裡＝
// 連 refresh token 都換不動了（沒存到、或已經被 LINE 作廢），只能重新掃 QR。
function loginErrorHint(msg: string): string {
  if (/MUST_REFRESH_V3_TOKEN/i.test(msg)) {
    return `LINE 登入已過期，請到「LINE 記事本 → 帳號 → 登入」用小幫手手機重新掃一次 QR。\n原始訊息：${msg}`;
  }
  return msg;
}

// ── 排程：到 read_times 就排 read ───────────────────────────────────────────
function nowHHMM() {
  const p = new Intl.DateTimeFormat("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit", hour12: false }).formatToParts(new Date());
  const g = (t: string) => p.find((x) => x.type === t)?.value ?? "00";
  return `${g("hour")}:${g("minute")}`;
}
async function scheduleReads() {
  const hhmm = nowHHMM();
  const communities = await rest(`line_note_communities?listen_enabled=eq.true&read_times=cs.{${hhmm}}&select=id,tenant_id,account_id,last_read_at`);
  let n = 0;
  for (const c of communities ?? []) {
    // 同一分鐘只排一次：剛讀過（<= 90 秒）或已經有排隊中的就略過
    if (c.last_read_at && Date.now() - new Date(c.last_read_at).getTime() < 90_000) continue;
    const dup = await rest(`line_note_jobs?kind=eq.read&community_id=eq.${c.id}&status=in.(queued,running)&select=id&limit=1`);
    if (dup?.length) continue;
    await rest("line_note_jobs", { method: "POST", body: { tenant_id: c.tenant_id, kind: "read", account_id: c.account_id, community_id: c.id }, prefer: "return=minimal" });
    n++;
    log(`⏰ ${hhmm} 排 read：community#${c.id}`);
  }
  return n;
}

async function tick() {
  const started = Date.now();
  // 上一次沒跑完（Edge Function 被砍）的 running 退回 queued，超過 10 分鐘才算
  await patch("line_note_jobs", `status=eq.running&started_at=lt.${new Date(Date.now() - 600_000).toISOString()}`, { status: "queued", started_at: null }).catch(() => {});
  // 舊路徑排進來的 login（rpc_line_note_enqueue）不跑，直接標失敗請使用者從後台按登入
  await patch("line_note_jobs", "status=eq.queued&kind=eq.login", {
    status: "failed", error: "登入請從後台「帳號 → 登入」按（排程不跑登入）", finished_at: new Date().toISOString(),
  }).catch(() => {});
  const scheduled = await scheduleReads();
  // 補按「已解決」的笑臉排在 read job **前面**：一次滿載的讀留言就會把整個 tick 用光，
  // 排後面等於後台按下去之後還要再等一分鐘，而這條路的重點正是「按了馬上有回應」。
  // 它自己只有 15 秒預算、通常是一句 SELECT 就回來（沒有待補的就什麼都不做）。
  let sweep: { resolved_reacted: number } = { resolved_reacted: 0 };
  try { sweep = await reactResolved(started + SWEEP_BUDGET_MS); }
  catch (e) { log("補按「已解決」的笑臉整批失敗（略過，不影響其他工作）:", (e as any)?.message ?? e); }
  // 加單成功的笑臉每分鐘也補一點（跟上面共用同一段 15 秒預算）
  let sweepOrdered: { ordered_reacted: number } = { ordered_reacted: 0 };
  try { sweepOrdered = await reactOrdered(started + SWEEP_BUDGET_MS); }
  catch (e) { log("補按加單成功的笑臉整批失敗（略過，不影響其他工作）:", (e as any)?.message ?? e); }
  const ran: any[] = [];
  const pausedHere = new Set<number>();
  while (Date.now() - started < TICK_BUDGET_MS) {
    const job = await claimNextJob(pausedHere);
    if (!job) break;
    const r: any = await runJob(job, started + REACT_BUDGET_MS);
    if (r.paused) pausedHere.add(Number(job.account_id));
    ran.push(r);
  }
  return { scheduled, ...sweep, ...sweepOrdered, ran, ms: Date.now() - started };
}

// ── HTTP ────────────────────────────────────────────────────────────────────
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);
  let body: any = {};
  try { body = await req.json(); } catch { /* 空 body 當 tick */ }
  const action = String(body.action ?? "tick");

  // 認證：cron 用 secret header；後台用使用者 JWT（要是管理層級）
  const secret = req.headers.get("x-line-note-secret");
  let caller: "cron" | "admin" | null = null;
  let callerTenant: string | null = null;
  if (CRON_SECRET && secret === CRON_SECRET) caller = "cron";
  else {
    const auth = req.headers.get("authorization") ?? "";
    const token = auth.replace(/^Bearer\s+/i, "");
    if (token) {
      const sb = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
      const { data: { user } } = await sb.auth.getUser(token);
      const role = String(user?.app_metadata?.role ?? "");
      if (user && ["owner", "admin", "hq_manager", "assistant", ""].includes(role)) {
        caller = "admin";
        // 這支函式一律用 service_role 打 DB（RLS 擋不到），所以會動到資料的 action
        // 要自己拿這個 tenant 去比對，不能只信前端傳來的 id
        callerTenant = String(user.app_metadata?.tenant_id ?? "") || null;
      }
    }
  }
  if (!caller) return json({ error: "unauthorized" }, 401);

  try {
    if (action === "login") {
      if (caller !== "admin") return json({ error: "login 只能從後台按" }, 403);
      const accountId = Number(body.account_id);
      if (!accountId) return json({ error: "account_id required" }, 400);
      return json(await doLogin(accountId));
    }
    // 發文預覽：發出去才發現版型不對就來不及了（貼文是發給整個社群看的）
    if (action === "preview") {
      if (caller !== "admin") return json({ error: "preview 只能從後台按" }, 403);
      const payload = await rpc("rpc_line_note_preview_payload", {
        p_community_id: Number(body.community_id), p_campaign_id: Number(body.campaign_id),
      });
      if (!payload) return json({ error: "找不到社群或團" }, 404);
      return json({ text: renderPost(payload), images: postImageUrls(payload) });
    }
    // 解析規則試算：後台「解析規則」分頁邊改邊試（config 是還沒存的草稿），
    // 跟 worker 真的在用的是同一支解析器，不用另外在前端抄一份
    if (action === "parse_preview") {
      if (caller !== "admin") return json({ error: "parse_preview 只能從後台按" }, 403);
      const cfg = normalizeParseConfig(body.config);
      const texts: string[] = (Array.isArray(body.texts) ? body.texts : [body.text]).slice(0, 200).map((t: unknown) => String(t ?? "").slice(0, 2000));
      const author = String(body.author_name ?? "");
      return json({ config: cfg, results: texts.map((t) => ({ text: t, ...parseNoteComment(t, author, cfg) })) });
    }
    // 刪掉已經貼出去的貼文：LINE 上那篇先刪掉，成功了才清後台紀錄。
    // 走「後台直接呼叫」而不是排 job —— 這是破壞性動作，按下去要當場知道刪掉了沒。
    if (action === "delete_post") {
      if (caller !== "admin") return json({ error: "刪除貼文只能從後台按" }, 403);
      const postId = Number(body.post_id);
      if (!postId) return json({ error: "post_id required" }, 400);
      return json(await deletePost(postId, callerTenant));
    }
    // 品項 / 金額改了 → 把 LINE 上那篇改成現在的內容
    if (action === "update_post") {
      if (caller !== "admin") return json({ error: "更新貼文只能從後台按" }, 403);
      const postId = Number(body.post_id);
      if (!postId) return json({ error: "post_id required" }, 400);
      return json(await updatePost(postId, callerTenant));
    }
    // 發文當下分享失敗 → 後台補按一次
    if (action === "share_post") {
      if (caller !== "admin") return json({ error: "分享貼文只能從後台按" }, 403);
      const postId = Number(body.post_id);
      if (!postId) return json({ error: "post_id required" }, 400);
      return json(await sharePost(postId, callerTenant, body));
    }
    // 回收貼文：LINE 上那篇刪掉、分享收回，後台紀錄留著（可以再發）
    if (action === "recall_post") {
      if (caller !== "admin") return json({ error: "回收貼文只能從後台按" }, 403);
      const postId = Number(body.post_id);
      if (!postId) return json({ error: "post_id required" }, 400);
      return json(await recallPost(postId, callerTenant));
    }
    // 收回聊天室的分享卡片（記事本貼文留著）
    if (action === "unshare_post") {
      if (caller !== "admin") return json({ error: "收回分享只能從後台按" }, 403);
      const postId = Number(body.post_id);
      if (!postId) return json({ error: "post_id required" }, 400);
      return json(await unsharePost(postId, callerTenant));
    }
    // 診斷用：對一篇貼文留言並回 LINE 的原始回應 + 留言後 getList 看到的內容
    if (action === "debug_comment") {
      if (caller !== "admin") return json({ error: "只能從後台按" }, 403);
      const postId = Number(body.post_id);
      const rows = await rest(`line_note_posts?id=eq.${postId}&select=id,tenant_id,line_post_id,line_note_communities(home_id,account_id)`);
      const post = rows?.[0];
      if (!post || (callerTenant && post.tenant_id !== callerTenant)) return json({ error: "找不到這篇貼文" }, 404);
      const client = await clientFor(await loadAccount(post.line_note_communities.account_id));
      const homeId = post.line_note_communities.home_id;
      const text = String(body.text ?? "（測試留言）");
      let create: any = null, err: string | null = null;
      try { create = await createNoteComment(client, homeId, post.line_post_id, text, { sourceType: body.source_type, verbose: true }); }
      catch (e) { err = String((e as any)?.message ?? e); }
      const after = await listComments(client, homeId, post.line_post_id, { verbose: true }).catch((e) => ({ error: String(e?.message ?? e) }));
      return json({ create, err, after: Array.isArray(after) ? after.map((c: any) => ({ id: c.commentId, by: c.authorName, text: c.text, raw: c.raw })) : after });
    }
    if (action === "chat_probe") {
      // 唯讀：看廠商群組聊天室近 N 天長什麼樣（解不解得開、會併成幾篇），cron secret 也能打
      const account = await loadAccount(Number(body.account_id ?? 13));
      const client = await clientFor(account);
      const days = Math.min(Math.max(Number(body.days ?? 3), 1), 14);
      try {
        const msgs = await listChatMessages(client, String(body.chat_mid), { sinceMs: Date.now() - days * 86400_000, max: 600 });
        const groups = groupChatPosts(msgs);
        return json({
          ok: true, messages: msgs.length, has_keys: Object.keys(account.e2ee_keys ?? {}).length,
          undecrypted: msgs.filter((m: any) => m._decErr).length,
          dec_error: msgs.find((m: any) => m._decErr)?._decErr ?? null,
          types: msgs.reduce((acc: any, m: any) => { const t = String(m.contentType); acc[t] = (acc[t] ?? 0) + 1; return acc; }, {}),
          posts: groups.slice(-8).map((g) => ({ id: g.postId, at: g.createdAt, images: g.images.length, text: g.text.slice(0, 160) })),
        });
      } catch (e) { return json({ ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
    }
    if (action === "square_chat_probe") {
      // 唯讀：看社群聊天室最近的訊息（分享出去的卡片還在不在），cron secret 也能打。不送任何東西。
      const client = await clientFor(await loadAccount(Number(body.account_id)));
      const chat = String(body.chat_mid);
      const out: any = {};
      try {
        const r = await client.base.square.getSquareChat({ squareChatMid: chat });
        const m = r?.squareChatStatus?.lastMessage?.message;
        out.last = m ? { id: String(m.id), from: m._from ?? m.from, ct: m.contentType, at: Number(m.createdTime), url: String(m.contentMetadata?.postEndUrl ?? "").slice(0, 120) } : null;
      } catch (e) { out.last_error = String((e as any)?.message ?? e).slice(0, 300); }
      try {
        const r = await client.base.square.fetchSquareChatEvents({ squareChatMid: chat, limit: Math.min(Number(body.limit ?? 100), 200), ...(body.direction ? { direction: Number(body.direction) } : {}) });
        const evs = (r?.events ?? []) as any[];
        out.events = evs.map((e) => {
          const m = e?.payload?.receiveMessage?.squareMessage?.message ?? e?.payload?.sendMessage?.squareMessage?.message;
          return { type: e?.type, at: Number(e?.createdTime ?? m?.createdTime ?? 0), id: m?.id ? String(m.id) : null, from: m?._from ?? m?.from ?? null, ct: m?.contentType ?? null,
                   text: m?.text ? String(m.text).slice(0, 40) : null, post: String(m?.contentMetadata?.postEndUrl ?? "").match(/postId=(\d+)/)?.[1] ?? null,
                   other: m ? undefined : JSON.stringify(e?.payload ?? {}).slice(0, 200) };
        });
      } catch (e) { out.events_error = String((e as any)?.message ?? e).slice(0, 300); }
      return json({ ok: true, ...out });
    }
    if (action === "note_upload_probe") {
      // 2026-12-16 code=117：只上傳一張圖到 obs 的各條路徑看 LINE 收不收，不發文、不寫任何資料表。cron secret 也能打。
      const cRows = await rest(`line_note_communities?id=eq.${Number(body.community_id)}&select=id,home_id,home_name,account_id`);
      const c = cRows?.[0];
      if (!c) return json({ error: "找不到這個社群" }, 404);
      try {
        const payload = await rpc("rpc_line_note_post_payload", { p_post_id: Number(body.post_id) });
        const images = payload ? await collectPostImages(payload) : [];
        if (!images.length) return json({ ok: false, error: "這篇貼文沒有可用的圖" });
        const client = await clientFor(await loadAccount(Number(c.account_id)));
        return json({ ok: true, home: c.home_name, ...(await probeNoteUpload(client, c.home_id, images[0], body.opts ?? {})) });
      } catch (e) { return json({ ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
    }
    if (action === "note_media_probe") {
      // 唯讀：看某個社群記事本最近的貼文帶了什麼附件（影片長什麼樣、抓不抓得到），cron secret 也能打。
      // 只打一次 list.json（跟每天的爬取同一個量級），不讀留言、不發文、不寫任何資料表。
      // 2026-11-22：商品頁的影片小視窗想直接用包子媽貼在記事本的影片，但讀過的 5,412 個附件全是照片，
      // 不知道 LINE 怎麼回影片 —— 先看清楚再決定怎麼接。
      const cRows = await rest(`line_note_communities?id=eq.${Number(body.community_id)}&select=id,home_id,home_name,account_id`);
      const c = cRows?.[0];
      if (!c) return json({ error: "找不到這個社群" }, 404);
      const client = await clientFor(await loadAccount(Number(body.account_id ?? c.account_id)));
      const hours = Math.min(Math.max(Number(body.hours ?? 6), 1), 72);
      try {
        const notes = await listPosts(client, c.home_id, {
          limit: Math.min(Math.max(Number(body.limit ?? 30), 1), 60),
          since: new Date(Date.now() - hours * 3600_000).toISOString(),
        });
        const wantId = body.post_id ? String(body.post_id) : null;
        const posts = notes.map((n: any) => {
          const media = Array.isArray(n.raw?.contents?.media) ? n.raw.contents.media : [];
          const types = media.map((m: any) => String(m?.type ?? "?"));
          const interesting = (wantId && String(n.postId) === wantId) || types.some((t: string) => t !== "PHOTO")
            || /VIDEO|video/.test(JSON.stringify(n.raw?.contents ?? {}).slice(0, 20000));
          return {
            postId: String(n.postId), at: n.createdAt, author: n.authorName, text: String(n.text ?? "").slice(0, 60), types,
            // 有影片（或指定要看）的那幾篇把 contents 整包吐出來：欄位名稱不固定，下載要用的可能藏在別的欄位
            ...(interesting ? { contents: JSON.stringify(n.raw?.contents ?? {}).slice(0, 6000) } : {}),
          };
        });
        // 試抓：只准打 LINE 自己放檔案的兩個主機，而且只要前幾個位元組（Range），不下載整支影片
        const tries: unknown[] = [];
        for (const raw of (Array.isArray(body.try_urls) ? body.try_urls : []).slice(0, 12)) {
          let u: URL;
          try { u = new URL(String(raw)); } catch { tries.push({ url: String(raw).slice(0, 80), error: "不是網址" }); continue; }
          const host = u.hostname.toLowerCase();
          if (u.protocol !== "https:" || !["obs.line-scdn.net", "obs.line-apps.com"].includes(host)) {
            tries.push({ url: u.toString().slice(0, 120), error: "只准試 obs.line-scdn.net / obs.line-apps.com" });
            continue;
          }
          try {
            const auth = host === "obs.line-apps.com";
            const headers = { ...(auth ? client.base.request.getHeader("GET") : {}), Range: "bytes=0-255" };
            const res = auth ? await client.base.fetch(u.toString(), { method: "GET", headers }) : await fetch(u.toString(), { headers });
            const head = new Uint8Array(await res.arrayBuffer()).slice(0, 16);
            tries.push({
              url: u.toString(), auth, status: res.status,
              type: res.headers.get("content-type"), length: res.headers.get("content-length"),
              range: res.headers.get("content-range"), accept_ranges: res.headers.get("accept-ranges"),
              cache: res.headers.get("cache-control"), acao: res.headers.get("access-control-allow-origin"),
              head_hex: [...head].map((b) => b.toString(16).padStart(2, "0")).join(""),
            });
          } catch (e) { tries.push({ url: u.toString(), error: String((e as any)?.message ?? e).slice(0, 200) }); }
        }
        return json({ ok: true, home: c.home_name, hours, listed: notes.length, posts, tries });
      } catch (e) { return json({ ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
    }
    // 後台商品頁「從 LINE 記事本挑影片」的「去 LINE 再讀一次」（cron secret 也能打，驗證用）
    if (action === "sync_note_videos") {
      if (caller === "admin" && !callerTenant) return json({ error: "這個帳號沒有所屬公司，不能讀取" }, 403);
      return json(await syncNoteVideos(caller === "admin" ? callerTenant : null, body.community_id ? Number(body.community_id) : null));
    }
    if (action === "debug_chat_events") {
      if (caller !== "admin") return json({ error: "只能從後台按" }, 403);
      const account = await loadAccount(Number(body.account_id ?? 3));
      const client = await clientFor(account);
      const chat = String(body.chat_mid);
      const pick = (m: any) => m ? { id: m.id, to: m.to, from: m.from_, ct: m.contentType, meta: m.contentMetadata, t: m.createdTime, text: String(m.text ?? "").slice(0, 40) } : null;
      if (body.mode === "unsend_talk") {
        try { const r = await client.base.talk.unsendMessage({ messageId: String(body.message_id) }); return json({ ok: true, r: JSON.stringify(r).slice(0, 300) }); }
        catch (e) { return json({ ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
      }
      if (body.mode === "destroy_own_text") {
        const sent = await client.base.square.sendMessage({ squareChatMid: chat, text: "（測試訊息，馬上刪除）" });
        const mid = sent?.createdSquareMessage?.message?.id;
        try { const r = await client.base.square.destroyMessage({ squareChatMid: chat, messageId: String(mid) } as any); return json({ mid, ok: true, r: JSON.stringify(r).slice(0, 300) }); }
        catch (e) { try { await unsendChatMessage(client, chat, String(mid)); } catch { /* ignore */ } return json({ mid, ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
      }
      if (body.mode === "sendcard") {
        // 找一則既有的分享卡片，照抄它的 contentMetadata 用 sendMessage 自己發一張，再試收回
        const ev = await client.base.square.fetchSquareChatEvents({ squareChatMid: chat, limit: 100, direction: "FORWARD", fetchType: "DEFAULT" } as any);
        const card = (ev?.events ?? []).map((e: any) => e.payload?.sendMessage?.squareMessage?.message).find((m: any) => m && String(m.contentType) === "POSTNOTIFICATION");
        if (!card) return json({ error: "no card found" });
        let sent: any = null, err: string | null = null, un: any = null, err2: string | null = null;
        try {
          sent = await client.base.square.sendMessage({ squareChatMid: chat, text: card.text, contentType: "POSTNOTIFICATION", contentMetadata: card.contentMetadata } as any);
        } catch (e) { err = String((e as any)?.message ?? e).slice(0, 800); }
        const mid = sent?.createdSquareMessage?.message?.id;
        if (mid && body.unsend !== false) {
          try { un = await unsendChatMessage(client, chat, String(mid)); } catch (e) { err2 = String((e as any)?.message ?? e).slice(0, 800); }
        }
        return json({ mid, err, unsent: !!un, err2, ct: sent?.createdSquareMessage?.message?.contentType });
      }
      if (body.mode === "sendunsend") {
        const sent = await client.base.square.sendMessage({ squareChatMid: chat, text: String(body.text ?? "（測試訊息，馬上收回）") });
        const mid = sent?.createdSquareMessage?.message?.id;
        let un: any = null, err: string | null = null;
        try { un = await unsendChatMessage(client, chat, String(mid)); } catch (e) { err = String((e as any)?.message ?? e).slice(0, 800); }
        return json({ mid, sentRaw: JSON.stringify(sent).slice(0, 600), un: JSON.stringify(un).slice(0, 300), err });
      }
      if (body.mode === "destroy") {
        try { const r = await client.base.square.destroyMessage({ squareChatMid: chat, messageId: String(body.message_id) } as any); return json({ ok: true, r: JSON.stringify(r).slice(0, 500) }); }
        catch (e) { return json({ ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
      }
      if (body.mode === "unsend") {
        try { const r = await unsendChatMessage(client, chat, String(body.message_id)); return json({ ok: true, r: JSON.stringify(r).slice(0, 500) }); }
        catch (e) { return json({ ok: false, error: String((e as any)?.message ?? e).slice(0, 800) }); }
      }
      if (body.mode === "status") {
        const r = await client.base.square.getSquareChat({ squareChatMid: chat });
        const lm = r?.squareChatStatus?.lastMessage?.message;
        return json({ status: r?.squareChatStatus?.otherStatus, last: pick(lm), raw: JSON.stringify(r?.squareChatStatus).slice(0, 1500) });
      }
      if (body.mode === "my") {
        const r = await client.base.square.fetchMyEvents({ syncToken: "", limit: Number(body.limit ?? 100) });
        const out = (r?.events ?? []).map((e: any) => ({ type: e.type, msg: pick(e.payload?.sendMessage?.squareMessage?.message ?? e.payload?.receiveMessage?.squareMessage?.message) }))
          .filter((x: any) => x.msg && x.msg.to === chat);
        return json({ n: (r?.events ?? []).length, out });
      }
      const r = await client.base.square.fetchSquareChatEvents({ squareChatMid: chat, limit: Number(body.limit ?? 20), direction: body.direction ?? "BACKWARD", fetchType: body.fetch_type ?? "DEFAULT", syncToken: body.sync_token } as any);
      const out = (r?.events ?? []).map((e: any) => ({ type: e.type, msg: pick(e.payload?.sendMessage?.squareMessage?.message ?? e.payload?.receiveMessage?.squareMessage?.message) }));
      return json({ n: (r?.events ?? []).length, syncToken: r?.syncToken, out });
    }
    if (action === "tick" || action === "run") return json(await tick());
    return json({ error: `unknown action ${action}` }, 400);
  } catch (e) {
    const msg = String((e as any)?.message ?? e);
    log("error:", msg);
    return json({ error: msg }, 500);
  }
});

function requireEnv(name: string): string {
  const v = Deno.env.get(name);
  if (!v) throw new Error(`missing env ${name}`);
  return v;
}
function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}
