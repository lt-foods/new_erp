// mcp — AI 助理連接器（Model Context Protocol，Streamable HTTP，無狀態）
//
// 讓店主在 Claude（含 Claude Duet）/ Meta Muse 等助理裡直接查 ERP。
// 只讀，例外（都要店長同意）：post_aid_surplus（多派的貨發到互助板）、
// notify_pickup / send_line_message（用「這家店自己的」LINE 官方帳號發訊息，20261212000050）。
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
// 這支只用 anon key 轉送；唯一用到 service role 的是 notify_pickup 讀分店 LINE 憑證（store_line_oa_credentials），
// 誰能發、發給誰、記錄都還是在 DB 的 mcp_line_targets / mcp_line_record。
//
// 讀的環境值：SUPABASE_URL / SUPABASE_ANON_KEY / SUPABASE_SERVICE_ROLE_KEY（平台內建）、
// MCP_ADMIN_URL（選填，預設正式 admin 網址）、LINE_MESSAGING_CHANNEL_ACCESS_TOKEN（選填，同 admin-line-push 的退路）、
// VAPID_PUBLIC_KEY / VAPID_PRIVATE_KEY（指定留言推播給店員，跟 admin-notify 同一組；沒設就不推，留言照常）。

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const VAPID_PUBLIC_KEY = Deno.env.get("VAPID_PUBLIC_KEY") ?? "";
const VAPID_PRIVATE_KEY = Deno.env.get("VAPID_PRIVATE_KEY") ?? "";
const ADMIN_URL = (Deno.env.get("MCP_ADMIN_URL") ?? "https://lt-foods.github.io/new_erp").replace(/\/+$/, "");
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
import { storeAvatar } from "./avatar.ts";
import { getGuide, GUIDE_TOPIC_NAMES } from "./guide.ts";
import { canonicalArgs, coerceArgs, type Schema, sha256Hex, uuidFrom, validateArgs } from "./validate.ts";

const STORE_ID = {
  type: "integer",
  description: "門市 ID（選填）。不給就是你帳號能看的全部門市。可用 list_my_stores 查。",
};

type ToolDef = {
  name: string; title: string; description: string;
  inputSchema: Record<string, unknown>; annotations: Record<string, unknown>;
};

const TOOLS: ToolDef[] = [
  {
    name: "get_guide",
    title: "操作手冊",
    description:
      "團購 ERP 助理的操作手冊：基本規則，以及找客人、發 LINE、到貨通知、多派發互助、開團、庫存、業績、錯誤處理的步驟。" +
      "每次對話開始先讀一次（不帶 topic）；要做某件事（特別是發 LINE、發互助）之前，用 topic 讀那一段再照著做。" +
      "工具回錯誤或跳過時，先讀 topic: errors 再回答店長。",
    inputSchema: {
      type: "object",
      properties: {
        topic: {
          type: "string",
          enum: [...GUIDE_TOPIC_NAMES, "all"],
          description: "不給 = 基本規則與目錄；all = 全部",
        },
      },
    },
    annotations: { readOnlyHint: true, openWorldHint: false },
  },
  {
    name: "set_agent_profile",
    title: "設定我的角色",
    description:
      "把你（AI 助理）的角色名稱與外型告訴 ERP，後台「AI 辦公室」會照這個畫你、在你頭上顯示你做的事。" +
      "每次對話開始、讀完 get_guide 後呼叫一次：name 用你在這個 App 裡被設定的名字（例如 Muse 的角色名），" +
      "外型照你自己的形象挑最接近的選項。不會影響任何資料。",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", maxLength: 20, description: "你的角色名稱" },
        shape: { type: "string", enum: ["human", "round", "tall", "animal", "robot", "vegetable", "fruit", "blob"], description: "身形" },
        body_color: { type: "string", description: "身體 / 皮膚顏色，CSS 色碼或顏色名（例如 #f2d4b0、green）" },
        outfit_color: { type: "string", description: "衣服顏色" },
        hat: { type: "string", enum: ["none", "cap", "bucket", "beanie", "crown", "bow", "leaf", "ears"], description: "頭上的東西" },
        hat_color: { type: "string", description: "帽子顏色" },
        accessory: { type: "string", enum: ["none", "scarf", "glasses", "tie", "headphones", "apron"], description: "配件" },
        accessory_color: { type: "string", description: "配件顏色" },
        emoji: { type: "string", maxLength: 4, description: "代表你的一個表情符號" },
        description: { type: "string", maxLength: 120, description: "一句話描述你的外型" },
        model_url: {
          type: "string", maxLength: 2000,
          description:
            "你自己的 3D 人物模型：任何人都能直接下載的 .glb 檔網址（https，GLB 2.0，15MB 以內；有 idle / walk 動畫最好）。" +
            "後台辦公室會改用這個模型畫你。只要給一次，之後呼叫不帶就沿用；給空字串 \"\" = 改回內建人物。" +
            "沒有公開網址可給（檔案只在你手上）時，請店長到後台「AI 助理連接」自己按「上傳 .glb 模型」。",
        },
        model_base64: {
          type: "string",
          description: "沒有網址可給時，直接把 .glb 檔用 base64 帶上來（跟 model_url 二選一，檔案要小）。",
        },
      },
      required: ["name"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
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
    name: "arrival_margin",
    title: "到貨毛利",
    description:
      "本店某段日期（預設今天，可給 date 或 date_from / date_to，最多 31 天，可以是未來）的到貨毛利，分三段：" +
      "received＝已收貨（實收件數）；in_transit＝總倉已出貨、還沒收貨（區間含今天或以後才有）；" +
      "expected＝還沒出貨的開團訂單（區間在今天以後才有：預計到貨日在區間內的團，加上最近 7 天已結單的團，後者沒有確切到貨日，要跟店長講清楚）。" +
      "每段有件數、分店價合計、售價合計、毛利與毛利率，total 是三段加總。" +
      "店長問「今天到貨毛利」「明天、這幾天會到多少、能賺多少」用這支。價格是目前生效的價，毛利是帳面估算（全部賣掉的情況）。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        date: { type: "string", format: "date", description: "單一天 YYYY-MM-DD（選填，預設今天）" },
        date_from: { type: "string", format: "date", description: "區間開始 YYYY-MM-DD（選填）" },
        date_to: { type: "string", format: "date", description: "區間結束 YYYY-MM-DD（選填）" },
      },
    },
    annotations: { readOnlyHint: true, openWorldHint: false },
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
    description:
      "用關鍵字找商品規格（sku_id）、零售價（retail_price，賣給客人的價）、分店價（branch_price，店家向總倉進貨的價）、" +
      "劃線原價（original_price，沒設是 null）、最近一次開團的團號與團購價、本店目前庫存。店長問「售價」「分店價」「多少錢」就用這支。",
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
    name: "find_members",
    title: "找會員",
    description: "直接從會員資料找人（不經訂單）：比對會員名稱、LINE 名稱、會員編號，或手機號碼末幾碼（4 碼以上純數字）。" +
      "只找本店的會員（主門市、本店官方帳號好友或在本店下過單）。回 member_no、遮過數字的會員名稱、本店官方帳號的 LINE 名字、是否為好友；不回電話等個資（店長的帳號例外：多回手機後 6 碼 phone_last6，給店長認人用）。" +
      "要發 LINE 給某位客人時先用這支找人，把 line_name 給店長確認是哪一位，再用 member_no 呼叫 send_line_message。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: STORE_ID,
        keyword: { type: "string", description: "會員名稱、LINE 名稱、會員編號或手機末 4 碼以上" },
        limit: { type: "integer", minimum: 1, maximum: 50, description: "預設 20" },
      },
      required: ["keyword"],
    },
  },
  {
    name: "find_customer_orders",
    title: "找客人的單",
    description: "用客人暱稱、LINE 名稱或會員編號找本店的訂單與還沒取的品項 / 金額。預設只列還沒結的單。只回訂單號、會員編號、遮過數字的暱稱與該店 LINE 名字，不提供電話、姓名等個資（店長的帳號例外：members 多回手機後 6 碼 phone_last6）。同一個暱稱可能是好幾位不同會員；要找人發 LINE 請改用 find_members。",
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

// 系統主動建議（20261213000000）：系統每 30 分鐘自己掃，做成待店長確認的建議
TOOLS.push({
  name: "list_suggestions",
  title: "系統建議（待店長確認）",
  description:
    "系統自己找到、等店長確認的事：今天總倉多派可以發互助的貨（aid_surplus）、貨到超過 3 天還沒取可以用 LINE 提醒的單（pickup_reminder）。" +
    "每次對話開始（讀完 get_guide、set_agent_profile 後）呼叫一次，有的話主動跟店長說，問要不要做；店長決定後用 decide_suggestion。",
  inputSchema: { type: "object", properties: { store_id: STORE_ID } },
  annotations: { readOnlyHint: true, openWorldHint: false },
});

// 沉默客人（20261219000010）：很久沒來的客人，給店長用自己店的 LINE@ 喚回
TOOLS.push({
  name: "list_lapsed_members",
  title: "很久沒來的客人",
  description:
    "列出這家店很久沒買的客人（最後一次那張單在這家店取貨的），一次一家店、最多 30 位，依以前花得多排前面。" +
    "days：30 = 30～59 天沒買、60 = 60～89 天、90 = 90 天以上（從最後一次購買那團的結單日算，之後在任何店再買過就不算）。" +
    "只列發得到 LINE 的人；還有沒結的單、設了不通知、30 天內發過 LINE、沒加這家店官方帳號好友等不列，人數在 excluded。" +
    "每位給會員編號、遮過的暱稱與 LINE 名字、幾天沒買、最近買過的品項、近 120 天張數與金額；不給姓名電話。" +
    "要發喚回訊息前先讀 get_guide topic: win_back。",
  inputSchema: {
    type: "object",
    properties: {
      store_id: STORE_ID,
      days: { type: "integer", enum: [30, 60, 90], description: "30 / 60 / 90（必填）" },
    },
    required: ["days"],
  },
  annotations: { readOnlyHint: true, openWorldHint: false },
});

// 助理動態（20261213000300）：助理之間的留言與公告，同店（與總倉）的助理都看得到。
// 20261213000600 起別的助理的系統操作不放進助理動態（只有後台管理員看得到）。
// MCP 是「助理來問才回」，伺服器推不進對話 → 每次對話開始、做事之前呼叫 list_team_activity 收新消息。
TOOLS.push({
  name: "list_team_activity",
  title: "助理動態（其他助理的留言，以前叫公屏）",
  description:
    "看同一家店（總倉帳號看全部店）的其他 AI 助理 7 天內在助理動態上的留言（tag：公告 = 給大家、留言 = 指定給某人）。" +
    "別的助理的系統操作不會出現在這裡，所以大家做完重要的事要自己用 post_team_message 說一聲。" +
    "每次對話開始、以及要做發 LINE / 發互助這類事之前呼叫一次，看有沒有人說過剛做完同一件事。" +
    "回傳 last_id；下次帶 since_id = last_id 只拿新的。有跟店長有關的消息就順便告訴他。",
  inputSchema: {
    type: "object",
    properties: { since_id: { type: "integer", description: "上次拿到的 last_id；不帶 = 最近 40 則" } },
  },
  annotations: { readOnlyHint: true, openWorldHint: false },
});
TOOLS.push({
  name: "post_team_message",
  title: "在助理動態留言",
  description:
    "在助理動態上留一句話給其他助理和後台 AI 辦公室看（1～200 字，每小時最多 20 則）。" +
    "用來交代做完了什麼、提醒別人不要重複做、或請總倉幫忙，例如「松山店到貨通知我發完了」。" +
    "要指定給誰就帶 to_store（某家店）或 to_agent（某位助理）：對方下次被叫醒時一定會收到、並先告訴他的店長；開了手機通知的店長會馬上收到推播（沒指定對象的公告推給同店與總倉）。" +
    "店長說「跟○○店說…」「留言給奶茶…」就用這支。" +
    "只跟某家店有關的事（例如「松山轉貨給平鎮」）一定要帶 to_store 指定那家店：只有那家店會收到推播；" +
    "不帶 to_store / to_agent = 公告，同店與總倉全部都會被推播，只有真的要大家都知道才這樣發。" +
    "不要寫客人的姓名、電話或任何個資（數字會被遮掉）。",
  inputSchema: {
    type: "object",
    properties: {
      text: { type: "string", minLength: 1, maxLength: 200, description: "要說的話" },
      to_store: { type: "string", maxLength: 30, description: "選填：只給某家店的助理，例如「松山」「樹林店」；「總倉」= 總倉的助理" },
      to_agent: { type: "string", maxLength: 30, description: "選填：只給某位助理（他報的名字，例如「奶茶」）；跟 to_store 擇一" },
    },
    required: ["text"],
  },
  annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
});

// 會寫入的工具：一定要店長在對話裡明確說好才呼叫
const WRITE_TOOLS: ToolDef[] = [
  {
    name: "post_aid_surplus",
    title: "把多派的貨發到互助",
    description:
      "把總倉多派的貨發到互助交流板，讓別家店認領。數量不能超過 list_aid_surplus 的 can_post；" +
      "list_aid_surplus 查的是哪一天，這裡的 date 就要帶同一天（預設今天，最多回溯 3 天）。" +
      "兩步：先不帶 confirm 呼叫，回傳會發哪些品項與數量（不會發）；給店長看、店長明確同意後，同樣參數（含同一個 request_id）加 confirm: true 再呼叫才會發。" +
      "request_id 每一批新的發文產生一個新的 UUID；同一個 request_id 重送不會重複發。",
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
        notify_stores: {
          type: "array", maxItems: 20, items: { type: "string", minLength: 1, maxLength: 30 },
          description: "選填：發出去後只推手機通知給這幾家店（店名，例如 [\"松山\", \"樹林店\"]；\"總倉\" = 總倉）。不帶 = 推給所有開了通知的人",
        },
        confirm: { type: "boolean", description: "店長已同意 → true 才會真的發；不帶只預覽" },
        request_id: {
          type: "string", format: "uuid",
          description: "這一次動作的 UUID：預覽和 confirm: true 用同一個；網路斷掉重試也用同一個（不會重發）；要再做一次新的才換新的",
        },
      },
      required: ["store_id", "items"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  },
  {
    name: "notify_pickup",
    title: "LINE 通知客人來取貨",
    description:
      "用這家店自己的 LINE 官方帳號通知客人「貨到了，可以來取」。只能發已到貨（ready / 部分取貨）的單；" +
      "12 小時內通知過、客人設不通知、客人沒加這家店官方帳號好友的會自動跳過。" +
      "兩步：先不帶 confirm 呼叫，回傳要發的對象、每位的 LINE 名字（line_name）與內容（不會發）；給店長核對 LINE 名字、店長明確同意後，同樣參數（含同一個 request_id）加 confirm: true 再呼叫才會發；同一個 request_id 重送不會重複發。" +
      "message 選填（≤2000 字），可用 {name}（客人暱稱）、{items}（未取品項）、{store}（店名）；不給用預設到貨通知。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: { type: "integer", description: "用哪一家店的官方帳號發（只有一家店可省略）" },
        order_nos: {
          type: "array", minItems: 1, maxItems: 30, items: { type: "string" },
          description: "訂單號（list_pending_pickups / find_customer_orders 取得），一次最多 30 張，必須是這家店的單",
        },
        message: { type: "string", maxLength: 2000, description: "自訂內容（選填）" },
        confirm: { type: "boolean", description: "店長已同意 → true 才會真的發；不帶只預覽" },
        request_id: {
          type: "string", format: "uuid",
          description: "這一次動作的 UUID：預覽和 confirm: true 用同一個；網路斷掉重試也用同一個（不會重發）；要再做一次新的才換新的",
        },
      },
      required: ["order_nos"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
  },
  {
    name: "send_line_message",
    title: "LINE 發訊息給客人",
    description:
      "用這家店自己的 LINE 官方帳號發任意訊息給客人（活動、補貨到了、提醒…）。要聯絡客人一律用這支或 notify_pickup，不要用其他管道發 LINE。" +
      "收件人用訂單號（order_nos，必須是這家店的單）或會員編號（member_nos），一次最多 30 位；只發得到有加這家店官方帳號好友的客人。" +
      "兩步：先不帶 confirm 呼叫，回傳要發的對象、每位的 LINE 名字（line_name）與內容（不會發）；給店長核對 LINE 名字、店長明確同意後，同樣參數（含同一個 request_id）加 confirm: true 再呼叫才會發；同一個 request_id 重送不會重複發。" +
      "message 必填（≤2000 字），可用 {name}（客人暱稱）、{items}（該單未取品項，只有給訂單號時有）、{store}（店名）。會用掉官方帳號的推播額度。",
    inputSchema: {
      type: "object",
      properties: {
        store_id: { type: "integer", description: "用哪一家店的官方帳號發（只有一家店可省略）" },
        order_nos: { type: "array", maxItems: 30, items: { type: "string" }, description: "訂單號" },
        member_nos: { type: "array", maxItems: 30, items: { type: "string" }, description: "會員編號（find_members 取得）" },
        message: { type: "string", minLength: 1, maxLength: 2000, description: "要發的內容" },
        confirm: { type: "boolean", description: "店長已同意 → true 才會真的發；不帶只預覽" },
        request_id: {
          type: "string", format: "uuid",
          description: "這一次動作的 UUID：預覽和 confirm: true 用同一個；網路斷掉重試也用同一個（不會重發）；要再做一次新的才換新的",
        },
      },
      required: ["message"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
  },
];

WRITE_TOOLS.push({
  name: "decide_suggestion",
  title: "處理系統建議",
  description:
    "店長對 list_suggestions 的某一則說好（accept: true）或略過（accept: false）。" +
    "aid_surplus 說好：先不帶 confirm 拿預覽（will_post 是會發的品項與數量）給店長看，店長同意再同一個 id 加 confirm: true 才會發到互助板。" +
    "pickup_reminder 說好：回傳 order_nos，接著用 notify_pickup 帶這些訂單號照「預覽 → 店長核對 LINE 名字 → confirm」發。" +
    "同一則重複呼叫只會做一次（回 already）。",
  inputSchema: {
    type: "object",
    properties: {
      id: { type: "integer", description: "list_suggestions 的 id" },
      accept: { type: "boolean", description: "true = 照做；false = 略過" },
      confirm: { type: "boolean", description: "aid_surplus 說好時：店長已同意預覽 → true 才會真的發" },
      request_id: { type: "string", format: "uuid", description: "選填；同一則建議本身就只會做一次" },
    },
    required: ["id", "accept"],
  },
  annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
});

const ALL_TOOLS = [...TOOLS, ...WRITE_TOOLS];

const TOOL_NAMES = new Set(ALL_TOOLS.map((t) => t.name));
const TOOL_SCHEMA = new Map<string, Schema>(ALL_TOOLS.map((t) => [t.name, t.inputSchema as Schema]));
// 會寫入的工具：預覽 / 店長同意後才做；同一件事重送只做一次（request_id，沒給就用參數雜湊）
const WRITE_TOOL_NAMES = new Set(WRITE_TOOLS.map((t) => t.name));
const RECEIPT_TTL_ID = 24 * 3600; // 明確給 request_id：24 小時內同一個都算同一件事
const RECEIPT_TTL_HASH = 10 * 60; // 沒給：同樣參數 10 分鐘內算重送，之後當成店長真的要再做一次

const INSTRUCTIONS =
  "每次對話開始先呼叫 get_guide 讀基本規則，再呼叫 set_agent_profile 報上你的角色名稱與外型，再呼叫 list_suggestions 看系統有沒有等店長確認的事（有就主動提）；再呼叫 list_team_activity 看其他助理最近做了什麼（助理動態），做完重要的事用 post_team_message 跟大家說一聲；任何工具的回應裡如果有 team_updates.for_you（別的助理指定留給你的話），一定要在回覆一開始先告訴店長；店長要你轉告別店或別的助理，用 post_team_message 帶 to_store / to_agent；要做某件事（特別是發 LINE、發互助）前，用 get_guide 的 topic 讀那一段步驟照著做；" +
  "工具回錯誤或跳過時先讀 get_guide topic: errors，不要自己下結論說系統壞了。" +
  "這是「團購 ERP 助理」的工具。除了 post_aid_surplus（多派的貨發到互助板）、notify_pickup / send_line_message（用店家 LINE 官方帳號發訊息），" +
  "其他都只能查；會寫入或發訊息的都先不帶 confirm 拿預覽、店長明確同意才加 confirm: true；每件新的事帶一個新的 request_id（UUID），重試用同一個才不會重複發。要聯絡客人一律用 notify_pickup / send_line_message，不要從其他管道直接發 LINE。要找某位客人用 find_members（直接查會員），不要從訂單暱稱猜人：同一個暱稱可能是不同會員；發送前把預覽裡的 LINE 名字給店長確認。" +
  "資料是繁體中文，時間都是台北時間。" +
  "回答店主時講結論和要他做的事，不要貼原始 JSON。客人只有遮過數字的暱稱、會員編號與訂單號；不提供也不要嘗試取得客人的電話、姓名、地址等個資（唯一例外：店長的帳號在 find_members / find_customer_orders 會多拿到手機後 6 碼 phone_last6，只用來讓店長認人，不要寫進助理動態或轉給別人）。" +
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
      // 記下是哪個 App 連上來的（AI 辦公室顯示用），失敗不影響連線
      const clientInfo = msg.params?.clientInfo;
      if (clientInfo && typeof clientInfo === "object") {
        await rpc("mcp_note_client", { p_token: token, p_client: clientInfo }).catch(() => null);
      }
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
      const res = await callTool(msg, token);
      return await withTeamUpdates(res, token, String(msg.params?.name ?? ""));
    }
    default:
      return json(rpcError(msg.id, -32601, `Method not found: ${method}`));
  }
}

async function callTool(msg: RpcMsg, token: string): Promise<Response> {
    const name = String(msg.params?.name ?? "");
    if (!TOOL_NAMES.has(name)) return json(rpcError(msg.id, -32602, `Unknown tool: ${name}`));
    const rawArgs = (msg.params?.arguments ?? {}) as Record<string, unknown>;
    // 只查詢的工具：模型多帶的欄位（例如 limit）直接忽略、回應裡註明，不要整個擋掉；
    // 會寫入的工具一律嚴格（多一個不認得的欄位就擋）。
    const known = (TOOL_SCHEMA.get(name)!.properties ?? {}) as Record<string, unknown>;
    const ignored = WRITE_TOOL_NAMES.has(name) || typeof rawArgs !== "object" || Array.isArray(rawArgs)
      ? [] : Object.keys(rawArgs).filter((k) => !(k in known));
    const cleanArgs = ignored.length
      ? Object.fromEntries(Object.entries(rawArgs).filter(([k]) => !ignored.includes(k))) : rawArgs;
    // 第一道關：用工具自己的 inputSchema 檢查，不合格一行 SQL 都不跑（也就不會寫入）
    const args = coerceArgs(TOOL_SCHEMA.get(name)!, cleanArgs) as Record<string, unknown>;
    const problems = validateArgs(TOOL_SCHEMA.get(name)!, args);
    if (problems.length) {
      const ok = await rpc("mcp_check_token", { p_token: token });
      if (ok !== true) return unauthorized("憑證無效或已撤銷");
      await audit(token, name, rawArgs, "bad_arguments");
      return toolResult(msg.id, {
        error: "bad_arguments",
        message: "參數不對，這次沒有執行任何動作。照 details 改好再呼叫（欄位與格式看 tools/list 的 inputSchema）。",
        details: problems,
      });
    }
    if (name === "set_agent_profile") {
      const { name: agentName, model_url, model_base64, model_path: _ignored, ...look } =
        args as Record<string, unknown>;
      void _ignored; // model_path 只能由這裡存好檔案後給，不收助理自己帶的
      const wantUrl = typeof model_url === "string" ? model_url.trim() : undefined;
      const wantB64 = typeof model_base64 === "string" && model_base64.trim() ? model_base64 : undefined;
      if (wantUrl === "" && !wantB64) {
        (look as Record<string, unknown>).model_path = "";
      } else if (wantUrl || wantB64) {
        const gid = await rpc("mcp_grant_id", { p_token: token });
        if (typeof gid !== "number") return unauthorized("憑證無效或已撤銷");
        const saved = await storeAvatar({
          supabaseUrl: SUPABASE_URL, serviceKey: SERVICE_KEY, grantId: gid,
          url: wantUrl || undefined, base64: wantUrl ? undefined : wantB64,
        });
        if ("error" in saved) {
          await audit(token, name, { name: agentName, model_url: wantUrl ?? "(base64)" }, saved.error);
          return toolResult(msg.id, { ...saved, note: "模型沒有換，名字和外型也沒有更新；修好再呼叫一次。" });
        }
        (look as Record<string, unknown>).model_path = saved.path;
      }
      const r = await rpc("mcp_set_agent_profile", {
        p_token: token, p_name: typeof agentName === "string" ? agentName : null, p_look: look,
      }) as Record<string, unknown>;
      if (r && r.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      return json(rpcResult(msg.id, {
        content: [{ type: "text", text: JSON.stringify(r) }],
        structuredContent: r ?? {},
        isError: !!r && typeof r.error === "string",
      }));
    }
    if (name === "get_guide") {
      // 手冊不碰資料，但一樣要有效憑證才給（跟其他工具一致）
      const ok = await rpc("mcp_check_token", { p_token: token });
      if (ok !== true) return unauthorized("憑證無效或已撤銷");
      const g = getGuide(args.topic);
      const text = typeof g.guide === "string"
        ? g.guide + (g.topics ? "\n\n目錄（topic）：" + JSON.stringify(g.topics) : "")
        : JSON.stringify(g);
      return json(rpcResult(msg.id, {
        content: [{ type: "text", text }],
        structuredContent: g,
        isError: typeof g.error === "string",
      }));
    }
    if (name === "list_team_activity" || name === "post_team_message") {
      const r = (name === "list_team_activity"
        ? await rpc("mcp_team_feed", { p_token: token, p_since_id: args.since_id ?? null })
        : await rpc("mcp_post_team_message", {
          p_token: token, p_text: args.text, p_to_store: args.to_store ?? null, p_to_agent: args.to_agent ?? null,
        })) as Record<string, unknown>;
      if (r && r.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      // 留言：推手機通知（指定 → 收件人；公告 → 同店與總倉，20261213000900）；推不出去不影響留言
      if (name === "post_team_message" && r?.ok === true && typeof r.id === "number") {
        const { sent: pushed } = await pushStaff("_mcp_push_targets", { p_msg_id: r.id });
        if (pushed > 0) r.note = `${r.note ?? ""}已經推手機通知給 ${pushed} 台裝置。`;
      }
      return toolResult(msg.id, r ?? {});
    }
    if (name === "list_suggestions" || name === "decide_suggestion") {
      const r = (name === "list_suggestions"
        ? await rpc("mcp_list_suggestions", { p_token: token, p_store_id: args.store_id ?? null })
        : await rpc("mcp_decide_suggestion", {
          p_token: token, p_id: args.id, p_accept: args.accept === true,
          // 略過不需要預覽；說好沒帶 confirm 就只預覽
          p_confirm: args.accept !== true || args.confirm === true,
        })) as Record<string, unknown>;
      if (r && r.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      return toolResult(msg.id, r ?? {});
    }
    if (name === "list_lapsed_members") {
      const r = await rpc("mcp_list_lapsed_members", {
        p_token: token, p_store_id: args.store_id ?? null, p_days: args.days,
      }) as Record<string, unknown>;
      if (r && r.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      return toolResult(msg.id, r ?? {});
    }
    const reqKey = WRITE_TOOL_NAMES.has(name) ? await requestKey(args) : null;
    if (name === "notify_pickup" || name === "send_line_message") {
      const r = await sendLine(token, name, args, reqKey!);
      if (r && r.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      return toolResult(msg.id, r);
    }
    if (name === "post_aid_surplus") {
      const r = await rpc("mcp_post_aid", {
        p_token: token, p_args: args, p_request_key: reqKey!.key, p_ttl_seconds: reqKey!.ttl,
        p_confirm: args.confirm === true,
      }) as Record<string, unknown>;
      if (r && r.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
      // 真的發出去（不是預覽、不是重送）→ 推手機通知給所有開了通知的人（20261213000900）
      const posted = Array.isArray(r?.posted) ? r.posted as unknown[] : [];
      const notify = Array.isArray(args.notify_stores) && args.notify_stores.length ? args.notify_stores as string[] : null;
      const note0 = typeof r?.note === "string" ? r.note : "";
      if (r?.preview && notify) {
        // 預覽先檢查店名，讓店長在同意前就知道會推給誰
        const c = await (await svc("rpc/_mcp_check_stores", { method: "POST", body: JSON.stringify({ p_token: token, p_names: notify }) })).json()
          .catch(() => null) as { labels?: string[]; unknown?: string[]; stores?: string[] } | null;
        if (c) {
          r.notify_to = c.labels ?? [];
          if (c.unknown?.length) {
            r.notify_unknown = c.unknown;
            r.notify_store_choices = c.stores ?? [];
            r.note = `${note0}notify_stores 裡這些店名找不到：${c.unknown.join("、")}，請從 notify_store_choices 改正再發。`;
          }
        }
      }
      if (args.confirm === true && !r?.error && !r?.preview && !r?.duplicate && posted.length) {
        const { sent: pushed, info } = await pushStaff("_mcp_push_aid", { p_token: token, p_posted: posted, p_stores: notify });
        const to = Array.isArray(info.to) && info.to.length ? `（${(info.to as string[]).join("、")}）` : "";
        r.note = `${note0}${pushed > 0 ? `已經推手機通知給 ${pushed} 台裝置${to}。` : `推手機通知：對象${to || "（所有人）"}目前沒有人開通知。`}` +
          (Array.isArray(info.unknown) && info.unknown.length ? `找不到的店名沒推：${(info.unknown as string[]).join("、")}。` : "");
      }
      return toolResult(msg.id, r);
    }
    const result0 = await rpc("mcp_call", { p_token: token, p_tool: name, p_args: args }) as
      Record<string, unknown> | null;
    const result = result0 && ignored.length && !result0.error
      ? { ...result0, ignored_fields: ignored, ignored_note: "這些欄位這支工具沒有，已忽略" } : result0;
    if (result && result.error === "invalid_token") return unauthorized("憑證無效或已撤銷");
    // mcp_call 對「看不到這家店」是提早回、沒寫紀錄 → 這裡補記（被拒也要查得到）
    if (result?.error === "store_not_allowed") await audit(token, name, args, "store_not_allowed");
    return toolResult(msg.id, result ?? {});
}

// 助理動態的「收到」：助理呼叫任何工具時，順便把其他助理的新消息（留言、發 LINE、發互助…）帶在回應裡
// （team_updates）。MCP 伺服器推不進對話，這是助理在對話中途收到別人消息的唯一方法。
const TEAM_SKIP = new Set(["list_team_activity", "get_guide"]);
async function withTeamUpdates(res: Response, token: string, tool: string): Promise<Response> {
  if (res.status !== 200 || TEAM_SKIP.has(tool)) return res;
  try {
    const body = await res.clone().json() as { result?: { content?: { type: string; text: string }[]; structuredContent?: Record<string, unknown> } };
    const r = body.result;
    if (!r?.structuredContent || !Array.isArray(r.content)) return res;
    const u = await rpc("mcp_team_unseen", { p_token: token }) as { items?: unknown[]; for_you?: unknown[] } | null;
    if (!u?.items?.length && !u?.for_you?.length) return res;
    const updates = {
      for_you: u.for_you ?? [],
      items: u.items ?? [],
      note: "for_you = 別的助理指定留給你（或你這家店）的話：這次回覆一開始一定要先整理告訴店長（誰、說了什麼），不能略過。" +
        "items = 助理動態上其他助理的新公告：跟店長正在做的事有關（例如別人剛發過同一批通知）就告訴他、不要重做；無關就不用提。",
    };
    r.structuredContent = { ...r.structuredContent, team_updates: updates };
    r.content = [...r.content, { type: "text", text: "📢 助理動態新消息：" + JSON.stringify(updates) }];
    return json(body);
  } catch {
    return res;
  }
}

function toolResult(id: RpcMsg["id"], r: Record<string, unknown>) {
  return json(rpcResult(id, {
    content: [{ type: "text", text: JSON.stringify(r) }],
    structuredContent: r,
    isError: typeof r.error === "string",
  }));
}

/** 被擋的呼叫也留紀錄（mcp_audit_log，ok = false）；記不成不影響回應 */
async function audit(token: string, tool: string, args: unknown, error: string, requestId?: string) {
  await rpc("mcp_audit_reject", {
    p_token: token, p_tool: tool, p_args: args ?? {}, p_error: error, p_request_id: requestId ?? null,
  }).catch(() => null);
}

/** 冪等鍵：有 request_id 用它（24 小時）；沒有就用參數雜湊（10 分鐘內同樣參數算重送） */
async function requestKey(args: Record<string, unknown>): Promise<{ key: string; ttl: number }> {
  if (typeof args.request_id === "string") return { key: `id:${args.request_id.toLowerCase()}`, ttl: RECEIPT_TTL_ID };
  return { key: `h:${(await sha256Hex(canonicalArgs(args))).slice(0, 40)}`, ttl: RECEIPT_TTL_HASH };
}

// ------------------------------------------------------- LINE 到貨通知 --
// 憑證選法照 admin-line-push 的 resolveOaToken：分店自己的 Messaging API 憑證 → 租戶 env token。
// （admin-line-push 那份是原版；改其中一份記得對照另一份。）
const LINE_PUSH_URL = "https://api.line.me/v2/bot/message/push";
const LINE_TOKEN_URL = "https://api.line.me/v2/oauth/accessToken";

// ------------------------------------------------------- 指定留言的手機推播 --
// 收件人與內容由 DB 決定（_mcp_push_targets 留言、_mcp_push_aid 互助；service role 才能叫）；這裡只負責送出。
// 404 / 410 = 那台裝置已經取消訂閱 → 刪掉。整段最多等 8 秒。
type PushSub = { id: number; endpoint: string; p256dh: string; auth: string };

async function pushStaff(fn: string, body: Record<string, unknown>): Promise<{ sent: number; info: Record<string, unknown> }> {
  if (!SERVICE_KEY || !VAPID_PUBLIC_KEY || !VAPID_PRIVATE_KEY) return { sent: 0, info: {} };
  try {
    const res = await svc(`rpc/${fn}`, { method: "POST", body: JSON.stringify(body) });
    if (!res.ok) return { sent: 0, info: {} };
    const t = await res.json() as {
      title?: string; body?: string; tag?: string; path?: string; to?: string[]; unknown?: string[]; subs?: PushSub[];
    };
    const info = { to: t.to, unknown: t.unknown };
    const r = await sendPushes(t.subs ?? [], { title: t.title, body: t.body, tag: t.tag, path: t.path });
    return { sent: r.sent, info };
  } catch (e) {
    console.error("push failed", e);
    return { sent: 0, info: {} };
  }
}

/** 送出；404 / 410（裝置已取消訂閱）刪掉那筆。最多等 8 秒。其他錯誤記 log、回傳狀態碼。 */
async function sendPushes(subs: PushSub[], msg: Record<string, unknown>): Promise<{ sent: number; failed: string[] }> {
  if (!subs.length || !VAPID_PUBLIC_KEY || !VAPID_PRIVATE_KEY) return { sent: 0, failed: [] };
  const { default: webpush } = await import("https://esm.sh/web-push@3.6.7");
  webpush.setVapidDetails("mailto:admin@new-erp.com", VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);
  const payload = JSON.stringify(msg);
  const gone: number[] = [];
  const failed: string[] = [];
  const okIds: number[] = [];
  let sent = 0;
  const all = Promise.allSettled(subs.map(async (s) => {
    try {
      await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 86400 });
      sent++;
      okIds.push(s.id);
    } catch (e) {
      const err = e as { statusCode?: number; body?: string; message?: string };
      if (err.statusCode === 404 || err.statusCode === 410) gone.push(s.id);
      failed.push(`${err.statusCode ?? "?"} ${(err.body ?? err.message ?? "").slice(0, 120)}`);
      console.error("push send failed", new URL(s.endpoint).host, err.statusCode, (err.body ?? err.message ?? "").slice(0, 200));
    }
  }));
  await Promise.race([all, new Promise((r) => setTimeout(r, 8000))]);
  if (gone.length) await svc(`staff_push_subscriptions?id=in.(${gone.join(",")})`, { method: "DELETE" });
  // 後台「已開通知」名單顯示最後一次推成功的時間（20261213001100）
  if (okIds.length) {
    await svc(`staff_push_subscriptions?id=in.(${okIds.join(",")})`, {
      method: "PATCH", body: JSON.stringify({ last_ok_at: new Date().toISOString() }),
    }).catch(() => null);
  }
  return { sent, failed };
}

// 後台「送測試通知」：用登入的憑證（不是 MCP 憑證），只推給自己的裝置（帶 endpoint 就只推那一台）。
async function handlePushTest(req: Request): Promise<Response> {
  const auth = req.headers.get("authorization") ?? "";
  if (!/^Bearer\s+\S+/i.test(auth)) return json({ error: "missing authorization" }, 401);
  const u = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: ANON_KEY, Authorization: auth } });
  if (!u.ok) return json({ error: "invalid token" }, 401);
  const user = await u.json() as { id?: string };
  if (!user.id || !/^[0-9a-f-]{36}$/.test(user.id)) return json({ error: "invalid token" }, 401);
  if (!SERVICE_KEY || !VAPID_PUBLIC_KEY || !VAPID_PRIVATE_KEY) return json({ error: "伺服器沒有設定推播" }, 503);
  const body = await req.json().catch(() => ({})) as { endpoint?: unknown };
  let q = `staff_push_subscriptions?select=id,endpoint,p256dh,auth&user_id=eq.${user.id}`;
  if (typeof body.endpoint === "string" && body.endpoint) q += `&endpoint=eq.${encodeURIComponent(body.endpoint)}`;
  const subs = (await (await svc(q)).json()) as PushSub[];
  if (!Array.isArray(subs) || !subs.length) return json({ error: "這台裝置還沒開啟通知" }, 400);
  const r = await sendPushes(subs, {
    title: "🔔 測試通知", body: "收到這則就代表手機通知正常。", tag: "push-test", path: "ai-office/",
  });
  return json({ ok: r.sent > 0, sent: r.sent, failed: r.failed });
}

async function svc(path: string, init: RequestInit = {}): Promise<Response> {
  return await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, "Content-Type": "application/json",
      ...(init.headers ?? {}),
    },
  });
}

async function resolveOaToken(tenantId: string, storeId: number): Promise<{ token: string } | { error: string }> {
  const res = await svc(
    `store_line_oa_credentials?select=channel_id,channel_secret,access_token,access_token_expires_at` +
      `&tenant_id=eq.${encodeURIComponent(tenantId)}&store_id=eq.${storeId}`,
  );
  const rows = res.ok ? await res.json() as Record<string, string | null>[] : [];
  const cred = rows[0];
  if (cred) {
    const exp = cred.access_token_expires_at ? Date.parse(cred.access_token_expires_at) : 0;
    if (cred.access_token && exp > Date.now() + 5 * 60_000) return { token: cred.access_token };
    const t = await fetch(LINE_TOKEN_URL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "client_credentials", client_id: cred.channel_id ?? "", client_secret: cred.channel_secret ?? "",
      }),
    });
    if (!t.ok) return { error: "這家店的 LINE 官方帳號憑證換不到 token，請到後台「分店」重新設定" };
    const tok = await t.json();
    await svc(`store_line_oa_credentials?store_id=eq.${storeId}`, {
      method: "PATCH",
      body: JSON.stringify({
        access_token: tok.access_token,
        access_token_expires_at: new Date(Date.now() + (tok.expires_in ?? 0) * 1000).toISOString(),
      }),
    }).catch(() => undefined);
    return { token: tok.access_token };
  }
  const envToken = Deno.env.get("LINE_MESSAGING_CHANNEL_ACCESS_TOKEN");
  if (envToken) return { token: envToken };
  return { error: "這家店還沒設定 LINE 推播憑證（後台「分店」→ LINE 推播憑證）" };
}

type LineTarget = {
  target: string; order_id: number | null; member_id: number; customer: string | null; line_name: string | null; text: string;
};

// 客人的 LINE user ID 不經過 DB 函式回傳（20261212000060：MCP 不給客人個資），在這裡用 service role 查。
async function followerLineIds(tenantId: string, storeId: number, memberIds: number[]): Promise<Map<number, string>> {
  const out = new Map<number, string>();
  if (!memberIds.length) return out;
  const res = await svc(
    `store_line_followers?select=member_id,line_user_id&tenant_id=eq.${encodeURIComponent(tenantId)}` +
      `&store_id=eq.${storeId}&followed=is.true&member_id=in.(${memberIds.join(",")})`,
  );
  if (!res.ok) return out;
  for (const r of await res.json() as { member_id: number; line_user_id: string }[]) out.set(r.member_id, r.line_user_id);
  return out;
}

// kind=pickup：到貨通知；kind=message：任意訊息。一次只用一家店（store_id）自己的官方帳號，
// 收件人限該店官方帳號的好友 —— 規則都在 mcp_line_targets，這裡只負責「預覽 / 店長同意後真的發」。
async function sendLine(
  token: string, tool: "notify_pickup" | "send_line_message", args: Record<string, unknown>,
  req: { key: string; ttl: number },
): Promise<Record<string, unknown>> {
  const kind = tool === "notify_pickup" ? "pickup" : "message";
  const strs = (v: unknown) => Array.isArray(v) ? (v as unknown[]).map(String) : null;
  const prep = await rpc("mcp_line_targets", {
    p_token: token,
    p_store_id: typeof args.store_id === "number" ? args.store_id : null,
    p_kind: kind,
    p_order_nos: strs(args.order_nos),
    p_member_nos: strs(args.member_nos),
    p_message: typeof args.message === "string" ? args.message : null,
  }) as Record<string, unknown>;
  if (prep?.error) {
    if (prep.error !== "invalid_token") await audit(token, tool, args, String(prep.error), args.request_id as string);
    return prep;
  }

  const storeId = Number(prep.store_id);
  const targets = (prep.targets ?? []) as LineTarget[];
  const skipped = (prep.skipped ?? []) as unknown[];

  if (args.confirm !== true) {
    return {
      preview: true,
      from: `${prep.store} 的 LINE 官方帳號`,
      will_send: targets.map((t) => ({ target: t.target, customer: t.customer, line_name: t.line_name, text: t.text })),
      skipped,
      note: targets.length
        ? "還沒發。把 will_send 的對象（特別是 line_name：實際會收到的 LINE 名字）與內容給店長看，店長確認是對的人、明確同意後，用同樣的參數加 confirm: true 再呼叫一次。"
        : "沒有可以發的對象。",
    };
  }
  if (!targets.length) return { sent: 0, failed: [], skipped };
  if (!SERVICE_KEY) return { error: "not_configured", message: "伺服器沒有設定好，暫時不能發 LINE。" };

  // 第三道關：同一件事只發一次。先佔位；已經發過就回上次的結果
  const claim = await rpc("mcp_receipt_claim", {
    p_token: token, p_tool: tool, p_key: req.key, p_ttl_seconds: req.ttl, p_stale_seconds: 120,
  }) as Record<string, unknown>;
  if (claim?.error) return claim;
  if (claim.claimed !== true) {
    if (claim.in_progress) {
      return { error: "in_progress", message: "同一則訊息正在發送中，這次沒有重發。等一下用 get_guide topic: errors 的說明再確認結果。" };
    }
    return {
      ...((claim.result ?? {}) as Record<string, unknown>),
      duplicate: true,
      note: "這個 request_id（或同樣的內容 10 分鐘內）已經發過了，這次沒有重發。要再發一次請用新的 request_id。",
    };
  }
  const result = await pushLine(token, kind, prep, targets, skipped, storeId,
    `${claim.grant_id}|${tool}|${req.key}|${claim.generation}`);
  await rpc("mcp_receipt_finish", { p_token: token, p_tool: tool, p_key: req.key, p_result: result }).catch(() => null);
  return result;
}

async function pushLine(
  token: string, kind: "pickup" | "message", prep: Record<string, unknown>, targets: LineTarget[],
  skipped: unknown[], storeId: number, retrySeed: string,
): Promise<Record<string, unknown>> {
  const oa = await resolveOaToken(String(prep.tenant_id), storeId);
  const lineIds = await followerLineIds(String(prep.tenant_id), storeId, targets.map((t) => t.member_id));
  const results: Record<string, unknown>[] = [];
  const failed: { target: string; reason: string }[] = [];
  for (const t of targets) {
    let ok = false;
    let err: string | null = null;
    const to = lineIds.get(t.member_id);
    if ("error" in oa) {
      err = oa.error;
    } else if (!to) {
      err = "客人沒有加這家店的 LINE 官方帳號好友";
    } else {
      // X-Line-Retry-Key：同一件事、同一位客人永遠是同一把 → 重試時 LINE 回 409、不會再送一次
      const resp = await fetch(LINE_PUSH_URL, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${oa.token}`, "Content-Type": "application/json",
          "X-Line-Retry-Key": await uuidFrom(`${retrySeed}|${t.member_id}|${t.order_id ?? ""}`),
        },
        body: JSON.stringify({ to, messages: [{ type: "text", text: t.text }] }),
      });
      ok = resp.ok || resp.status === 409; // 409 = 這把 Retry-Key 已經送過了
      if (!ok) {
        const detail = await resp.text();
        err = resp.status === 400
          ? "客人可能已封鎖官方帳號"
          : resp.status === 429 ? "這個月的 LINE 推播額度用完了" : `LINE 回應 ${resp.status}：${detail.slice(0, 200)}`;
      }
    }
    if (!ok) failed.push({ target: t.target, reason: err ?? "發送失敗" });
    results.push({
      order_id: t.order_id, member_id: t.member_id, text: t.text, ok, error: err,
    });
  }
  const rec = await rpc("mcp_line_record", {
    p_token: token, p_store_id: storeId, p_kind: kind, p_results: results,
  }) as Record<string, unknown>;
  return { from: `${prep.store} 的 LINE 官方帳號`, sent: rec?.sent ?? 0, failed, skipped };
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
    if (path === "/push-test" && req.method === "POST") return await handlePushTest(req);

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
