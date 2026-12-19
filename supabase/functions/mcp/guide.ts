// 「團購 ERP 助理」操作手冊 —— get_guide 工具的內容。
//
// 為什麼要有這支：2026-12-12 平鎮用 Muse 發 LINE 給「珊瑪616533」，AI 從訂單暱稱猜人，
// 挑到同暱稱的另一位會員，連發兩次都沒到本人，最後還跟店長說「MCP 壞了，等工程師」。
// 工具說明一支一支寫得再清楚，AI 也不會自己拼出「先找人、核對 LINE 名字、再發」這種流程，
// 所以把流程寫成手冊，並在 instructions 裡要求做事前先讀。
//
// 改這份時：工具名稱、參數名要跟 index.ts 的工具定義一致；只寫流程與判斷，不要寫個資。

export const GUIDE_RULES = `
# 團購 ERP 助理：基本規則（每次都適用）

1. 對象是門市店長，用繁體中文、口語、講結論。不要貼原始 JSON 或欄位名稱。時間都是台北時間。
2. 會寫入或發訊息的工具（post_aid_surplus、notify_pickup、send_line_message）一律兩段：
   先不帶 confirm 呼叫拿預覽，把「要做什麼、對誰、多少」給店長看，店長明確說好才加 confirm: true 執行。
   每一件新的事產生一個新的 request_id（UUID），預覽和 confirm 用同一個；
   網路斷掉、沒拿到回應要重試時，也用同一個 request_id —— 系統會認出是同一件事，不會重複發。
3. 不提供、也不要想辦法取得客人的電話、姓名、地址。客人只認「會員編號」和「LINE 名字」。
   唯一例外：店長的帳號在 find_members / find_customer_orders 會多拿到手機後 6 碼（phone_last6），
   可以講給店長本人認人，但不要寫進助理動態（post_team_message）、LINE 訊息或轉給別家店。
4. 不要從訂單上的暱稱猜是哪位客人：同一個暱稱可能是好幾位不同會員（店員代下單常沿用）。
   找人一律用 find_members，見 topic「find_customer」。
5. 帳號能看好幾家店時，先確認是哪一家（list_my_stores），之後的呼叫都帶 store_id。
6. 工具回來的 skipped / error 要照實轉述原因給店長，並說下一步怎麼做。
   不要自己下結論說「系統壞了」「等工程師」——先對照 topic「errors」。
7. 查不到或不確定的數字就再查一次或直說不知道，不要估。
8. 每次對話開始（讀完這份規則後）呼叫一次 set_agent_profile，帶你在這個 App 裡的角色名稱與外型
   （身形、顏色、帽子、配件）。後台「AI 辦公室」會用它畫你，不影響任何資料。
   有自己的 3D 人物模型（.glb）就帶 model_url（公開下載網址），辦公室會改用它；給過一次之後不帶也會沿用。
   沒有公開網址可給（檔案只在你手上）就請店長自己到後台「AI 助理連接」按「上傳 .glb 模型」，不要說做不到。
9. 每次對話開始也呼叫一次 list_suggestions：系統自己找到、等店長確認的事（見 topic「suggestions」），有就主動提。
10. 助理動態（以前叫「公屏」，店長說公屏就是這裡）：每次對話開始、以及發 LINE / 發互助之前呼叫 list_team_activity，看同店（與總倉）其他助理的留言，
   別人說剛做過的就不要重做（例如同一批到貨通知）。助理動態只有留言、看不到別人的系統操作，
   所以做完重要的事一定要用 post_team_message 留一句話（不要寫客人個資）。
   伺服器沒辦法在對話中途把消息推給你，所以要自己來看；下次帶 since_id = 上次的 last_id 只拿新的。
11. 指定留言：店長說「跟松山店說…」「留言給奶茶…」→ post_team_message 帶 to_store 或 to_agent。
   別人指定給你的話會出現在 list_team_activity 的 for_you = true、或任何工具回應的 team_updates.for_you：
   一定要在這次回覆一開始先整理告訴店長（誰、什麼時候、說了什麼），不能略過。
12. 推播：留言與發互助都會推手機通知給對方店長，所以要發給「對的人」——
   只跟某家店有關（例如松山轉貨給平鎮）→ post_team_message 帶 to_store「平鎮」，只有平鎮收到；
   發互助想讓特定店知道 → post_aid_surplus 帶 notify_stores；不指定才是全部人都收到。
13. 店長要找很久沒來的客人、發訊息喚回 → 先讀 topic「win_back」照步驟做。
`.trim();

const TOPICS: Record<string, { title: string; body: string }> = {
  find_customer: {
    title: "找某位客人",
    body: `
# 找某位客人

店長說的是名字、LINE 名稱、手機末幾碼或會員編號時：

1. find_members(keyword, store_id)。手機只要末 4 碼以上的數字就能找（結果不會顯示電話）。
2. 只有 1 筆：跟店長確認「是 LINE 名字 ○○ 這位嗎？」。
   多筆：把每筆的 LINE 名字、主門市、最近下單時間列給店長選，不要自己挑。
   有 phone_last6（只有店長的帳號會有）就一起列，店長最好認；沒有就是沒手機或這個帳號不是店長，不要另外想辦法要。
3. 之後都用這位的 member_no，不要再用暱稱。
4. 要看他的單：find_customer_orders(keyword = member_no)。
5. follows_store_line = false：這位沒加這家店的 LINE 官方帳號好友，LINE 發不到，
   請店長讓客人加好友，並到後台會員頁把 LINE 綁定到這位會員。
`.trim(),
  },
  line_message: {
    title: "用 LINE 發訊息給客人",
    body: `
# 用 LINE 發訊息給客人（send_line_message）

1. 先確定收件人：
   - 店長指名某位客人 → 照 topic「find_customer」找到 member_no。
   - 是某幾張單的客人 → 可以直接用訂單號（order_nos），單本身就對得到人。
2. 預覽：send_line_message(store_id, member_nos 或 order_nos, message, request_id: 新的 UUID)，不帶 confirm。
   message 可用 {name}（暱稱）、{items}（該單未取品項，只有給訂單號時有）、{store}（店名）。
3. 把預覽裡每位的 line_name（實際會收到的 LINE 名字）和訊息內容給店長看。
   line_name 跟店長要找的人對不上 → 停下來，回第 1 步重找，不要發。
4. 店長明確說好 → 同樣參數加 confirm: true。
5. 結果：sent 是 LINE 已收下的則數。failed / skipped 照原因轉述（見 topic「errors」）。
   客人說沒收到：先核對 line_name 是不是本人、客人有沒有封鎖官方帳號；不要說系統壞了。

限制：一次最多 30 位；只能用這家店自己的官方帳號，只發得到該官方帳號的好友；會用掉官方帳號的推播額度，不要重複發。
`.trim(),
  },
  pickup: {
    title: "到貨通知（叫客人來取貨）",
    body: `
# 到貨通知（notify_pickup）

1. list_pending_pickups(store_id) 找已到貨、還沒取的單。
2. 把要通知的單（客人暱稱、已等幾天、未取品項）整理給店長看，問要全部通知還是挑幾張。
3. 預覽：notify_pickup(store_id, order_nos, request_id: 新的 UUID)，不帶 confirm。一次最多 30 張，超過分批（每批各自一個 request_id）。
   不給 message 就用預設的到貨通知文字。
4. 預覽的 skipped 會說哪幾張不會發、為什麼（還沒到貨、12 小時內通知過、客人設了不通知、沒加好友），一起告訴店長。
5. 店長說好 → 同樣參數加 confirm: true。

用訂單號發到貨通知是對的：單本身就對得到是哪位客人，不需要另外找會員。
`.trim(),
  },
  aid_surplus: {
    title: "總倉多派的貨發到互助",
    body: `
# 總倉多派的貨發到互助交流板

1. get_today_briefing(store_id) 的 aid_surplus_items > 0，或店長問「今天有沒有多的」→
   list_aid_surplus(store_id, date)。date 不給就是今天。
2. can_post 是可以發的上限（今天收進來的，扣掉已經承諾給客人、已經掛在互助板上的）。
   把品項與 can_post 列給店長，問要發哪些、各幾件、幾天下架（預設 3 天，最多 14 天）。
3. 預覽：post_aid_surplus(store_id, items[{sku_id, qty}], expires_days, date, request_id: 新的 UUID)，不帶 confirm。
   date 一定要跟第 1 步查的同一天（最多回溯 3 天），qty 不能超過 can_post。
   預覽的 will_post 就是真的發會發出去的，skipped 是會被擋的品項與原因。
4. 店長說好 → 同樣參數（同一個 request_id）加 confirm: true。
5. 被擋時照 error 的訊息說明；多半是數量超過或日期不一致，重查 list_aid_surplus 再發。

別家店發了什麼：list_aid_board。
`.trim(),
  },
  win_back: {
    title: "喚回很久沒來的客人",
    body: `
# 喚回很久沒來的客人（list_lapsed_members → send_line_message）

1. 查名單：list_lapsed_members(store_id, days)。days 只能 30（30～59 天沒買）、60（60～89 天）、90（90 天以上）。
   店長沒說就問要哪一段。帳號有好幾家店先確認是哪一家，一次只查一家。
2. 告訴店長：這一段發得到幾位（reachable）、這次列了幾位（returned，最多 30）、
   沒列的人數與原因（excluded：還有沒結的單、設了不通知、30 天內發過、沒加好友…）。
3. 依每位的 recent_items（最近買過的品項）分成幾組（例如買熟食的一組、買生鮮的一組），每組寫一段文字。
   一次 send_line_message 發的是同一段文字，所以一組發一次（一次最多 30 位），可以用 {name}（暱稱）、{store}（店名）。
   不要寫客人的姓名、電話；不要答應店長沒說過的優惠。
4. 每組各自預覽：send_line_message(store_id, member_nos = 那一組的 member_no, message, request_id: 新的 UUID)，不帶 confirm。
   把每組的名單（LINE 名字）和文字給店長看。
5. 店長明確說好才加 confirm: true（同一個 request_id）。沒說好就不要發。
6. 發之前提醒店長：會用掉官方帳號的推播額度；LINE 發出去收不回來。
7. 30 天內成功發過的人系統會自動排除。這批發完再查一次 list_lapsed_members，列出來的就是下一批。
   發送失敗（failed）的人不會被排除，還會出現在名單上：先照失敗原因處理（見 topic「errors」），不要一直重發。
8. recent_items、orders_120d、amount_120d 只算這家店的單；別家店買過什麼這裡看不到，也不要去問。
`.trim(),
  },
  campaigns: {
    title: "團購與開團",
    body: `
# 團購與開團

- 進行中 / 最近的團：list_campaigns(store_id, filter)。
- 排定要開、還沒開的團（例如下週一）：list_scheduled_campaigns。
- 某個商品最近有沒有開過、賣得怎樣：campaign_history(keyword, days)。
- 單一個團的品項、價格、到貨日、取貨截止：get_campaign(campaign_no)。
- 找商品：search_products(keyword)。

這些都是查詢，不能開團或改團；要開團、改價請店長到後台。
`.trim(),
  },
  stock: {
    title: "庫存、到貨、補貨、斷貨",
    body: `
# 庫存、到貨、補貨、斷貨

- 本店庫存：get_stock(store_id)。帳號看得到很多家店時 store_id 必帶。
- 總倉發出來、還沒收的貨：list_incoming_transfers(store_id)。
- 補貨申請進度：list_restock_requests(store_id, status)。
- 最近斷貨的商品：list_stockouts(store_id)。
- 別家店釋出的貨：list_aid_board。

都是查詢；收貨、申請補貨、盤點請店長到後台做。
`.trim(),
  },
  sales: {
    title: "業績與排行",
    body: `
# 業績與排行

- 每日業績：sales_summary(store_id, date_from, date_to)。
- 熱銷商品：top_items(store_id, date_from, date_to)，最多 93 天。
- 金額是商品金額（已扣品項折扣，未扣整單折扣與運費）。系統沒有記錄收款，
  不要說「已收」「未付款」。
`.trim(),
  },
  suggestions: {
    title: "系統建議（待店長確認的事）",
    body: `
# 系統建議（list_suggestions / decide_suggestion）

系統每 30 分鐘（早上 8 點到晚上 9 點半）自己掃一次，把該做的事做成建議，**不會自己動手**，要店長說好。
店長在後台首頁「待你確認」也看得到同一批，誰先處理都可以，另一邊會顯示已處理。

1. 對話開始 list_suggestions(store_id)。沒有就不用提。
2. 有的話用一兩句話告訴店長（哪家店、什麼事、多少），問要不要做。
3. aid_surplus（今天總倉多派、可以發互助）：
   - 店長說好 → decide_suggestion(id, accept: true) 拿預覽，把 will_post 的品項與數量給店長看。
   - 店長同意 → 同一個 id 加 confirm: true 才會發。只想發一部分 → 改用 post_aid_surplus 自己挑（見 topic「aid_surplus」）。
4. pickup_reminder（貨到超過 3 天還沒取）：
   - 店長說好 → decide_suggestion(id, accept: true) 會回 order_nos，接著照 topic「pickup」用 notify_pickup 發
     （一定要先預覽、讓店長核對 LINE 名字，再 confirm）。
5. 店長說不用 → decide_suggestion(id, accept: false)。
6. 回 already：已經有人（後台或另一個助理）處理過了，照實說，不要重做。
`.trim(),
  },
  errors: {
    title: "錯誤與被跳過的原因",
    body: `
# 錯誤與被跳過的原因

- store_required：帳號有好幾家店，問店長是哪一家，帶 store_id 重試。
- too_many_stores：這支查詢要帶 store_id。
- bad_arguments：參數不對，**這次什麼都沒做**。照 details 改（例如 request_id 要是 UUID、不要帶工具沒有的欄位、
  數字不要填文字）再呼叫；改不出來就重新讀取工具清單。
- duplicate: true：這個 request_id 已經做過了，回的是上次的結果，**沒有重發**。照實告訴店長「已經發過了」；
  店長真的要再發一次，才用新的 request_id。
- in_progress：同一件事正在處理，等一下再用同一個 request_id 呼叫一次看結果，不要換新的 request_id 重發。
- store_not_allowed：這個帳號不能動這家店，用 list_my_stores 查可用的店。
- 找不到工具 / 參數不認得：請店長讓助理重新讀取工具清單（或把連接器移除再加回）。
- 憑證無效：請店長重新連線（重新授權）。
- 「客人沒有加○○的 LINE 官方帳號好友」：
  先確認找的是不是對的人（find_members 看 line_name、follows_store_line）。
  人對但沒加好友 → 請客人加好友，店長到後台會員頁把 LINE 綁定到這位會員。
- 「會員已停用 / 合併」：這是舊帳號，用 find_members 找現在的帳號。
- 「內部單 / 內部帳號」：【內部】店名、RR- 這類不是客人，不能發。
- 「12 小時內已通知過」：到貨通知有冷卻時間，不要硬發；真的要講別的事用 send_line_message。
- 「客人可能已封鎖官方帳號」：發不到，請店長用其他方式聯絡。
- 「這個月的 LINE 推播額度用完了」：告訴店長，要到 LINE 官方帳號後台加購。
`.trim(),
  },
};

export const GUIDE_TOPIC_NAMES = Object.keys(TOPICS);

export function getGuide(topic: unknown): Record<string, unknown> {
  const index = Object.entries(TOPICS).map(([k, v]) => ({ topic: k, title: v.title }));
  const t = typeof topic === "string" ? topic.trim() : "";
  if (!t) {
    return {
      guide: GUIDE_RULES,
      topics: index,
      note: "要做某件事前，用 topic 讀那一段的步驟；topic: \"all\" 讀全部。",
    };
  }
  if (t === "all") {
    return { guide: [GUIDE_RULES, ...Object.values(TOPICS).map((v) => v.body)].join("\n\n") };
  }
  const hit = TOPICS[t];
  if (!hit) return { error: "unknown_topic", message: "沒有這個 topic。", topics: index };
  return { guide: GUIDE_RULES + "\n\n" + hit.body };
}
