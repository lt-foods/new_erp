// mcp-hq — 團購速報（NEW-ERP 總倉出貨給分店）「只讀」AI 助理連接器（Model Context Protocol，Streamable HTTP，無狀態）
//
// 讓 Muse 等 AI 助理用一把只讀金鑰查「團購當日毛利速報」（跟小瀾每天看的「當日毛利速報」頁同一份數字）。
// 架構沿用進銷存連接器 mcp-jxc 2.0.1（D:/1人公司/_work/jxc_muse_mcp_20261217，已過兩輪審查），只換工具清單：
//   ‧ 這支只轉送：金鑰驗證、呼叫次數上限、查詢、稽核全部在資料庫的 SECURITY DEFINER 函式
//     （1_v3_安裝_團購速報Muse只讀連接器_小瀾貼_2026-12-17.sql）。這裡沒有任何業務邏輯、沒有寫入。
//   ‧ 只用 anon key 呼叫 rpc/mcp_hq_*；⛔ 不讀、不用 service role。
//   ‧ 不做 OAuth；只收手動金鑰 hq_key_…。跟 NEW-ERP 既有的 supabase/functions/mcp（Alex 的）沒有共用程式、也不碰它。
//
// 路由（https://<NEW-ERP ref>.supabase.co/functions/v1/<函式代號>）：路由不綁函式名稱（平台給的代號不一定叫 mcp-hq）
//   POST /    MCP JSON-RPC（initialize / ping / tools/list / tools/call）
//   GET  /    瀏覽器打開時給一段純文字說明
//   DELETE /  無狀態，直接 204
//   其他路徑（含 //、多段、/.well-known/…）一律 404
// 部署一定要 --no-verify-jwt（金鑰不是 Supabase 的 JWT，閘道預設會先擋掉）。
//
// 讀的環境值：SUPABASE_URL / SUPABASE_ANON_KEY（平台內建）。金鑰只收 header，不收網址。
// 進銷存 2.0.1 審查 P2 已一併處理：本文用串流計實際位元組（64KB 上限、超過立刻停）、怪路徑一律 404、
//   查詢失敗補稽核（資料庫端同一請求編號只記一次、超過上限同一分鐘只記一筆）。

const SUPABASE_URL = (Deno.env.get("SUPABASE_URL") ?? "").replace(/\/+$/, "");
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const MAX_BODY = 64 * 1024;
const MAX_IGNORED = 10;

const PROTOCOL_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
const SERVER_INFO = { name: "group-buy-flash-readonly", title: "團購速報（NEW-ERP 總倉出貨給分店，只讀）", version: "1.2.0" };

const CORS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, content-type, mcp-protocol-version, mcp-session-id, last-event-id, x-client-info, apikey, x-api-key, api-key, x-auth-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS, DELETE",
  "Access-Control-Expose-Headers": "WWW-Authenticate, Mcp-Session-Id",
};

function json(body: unknown, status = 200, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store", ...extra },
  });
}

class RpcError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

// 只打 rpc/mcp_hq_*，只用 anon key
async function rpc(fn: string, args: Record<string, unknown>): Promise<unknown> {
  if (!/^mcp_hq_[a-z_]+$/.test(fn)) throw new Error(`refuse rpc ${fn}`);
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { apikey: ANON_KEY, Authorization: `Bearer ${ANON_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const text = await res.text();
  if (!res.ok) throw new RpcError(res.status, `rpc ${fn} ${res.status}: ${text.slice(0, 300)}`);
  return text ? JSON.parse(text) : null;
}

// ------------------------------------------------------------------ 工具定義 --
type Prop = Record<string, unknown> & { type: string; rpcArg: string };
type ToolDef = {
  name: string; rpc: string; title: string; description: string;
  props: Record<string, Prop>;
  annotations: Record<string, unknown>;
};

const RO = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false };
const DATE: Prop = {
  type: "string", format: "date", rpcArg: "p_date",
  description: "YYYY-MM-DD（台北時間），預設今天。要「前一天／後一天」請用上一次回傳的 prev_date／next_date。",
};

const TOOLS: ToolDef[] = [
  {
    name: "get_group_buy_flash",
    rpc: "mcp_hq_flash",
    title: "團購速報（NEW-ERP 總倉出貨給分店）",
    description:
      "【團購】某一天（預設今天，台北時間）NEW-ERP 總倉出給所有分店（含各分店與龍潭）的貨的毛利速報：總毛利、毛利率、總銷貨額、總成本、" +
      "出貨總數量、算得出毛利的筆數、未列入毛利筆數（缺成本或缺分店價）、分店拒收退回、當日退回總倉（僅供參考不扣）、賣賠錢商品數。" +
      "跟小瀾每天看的「當日毛利速報」頁同一份數字。「團購今天毛利」「團購速報」「團購昨天賺多少」用這支。" +
      "⚠️ 這不是進銷存系統「開單」的毛利（那是進銷存連接器），兩邊的數字不可以相加、不可以混在一起講。" +
      "回答開頭固定寫【團購速報｜NEW-ERP】；warnings 一定要講；口徑說明被問到時照著說。",
    props: { date: DATE },
    annotations: RO,
  },
  {
    name: "get_group_buy_flash_items",
    rpc: "mcp_hq_flash_items",
    title: "團購速報商品明細（NEW-ERP 總倉出貨給分店）",
    description:
      "【團購】某一天 NEW-ERP 總倉出給分店的商品明細：商品編號、名稱、分店價、成本、出貨數量、毛利、毛利率、佔當日毛利。" +
      "預設依銷貨額大到小、前 20 名（最多 50，用 offset 翻頁）。「團購哪個商品賺最多」用 order_by=profit；「哪些賠錢」用 only_loss=true 或 order_by=loss。" +
      "⚠️ 不是進銷存系統「開單」的商品毛利，不可與進銷存相加。回答開頭固定寫【團購速報｜NEW-ERP】；warnings 一定要講。",
    props: {
      date: DATE,
      top_n: { type: "integer", minimum: 1, maximum: 50, rpcArg: "p_top_n", description: "要幾名，預設 20，最多 50" },
      only_loss: { type: "boolean", rpcArg: "p_only_loss", description: "true＝只看當天整體賠錢的商品，預設 false" },
      offset: { type: "integer", minimum: 0, maximum: 100000, rpcArg: "p_offset", description: "從第幾名之後開始（翻頁用），預設 0；回傳有 next_offset" },
      order_by: {
        type: "string", enum: ["sales", "profit", "loss", "qty", "margin"], rpcArg: "p_order_by",
        description: "sales 銷貨額大到小（預設）／profit 毛利高到低／loss 毛利低到高（賠最多的在前）／qty 數量／margin 毛利率",
      },
    },
    annotations: RO,
  },
];

const TOOL_BY_NAME = new Map(TOOLS.map((t) => [t.name, t]));
const TOOLS_PUBLIC = TOOLS.map((t) => ({
  name: t.name,
  title: t.title,
  description: t.description,
  inputSchema: {
    type: "object",
    properties: Object.fromEntries(Object.entries(t.props).map(([k, { rpcArg: _r, ...v }]) => [k, v])),
  },
  annotations: t.annotations,
}));

const INSTRUCTIONS =
  "這是「團購速報（只讀）」：查 NEW-ERP 總倉每天出給所有分店（含各分店與龍潭）的貨的毛利，跟小瀾每天看的「當日毛利速報」頁同一份數字。" +
  "只能查，不能開單、改單或發訊息。資料是繁體中文、台北時間。" +
  "⚠️ 團購速報跟「進銷存」（進銷存系統自己開單的毛利）是兩份不同的帳：兩邊的數字絕對不可以相加、不可以混成一個「今日毛利」。" +
  "使用者只說「今日毛利」沒講哪一份時，先問要看「團購速報」還是「進銷存開單」，或兩份分開列、各自標名稱。" +
  "回答開頭固定寫【團購速報｜NEW-ERP】，先講總毛利、毛利率、總銷貨額、總成本，再講筆數與其他。" +
  "工具回傳的 warnings 一定要講（例如有明細缺成本或缺分店價沒算進去、有商品賣賠錢、同一商品一天出現兩種分店價、今天還沒過完）；" +
  "口徑說明被問到怎麼算時照著說，並提醒：速報不是正式帳，月底月結才是。" +
  "status 不是 ok 時照 warnings 說明，不要自己猜數字；要「前一天／後一天」用回傳的 prev_date／next_date。" +
  "has_more＝true 時要告訴使用者還有下一頁（帶 offset=next_offset）。不要貼原始 JSON；金額用新台幣、千分位。";

// ----------------------------------------------------------------- MCP 本體 --
type RpcMsg = { jsonrpc?: string; id?: string | number | null; method?: string; params?: Record<string, unknown> };

function rpcResult(id: RpcMsg["id"], result: unknown) {
  return { jsonrpc: "2.0", id, result };
}
function rpcError(id: RpcMsg["id"], code: number, message: string, data?: Record<string, unknown>) {
  return { jsonrpc: "2.0", id: id ?? null, error: data ? { code, message, data } : { code, message } };
}

function unauthorized(desc: string): Response {
  // header 只放 ASCII；中文說明放 body
  return json({ error: "invalid_token", error_description: desc }, 401, {
    "WWW-Authenticate": `Bearer error="invalid_token"`,
  });
}

// 金鑰可能放在不同 header（各家助理不一樣）：Authorization: Bearer xxx / Authorization: xxx / X-API-Key / Api-Key / X-Auth-Token。
// ⛔ 不收網址上的金鑰（會留在各種存取紀錄）。只認 hq_key_ 開頭那一段（進銷存的 jxc_key_ 不收）。
export function extractToken(req: Request): string {
  const candidates: (string | null)[] = [
    req.headers.get("authorization"),
    req.headers.get("x-api-key"),
    req.headers.get("api-key"),
    req.headers.get("x-auth-token"),
  ];
  for (const c of candidates) {
    const m = (c ?? "").match(/(?<![a-z0-9_])hq_key_[0-9a-f]{64}(?![0-9a-f])/i);
    if (m) return m[0].toLowerCase();
  }
  return "";
}

// 模型常把數字填成字串、布林填成 "true"：照 schema 轉型；不認得的欄位拿掉並在回覆註明（最多列 10 個名稱）。
// 型別根本不對（例如 top_n 給 "abc"）→ 回 bad 讓呼叫端回 bad_arguments（也會計次數、留稽核）。
// 範圍、日期格式、排序選項的真正檢查在資料庫函式裡。
function cleanArgs(tool: ToolDef, raw: unknown):
  { args: Record<string, unknown>; ignored: string[]; ignoredCount: number; bad: string | null } {
  const args: Record<string, unknown> = {};
  const ignored: string[] = [];
  let ignoredCount = 0;
  let bad: string | null = null;
  // 只有「沒給 arguments」才當成空的；給了陣列、文字、null 等不是物件的東西 → 回參數錯，不要默默改查今天
  if (raw !== undefined && (raw === null || typeof raw !== "object" || Array.isArray(raw))) {
    return { args, ignored, ignoredCount, bad: "arguments 要是物件（例：{\"date\":\"2026-12-16\"}）" };
  }
  const src = (raw ?? {}) as Record<string, unknown>;
  for (const [k, v] of Object.entries(src)) {
    const s = Object.prototype.hasOwnProperty.call(tool.props, k) ? tool.props[k] : undefined;
    if (!s) {
      ignoredCount++;
      if (ignored.length < MAX_IGNORED) ignored.push(k.slice(0, 40));
      continue;
    }
    if (v === null || v === undefined || v === "") continue;
    if (s.type === "integer") {
      const n = typeof v === "number" ? v : (typeof v === "string" && /^\s*-?\d{1,9}\s*$/.test(v) ? Number(v) : NaN);
      if (!Number.isInteger(n) || Math.abs(n) > 1e9) { bad = `${k} 要是整數`; continue; }
      args[s.rpcArg] = n;
    } else if (s.type === "boolean") {
      if (v === true || v === "true" || v === 1 || v === "1") args[s.rpcArg] = true;
      else if (v === false || v === "false" || v === 0 || v === "0") args[s.rpcArg] = false;
      else bad = `${k} 要是 true 或 false`;
    } else {
      if (typeof v !== "string" && typeof v !== "number") { bad = `${k} 要是文字`; continue; }
      args[s.rpcArg] = String(v).slice(0, 40);
    }
  }
  return { args, ignored, ignoredCount, bad };
}

function toolResult(id: RpcMsg["id"], r: Record<string, unknown>): Response {
  return json(rpcResult(id, {
    content: [{ type: "text", text: JSON.stringify(r) }],
    structuredContent: r,
    isError: typeof r.error === "string",
  }));
}

// 開場方法（initialize／ping／tools/list…）也驗金鑰、計次數、套上限、記稽核；回 null＝可以，否則回要送出的錯誤
async function gate(token: string, method: string, id: RpcMsg["id"]): Promise<Response | null> {
  const r = await rpc("mcp_hq_check_token", { p_token: token, p_method: method }) as Record<string, unknown> | null;
  if (r && r.ok === true) return null;
  if (r && r.error === "rate_limited") {
    const message = String(r.message ?? "查得太頻繁了，請稍後再試。");
    return json(rpcError(id, -32000, message, { error: "rate_limited", message, ...BASIS_ON_EDGE_ERROR }), 429);
  }
  return unauthorized("金鑰無效或已撤銷");
}

function validId(id: unknown): boolean {
  return id === undefined || id === null || typeof id === "string" || (typeof id === "number" && Number.isFinite(id));
}

// 讀請求本文：用串流累計「實際位元組」，超過 64KB 立刻停（不先整包讀進記憶體）
async function readBody(req: Request): Promise<string | null> {
  const declared = Number(req.headers.get("content-length") ?? "0");
  if (Number.isFinite(declared) && declared > MAX_BODY) return null;
  if (!req.body) return "";
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_BODY) {
      try { await reader.cancel(); } catch { /* */ }
      return null;
    }
    chunks.push(value);
  }
  const buf = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) { buf.set(c, off); off += c.byteLength; }
  return new TextDecoder().decode(buf);
}

// 雲端函式自己產生的錯誤（參數型別錯、查詢逾時…）也帶完整的來源標籤、warnings、口徑說明。
// ⚠️ 這 8 條必須跟安裝檔 _mcp_hq_basis() 逐字相同；改一邊就要同步改另一邊（測試 run_all.py 會逐字比對兩份）。
const BASIS_ON_EDGE_ERROR = {
  "來源標籤": "團購速報｜NEW-ERP（總倉出貨給分店）",
  warnings: [] as string[],
  "口徑說明": [
    "這是「團購速報」：NEW-ERP 總倉當天（台北時間，以出貨時間為準）出給所有分店（含各分店與龍潭）的貨，用出貨當下的分店價與進貨成本算毛利；跟小瀾每天看的「當日毛利速報」頁同一個算法。",
    "不是進銷存系統自己開單的毛利（那是「進銷存」連接器），兩邊的數字不可以相加。",
    "速報不是正式帳：同一天過幾天再查，數字可能不同（分店拒收、補成本、改分店價都會讓舊日子的數字變動）；月底月結才是正式帳。",
    "算法：每一筆出貨明細「出貨數量 ×（分店價 − 成本）」算完再加總，不先平均單價；缺成本或缺分店價的明細不列入任何金額，另外列筆數。",
    "分店價取出貨當下有效的那一版；成本取那筆出貨的庫存異動單位成本。",
    "跟月底月結口徑不同的地方：只看出貨數量（不看實收、多收）、沒有排除經總倉轉的互助第二段（可能重複算）、分店價自己查價目表；所以可能跟店家月底帳單對不起來。",
    "金額四捨五入到元：總毛利＝四捨五入後的總銷貨額 − 四捨五入後的總成本；毛利率也用這兩個數算。商品明細各列加起來可能跟合計差幾元，以合計為準。",
    "分店拒收退回（AT-RET- 開頭的單）總倉確實出過這批貨，跟著算進去；「當日退回總倉」只供參考，沒有從毛利扣掉。",
  ],
};

async function handleMcp(req: Request): Promise<Response> {
  const token = extractToken(req);
  if (!token) return unauthorized("缺少金鑰（hq_key_ 開頭）");

  // 請求本身壞掉（太大、不是 JSON、格式不對）：一樣先驗金鑰、計次數、留稽核，再回錯誤（不能拿來繞過上限）
  const raw = await readBody(req);
  if (raw === null) {
    const denied = await gate(token, "bad_request", null);
    if (denied) return denied;
    return json(rpcError(null, -32600, "Request too large"), 413);
  }

  let msg: RpcMsg;
  try {
    msg = JSON.parse(raw);
  } catch {
    const denied = await gate(token, "bad_request", null);
    if (denied) return denied;
    return json(rpcError(null, -32700, "Parse error"), 400);
  }
  // JSON-RPC 2.0 格式：物件、jsonrpc 必須是 "2.0"、method 必須是文字、id 只能是文字／數字／null、params 只能是物件
  if (Array.isArray(msg) || typeof msg !== "object" || msg === null || msg.jsonrpc !== "2.0"
      || typeof msg.method !== "string" || msg.method.length > 100 || !validId(msg.id)
      || (msg.params !== undefined && (typeof msg.params !== "object" || msg.params === null || Array.isArray(msg.params)))) {
    const denied = await gate(token, "bad_request", null);
    if (denied) return denied;
    return json(rpcError(null, -32600, "Invalid Request"), 400);
  }
  const method = msg.method;

  // tools/call 的驗證、計次、稽核在資料庫查詢函式裡一起做；其他方法先過 gate。
  // 不帶 id 的 tools/call（通知形式，不會查資料）也要驗金鑰、計次、留稽核，記成 bad_request，不能拿來繞過
  if (method !== "tools/call" || msg.id === undefined) {
    const denied = await gate(token, method === "tools/call" ? "bad_request" : method, msg.id ?? null);
    if (denied) return denied;
  }
  if (msg.id === undefined) return new Response(null, { status: 202, headers: CORS }); // notification

  switch (method) {
    case "initialize": {
      const asked = String(msg.params?.protocolVersion ?? "");
      const version = PROTOCOL_VERSIONS.includes(asked) ? asked : PROTOCOL_VERSIONS[0];
      return json(rpcResult(msg.id, {
        protocolVersion: version,
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER_INFO,
        instructions: INSTRUCTIONS,
      }));
    }
    case "ping":
      return json(rpcResult(msg.id, {}));
    case "tools/list":
      return json(rpcResult(msg.id, { tools: TOOLS_PUBLIC }));
    case "tools/call": {
      const name = String(msg.params?.name ?? "");
      const tool = TOOL_BY_NAME.get(name);
      if (!tool) {
        const denied = await gate(token, "unknown_tool", msg.id);
        if (denied) return denied;
        return json(rpcError(msg.id, -32602, `Unknown tool: ${name.slice(0, 60)}`));
      }
      const { args, ignored, ignoredCount, bad } = cleanArgs(tool, msg.params?.arguments);
      if (bad) {
        // 型別不對：不查資料，但一樣驗金鑰、計次數、留稽核
        const denied = await gate(token, "bad_arguments", msg.id);
        if (denied) return denied;
        return toolResult(msg.id, { error: "bad_arguments", message: bad, ...BASIS_ON_EDGE_ERROR });
      }
      let r: Record<string, unknown> | null;
      try {
        r = await rpc(tool.rpc, { p_token: token, ...args }) as Record<string, unknown> | null;
      } catch (e) {
        // 查詢整筆失敗（逾時、連線中斷…）：資料庫那次的稽核會跟著回滾，這裡補一筆（只送代碼與請求編號，不送資料）
        const requestId = crypto.randomUUID();
        const code = e instanceof RpcError ? `upstream_${e.status}` : "upstream_unreachable";
        console.error("mcp-hq rpc failed", requestId, tool.name, code);
        try {
          await rpc("mcp_hq_report_failure", { p_token: token, p_tool: tool.name, p_code: code, p_request_id: requestId });
        } catch { /* 補記也失敗就只留在函式日誌 */ }
        return toolResult(msg.id, {
          error: "temporarily_unavailable",
          message: "查詢逾時或系統暫時有問題，已經記錄下來；請稍後再試。",
          request_id: requestId,
          ...BASIS_ON_EDGE_ERROR,
        });
      }
      if (!r || r.error === "invalid_token") return unauthorized("金鑰無效或已撤銷");
      return toolResult(msg.id, ignoredCount && !r.error
        ? { ...r, ignored_fields: ignored, ignored_count: ignoredCount, ignored_note: "這些欄位這支工具沒有，已忽略" }
        : r);
    }
    default:
      return json(rpcError(msg.id, -32601, `Method not found: ${method.slice(0, 60)}`));
  }
}

const LANDING_TEXT = `團購速報（NEW-ERP 總倉出貨給分店，只讀）v${SERVER_INFO.version}

這是給 AI 助理用的連接器網址，不是用瀏覽器開的網頁。
在 AI 助理（例如 Muse）的自訂連接器裡貼上這串網址，驗證方式選 Bearer token，填小瀾給的金鑰（hq_key_ 開頭）。
只能查：團購當日毛利速報、商品明細。不能改任何資料。
這不是進銷存系統的開單毛利（那是進銷存連接器），兩邊不可相加。
`;

// 根路徑＝/<函式代號> 或 /functions/v1/<函式代號>（可帶一個結尾斜線）。代號只收英數、底線、減號。
// 其他一律 404：含 //、多段子路徑、/.well-known/*、/register、/authorize、/token、編碼過的斜線等。
const ROOT_RE = /^(?:\/functions\/v1)?\/[A-Za-z0-9_-]{1,64}\/?$/;

export async function handler(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const url = new URL(req.url);
  try {
    if (ROOT_RE.test(url.pathname)) {
      if (req.method === "POST") return await handleMcp(req);
      if (req.method === "DELETE") return new Response(null, { status: 204, headers: CORS });
      if (req.method === "GET" && !(req.headers.get("accept") ?? "").includes("text/event-stream")) {
        return new Response(LANDING_TEXT, { status: 200, headers: { ...CORS, "Content-Type": "text/plain; charset=utf-8" } });
      }
      return new Response("Method Not Allowed", { status: 405, headers: { ...CORS, Allow: "POST" } });
    }
    return json({ error: "not_found" }, 404);
  } catch (e) {
    console.error("mcp-hq error", e instanceof Error ? e.message : e);
    return json(rpcError(null, -32603, "伺服器暫時有問題，請稍後再試"), 500);
  }
}

Deno.serve(handler);
