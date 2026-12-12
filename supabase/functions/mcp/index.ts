// mcp — AI 助理連接器（Model Context Protocol，Streamable HTTP，無狀態）
//
// 讓店主在 Claude（含 Claude Duet）/ Meta Muse 等助理裡直接查 ERP。
// 只讀，唯一例外：post_aid_surplus（店長同意後把總倉多派的貨發到互助板）。
//
// 路由（全部掛在 https://<ref>.supabase.co/functions/v1/mcp 底下）：
//   POST /                                        MCP JSON-RPC（initialize / tools/list / tools/call / ping）
//   GET  /.well-known/oauth-protected-resource    RFC 9728
//   GET  /.well-known/oauth-authorization-server  RFC 8414
//   GET  /.well-known/openid-configuration        同上（issuer 有路徑時，MCP 客戶端會用「路徑後接」這一支找）
//   POST /register                                RFC 7591 動態註冊
//   GET  /authorize                               轉去 admin 的 /oauth/authorize 讓店主登入、按允許
//   POST /token                                   authorization_code（PKCE S256）/ refresh_token
//
// 憑證兩種：OAuth 發的 nerp_at_…，或店主在 admin「AI 助理連接」自己產生的 nerp_key_…。
// 驗證、門市範圍、查詢全部在 DB（20261212000000_mcp_connector.sql 的 SECURITY DEFINER RPC），
// 這支只用 anon key 轉送，不碰 service role。
//
// 讀的環境值：SUPABASE_URL / SUPABASE_ANON_KEY（平台內建）、MCP_ADMIN_URL（選填，預設正式 admin 網址）。

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const ADMIN_URL = (Deno.env.get("MCP_ADMIN_URL") ?? "https://new-erp-admin.vercel.app").replace(/\/+$/, "");
const BASE = `${SUPABASE_URL.replace(/\/+$/, "")}/functions/v1/mcp`;

const PROTOCOL_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];
const SERVER_INFO = { name: "new-erp", title: "團購 ERP 助理", version: "1.0.0" };

const CORS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, content-type, mcp-protocol-version, mcp-session-id, last-event-id, x-client-info, apikey, x-api-key, api-key, x-auth-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS, DELETE",
  "Access-Control-Expose-Headers": "WWW-Authenticate, Mcp-Session-Id",
};

function json(body: unknown, status = 200, extra: Record<string, string> = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store", ...extra },
  });
}

async function rpc(fn: string, args: Record<string, unknown>): Promise<unknown> {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { apikey: ANON_KEY, Authorization: `Bearer ${ANON_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`rpc ${fn} ${res.status}: ${text.slice(0, 300)}`);
  return text ? JSON.parse(text) : null;
}

// ------------------------------------------------------------------ 工具定義 --
const STORE_ID = {
  type: "integer",
  description: "門市 ID（選填）。不給就是你帳號能看的全部門市。可用 list_my_stores 查。",
};

const TOOLS = [
  {
    name: "list_my_stores",
    title: "我的門市",
    description: "列出這個帳號能看的門市（store_id、店名）。其他工具的 store_id 從這裡拿。",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "get_today_briefing",
    title: "今日總覽",
    description:
      "店主的今日重點：今天截單的團、今天新單數、待取訂單數與金額、放超過 3 天未取的單數、" +
      "還沒收貨的調撥單數、今天已取貨金額。早上第一個問題或「今天怎麼樣」都先用這支。",
    inputSchema: { type: "object", properties: { store_id: STORE_ID } },
  },
  {
    name: "list_pending_pickups",
    title: "未取清單",
    description:
      "貨已到店、客人還沒取的訂單，最久的排前面。每筆有訂單號、客人暱稱、已等幾天、未取品項與金額、已通知幾次。" +
      "問「誰還沒來拿」「放超過 N 天的」用這支。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        older_than_days: { type: "integer", minimum: 0, description: "只列等超過幾天的（預設 0 = 全部）" },
        limit: { type: "integer", minimum: 1, maximum: 200, description: "最多回幾筆（預設 50）" },
      },
    },
  },
  {
    name: "get_order",
    title: "查一張訂單",
    description:
      "用訂單號查一張單：狀態、每個品項的數量金額、是否斷貨 / 待補貨、現在能不能取貨（與取貨頁同一套判定）、店裡庫存。" +
      "店員說「這張單為什麼不能取」時用這支。",
    inputSchema: {
      type: "object",
      properties: { order_no: { type: "string", description: "訂單號，例如 GRP-20261113-026-0012" } },
      required: ["order_no"],
    },
  },
  {
    name: "list_campaigns",
    title: "團購列表",
    description: "開團中的團與本店目前的單數 / 件數 / 金額。filter：open（預設）、closing_today、closing_soon（48 小時內截單）、arriving（3 天內預計到貨）。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        filter: { type: "string", enum: ["open", "closing_today", "closing_soon", "arriving"] },
        limit: { type: "integer", minimum: 1, maximum: 100, description: "最多回幾團（預設 30）" },
      },
    },
  },
  {
    name: "list_scheduled_campaigns",
    title: "排定要開的團",
    description:
      "總倉已排好、還沒開的團（含開團時間、截單時間），每團附 previous_runs：同一個商品在開團日前 lookback_days 天內開過的團與本店當時的單數 / 件數。" +
      "問「下週一要開哪些團」「要開的團最近有沒有開過」用這支；date 給開團日（YYYY-MM-DD），不給就列未來 3 週。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        date: { type: "string", format: "date", description: "開團日 YYYY-MM-DD（台北時間），不給 = 未來 3 週全部" },
        lookback_days: { type: "integer", minimum: 7, maximum: 365, description: "往前找幾天內開過（預設 180）" },
      },
    },
  },
  {
    name: "campaign_history",
    title: "開團紀錄查詢",
    description: "用商品或團名關鍵字查過去開過的團（含排定未開的），附本店單數 / 件數。問「這個以前開過嗎、賣得怎樣」用這支。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        keyword: { type: "string", description: "商品或團名關鍵字，至少 2 個字" },
        days: { type: "integer", minimum: 7, maximum: 730, description: "往前找幾天（預設 180）" },
        limit: { type: "integer", minimum: 1, maximum: 50, description: "最多回幾團（預設 20）" },
      },
      required: ["keyword"],
    },
  },
  {
    name: "list_incoming_transfers",
    title: "在途到貨",
    description: "已出貨、本店還沒按收貨的調撥單（總倉出貨、店對店），含品項與數量。問「今天會到什麼」用這支。",
    inputSchema: { type: "object", properties: { store_id: STORE_ID } },
  },
  {
    name: "sales_summary",
    title: "每日業績",
    description:
      "依日期列出新單數、下單金額、當天客人實際取走的金額（預設最近 7 天，最多 93 天）。" +
      "系統沒有記錄收款，取走金額不等於實收現金。比較本週 / 上週時呼叫兩次。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        date_from: { type: "string", format: "date", description: "YYYY-MM-DD（台北時間）" },
        date_to: { type: "string", format: "date", description: "YYYY-MM-DD，預設今天" },
      },
    },
  },
  {
    name: "list_aid_surplus",
    title: "今日總倉多派",
    description:
      "今天從總倉收進來、扣掉已承諾給客人（以及已經掛在互助板上）之後多出來的貨，每家店一張清單。" +
      "can_post 是可以發到互助交流板的件數。今日總覽的 aid_surplus_items > 0 時用這支看明細。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        date: { type: "string", format: "date", description: "YYYY-MM-DD，預設今天" },
      },
    },
  },
  {
    name: "get_campaign",
    title: "團的明細",
    description: "單一團的品項、團購價、原價、上限、有沒有斷貨，以及本店各品項的單數 / 件數 / 已取件數。需要團號（GRP-…）。",
    inputSchema: {
      type: "object",
      properties: { store_id: STORE_ID, campaign_no: { type: "string", description: "團號，例：GRP-20261209-046" } },
      required: ["campaign_no"],
    },
  },
  {
    name: "search_products",
    title: "商品搜尋",
    description: "用關鍵字找商品規格（sku_id）、原價、最近一次開團的團號與團購價、本店目前庫存。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        keyword: { type: "string", description: "商品名、規格或商品編號，至少 2 個字" },
        limit: { type: "integer", minimum: 1, maximum: 50, description: "預設 20" },
      },
      required: ["keyword"],
    },
  },
  {
    name: "get_stock",
    title: "本店庫存",
    description:
      "本店庫存：在庫、已答應客人還沒取、還能再配（free_to_allocate）。給 keyword 查特定商品；不給就列有庫存的品項。" +
      "only：free（還能配的）、short（帳上不夠給客人的）、negative（帳上負數）。總倉帳號要帶 store_id。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        keyword: { type: "string", description: "商品關鍵字（選填）" },
        only: { type: "string", enum: ["free", "short", "negative"] },
        limit: { type: "integer", minimum: 1, maximum: 200, description: "預設 50" },
      },
    },
  },
  {
    name: "list_aid_board",
    title: "互助交流板",
    description:
      "互助板上進行中的貼文（釋出 / 求貨）。scope：others（別店的，預設）、mine（自己的）、all。can_claim=true 的可以到後台認領。",
    inputSchema: {
      type: "object",
      properties: {
        scope: { type: "string", enum: ["others", "mine", "all"] },
        type: { type: "string", enum: ["offer", "request"], description: "offer=釋出、request=求貨" },
        keyword: { type: "string", description: "商品關鍵字（選填）" },
        limit: { type: "integer", minimum: 1, maximum: 200, description: "預設 50" },
      },
    },
  },
  {
    name: "list_restock_requests",
    title: "補貨申請",
    description: "本店的補貨申請與目前狀態（待審核、已核准、已出貨、已收貨、退回…）與品項。status=open 只看還沒收貨的。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        status: { type: "string", enum: ["open", "pending", "approved_transfer", "approved_pr", "shipped", "received", "rejected", "cancelled"] },
        days: { type: "integer", minimum: 1, maximum: 180, description: "往前幾天，預設 30" },
        limit: { type: "integer", minimum: 1, maximum: 100, description: "預設 30" },
      },
    },
  },
  {
    name: "find_customer_orders",
    title: "找客人的單",
    description: "用客人暱稱、LINE 名稱或會員編號找本店的訂單與還沒取的品項 / 金額。預設只列還沒結的單。沒有電話。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        keyword: { type: "string", description: "暱稱、LINE 名稱或會員編號" },
        include_closed: { type: "boolean", description: "true = 連已完成 / 取消的單一起列" },
        limit: { type: "integer", minimum: 1, maximum: 100, description: "預設 30" },
      },
      required: ["keyword"],
    },
  },
  {
    name: "top_items",
    title: "熱銷排行",
    description: "期間內本店訂量最多的商品（件數、單數、金額、已取件數），預設最近 30 天，最多 93 天。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        date_from: { type: "string", format: "date" },
        date_to: { type: "string", format: "date" },
        limit: { type: "integer", minimum: 1, maximum: 100, description: "預設 20" },
      },
    },
  },
  {
    name: "list_stockouts",
    title: "最近斷貨",
    description: "最近斷貨的品項、哪個團、影響本店幾張單（附單號）。預設 7 天。",
    inputSchema: {
      type: "object",
      properties: { store_id: STORE_ID, days: { type: "integer", minimum: 1, maximum: 60 } },
    },
  },
].map((t) => ({ ...t, annotations: { readOnlyHint: true, openWorldHint: false } }));

// 會寫入的工具：一定要店長在對話裡明確說好才呼叫
const WRITE_TOOLS = [
  {
    name: "post_aid_surplus",
    title: "把多派的貨發到互助",
    description:
      "把總倉多派的貨發到互助交流板，讓別家店認領。數量不能超過 list_aid_surplus 的 can_post；" +
      "list_aid_surplus 查的是哪一天，這裡的 date 就要帶同一天（預設今天，最多回溯 3 天）。" +
      "⚠ 呼叫前一定要先把要發的品項與數量列給店長看，店長明確同意後才呼叫；店長沒說好就不要呼叫。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: { type: "integer", description: "門市 ID（必填）" },
        items: {
          type: "array",
          minItems: 1,
          maxItems: 100,
          items: {
            type: "object",
            properties: {
              sku_id: { type: "integer" },
              qty: { type: "number", exclusiveMinimum: 0 },
            },
            required: ["sku_id", "qty"],
          },
        },
        expires_days: { type: "integer", minimum: 1, maximum: 14, description: "貼文幾天後下架（預設 3）" },
        date: { type: "string", format: "date", description: "多派是哪一天到的貨（YYYY-MM-DD），要跟 list_aid_surplus 的 date 一樣；預設今天" },
      },
      required: ["store_id", "items"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  },
];

const ALL_TOOLS = [...TOOLS, ...WRITE_TOOLS];

const TOOL_NAMES = new Set(ALL_TOOLS.map((t) => t.name));

const INSTRUCTIONS =
  "這是「團購 ERP 助理」的工具。除了 post_aid_surplus（店長同意後把多派的貨發到互助板），其他都只能查。" +
  "資料是繁體中文，時間都是台北時間。" +
  "回答店主時講結論和要他做的事，不要貼原始 JSON。客人只有暱稱與訂單號，沒有電話。" +
  "金額是商品金額（已扣品項折扣、未扣整單折扣與運費）；系統沒有記錄收款。";

// ----------------------------------------------------------------- MCP 本體 --
type RpcMsg = { jsonrpc?: string; id?: string | number | null; method?: string; params?: Record<string, unknown> };

function rpcResult(id: RpcMsg["id"], result: unknown) {
  return { jsonrpc: "2.0", id, result };
}
function rpcError(id: RpcMsg["id"], code: number, message: string) {
  return { jsonrpc: "2.0", id: id ?? null, error: { code, message } };
}

function unauthorized(desc: string) {
  return json({ error: "invalid_token", error_description: desc }, 401, {
    // header 只能放 ASCII（中文會讓 Response 建構直接丟例外 → 500），說明文字只放 body
    "WWW-Authenticate":
      `Bearer error="invalid_token", ` +
      `resource_metadata="${BASE}/.well-known/oauth-protected-resource"`,
  });
}

// 憑證可能從好幾種地方來：各家助理放金鑰的位置不一樣（2026-12-12 平鎮店用 Muse 連，
// 金鑰沒放在 Authorization → 一律 401 卡住）。依序收：
//   Authorization: Bearer xxx / Authorization: xxx / X-API-Key / Api-Key / ?key= / ?token=
// 只認 nerp_ 開頭的那一段，前後多貼的空白、引號、「Bearer 」都去掉。
function extractToken(req: Request): string {
  const url = new URL(req.url);
  const candidates = [
    req.headers.get("authorization"),
    req.headers.get("x-api-key"),
    req.headers.get("api-key"),
    req.headers.get("x-auth-token"),
    url.searchParams.get("key"),
    url.searchParams.get("token"),
    url.searchParams.get("api_key"),
  ];
  for (const c of candidates) {
    const m = (c ?? "").match(/nerp_[a-z]+_[0-9a-f]{16,}/i);
    if (m) return m[0];
  }
  return "";
}

// 有人把連接器網址直接用瀏覽器打開（或貼到 LINE 被預覽）：給一段看得懂的說明，不要回 405。
// Supabase 預設網域會把 text/html 強制改成 text/plain，所以直接寫純文字。
const LANDING_TEXT = `團購 ERP 助理

這是給 AI 助理用的連接器網址，不是用瀏覽器開的網頁。
請把下面這串網址「整段」貼到 AI 助理的「自訂連接器」裡：

__BASE__

‧ Claude：設定 → 連接器 → 新增自訂連接器，貼上網址後按「連接」，登入 ERP 按「允許」。
‧ Muse 等只能用金鑰的助理：到 ERP 後台「AI 助理連接」產生金鑰，連接時把金鑰填在驗證欄位。
`;

async function handleMcp(req: Request): Promise<Response> {
  const token = extractToken(req);
  if (!token) return unauthorized("缺少憑證");

  let msg: RpcMsg;
  try {
    msg = await req.json();
  } catch {
    return json(rpcError(null, -32700, "Parse error"), 400);
  }
  if (Array.isArray(msg) || typeof msg !== "object" || msg === null) {
    return json(rpcError(null, -32600, "Invalid Request"), 400);
  }

  const isNotification = msg.id === undefined;
  const method = msg.method ?? "";

  // tools/call 的驗證在 mcp_call 裡一起做（省一趟）；其他方法先問一次憑證還能不能用，
  // 不能用就回 401，客戶端才會去 refresh / 重新登入。
  if (method !== "tools/call") {
    const ok = await rpc("mcp_check_token", { p_token: token });
    if (ok !== true) return unauthorized("憑證無效或已撤銷");
  }

  if (isNotification) return new Response(null, { status: 202, headers: CORS });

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
      return json(rpcResult(msg.id, { tools: ALL_TOOLS }));
    case "tools/call": {
      const name = String(msg.params?.name ?? "");
      const args = (msg.params?.arguments ?? {}) as Record<string, unknown>;
      if (!TOOL_NAMES.has(name)) return json(rpcError(msg.id, -32602, `Unknown tool: ${name}`));
      const result = await rpc("mcp_call", { p_token: token, p_tool: name, p_args: args }) as
        Record<string, unknown> | null;
      if (result && result.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      const isError = !!result && typeof result.error === "string";
      return json(rpcResult(msg.id, {
        content: [{ type: "text", text: JSON.stringify(result) }],
        structuredContent: result ?? {},
        isError,
      }));
    }
    default:
      return json(rpcError(msg.id, -32601, `Method not found: ${method}`));
  }
}

// --------------------------------------------------------------- OAuth 2.1 --
function asMetadata() {
  return {
    issuer: BASE,
    authorization_endpoint: `${BASE}/authorize`,
    token_endpoint: `${BASE}/token`,
    registration_endpoint: `${BASE}/register`,
    response_types_supported: ["code"],
    grant_types_supported: ["authorization_code", "refresh_token"],
    code_challenge_methods_supported: ["S256"],
    token_endpoint_auth_methods_supported: ["none"],
    scopes_supported: ["erp.read"],
    subject_types_supported: ["public"],
  };
}

async function handleRegister(req: Request): Promise<Response> {
  const body = await req.json().catch(() => null) as Record<string, unknown> | null;
  const uris = Array.isArray(body?.redirect_uris) ? (body!.redirect_uris as unknown[]).map(String) : [];
  const r = await rpc("mcp_oauth_register", {
    p_client_name: String(body?.client_name ?? ""),
    p_redirect_uris: uris,
  }) as Record<string, unknown>;
  if (r?.error) {
    return json({ error: r.error, error_description: "redirect_uris 必須是 https 或本機網址" }, 400);
  }
  return json({
    ...r,
    client_id_issued_at: Math.floor(Date.now() / 1000),
    token_endpoint_auth_method: "none",
    grant_types: ["authorization_code", "refresh_token"],
    response_types: ["code"],
  }, 201);
}

function handleAuthorize(url: URL): Response {
  const p = url.searchParams;
  const redirect = p.get("redirect_uri") ?? "";
  if (p.get("response_type") !== "code" || !p.get("client_id") || !redirect) {
    return json({ error: "invalid_request", error_description: "缺少 response_type=code / client_id / redirect_uri" }, 400);
  }
  if (!p.get("code_challenge") || (p.get("code_challenge_method") ?? "") !== "S256") {
    // redirect_uri 還沒驗過，不能把錯誤導回去，直接回 400
    return json({ error: "invalid_request", error_description: "需要 PKCE（code_challenge_method=S256）" }, 400);
  }
  const next = new URL(`${ADMIN_URL}/oauth/authorize`);
  for (const k of ["client_id", "redirect_uri", "state", "code_challenge", "code_challenge_method", "scope", "resource"]) {
    const v = p.get(k);
    if (v !== null) next.searchParams.set(k, v);
  }
  return new Response(null, { status: 302, headers: { ...CORS, Location: next.toString() } });
}

async function handleToken(req: Request): Promise<Response> {
  const ct = req.headers.get("content-type") ?? "";
  let f: URLSearchParams;
  if (ct.includes("application/json")) {
    const b = await req.json().catch(() => ({})) as Record<string, string>;
    f = new URLSearchParams(b);
  } else {
    f = new URLSearchParams(await req.text());
  }
  const r = await rpc("mcp_oauth_token", {
    p_grant_type: f.get("grant_type") ?? "",
    p_client_id: f.get("client_id") ?? "",
    p_code: f.get("code"),
    p_redirect_uri: f.get("redirect_uri"),
    p_code_verifier: f.get("code_verifier"),
    p_refresh_token: f.get("refresh_token"),
  }) as Record<string, unknown>;
  if (r?.error) return json(r, 400, { Pragma: "no-cache" });
  return json({ ...r, scope: "erp.read" }, 200, { Pragma: "no-cache" });
}

function safeDecode(p: string): string {
  try {
    return decodeURIComponent(p);
  } catch {
    return p;
  }
}

// ------------------------------------------------------------------- 入口 ---
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });

  const url = new URL(req.url);
  // 平台給的 pathname 是 /mcp/...（或 /functions/v1/mcp/...），只留函式後面那段
  // 只留 /mcp 後面那段。⚠ 網址後面直接黏字（「…/mcp，用」）在閘道就 404 了、進不到這裡，
  // 那種只能靠後台的「複製」鈕避免；這裡只處理 /mcp/ 之後的雜訊。
  const rest = safeDecode(url.pathname).replace(/^.*?\/mcp/, "");
  const path = (rest.startsWith("/") ? rest.replace(/\/+$/, "") : "") || "/";

  try {
    if (req.method === "GET" && path.startsWith("/.well-known/oauth-protected-resource")) {
      return json({
        resource: BASE,
        authorization_servers: [BASE],
        bearer_methods_supported: ["header"],
        scopes_supported: ["erp.read"],
        resource_name: SERVER_INFO.title,
      });
    }
    if (req.method === "GET" &&
        (path.startsWith("/.well-known/oauth-authorization-server") || path.startsWith("/.well-known/openid-configuration"))) {
      return json(asMetadata());
    }
    if (path === "/register" && req.method === "POST") return await handleRegister(req);
    if (path === "/authorize" && req.method === "GET") return handleAuthorize(url);
    if (path === "/token" && req.method === "POST") return await handleToken(req);

    if (path === "/") {
      if (req.method === "POST") return await handleMcp(req);
      if (req.method === "DELETE") return new Response(null, { status: 204, headers: CORS });
      // 無狀態伺服器：MCP 客戶端要開 SSE 串流就回 405（規格允許）；人用瀏覽器打開就給說明頁
      if (req.method === "GET" && !(req.headers.get("accept") ?? "").includes("text/event-stream")) {
        return new Response(LANDING_TEXT.replace("__BASE__", BASE), {
          status: 200,
          headers: { ...CORS, "Content-Type": "text/plain; charset=utf-8" },
        });
      }
      return new Response("Method Not Allowed", { status: 405, headers: { ...CORS, Allow: "POST" } });
    }
    return json({ error: "not_found" }, 404);
  } catch (e) {
    console.error("mcp error", e);
    return json(rpcError(null, -32603, "伺服器暫時有問題，請稍後再試"), 500);
  }
});
