// LINE 記事本「社群設定」勾選批次刪除：哪些列還在用、勾母社群要帶哪些子群、刪除順序、確認視窗措辭。
//
// 刪除本身沿用每一列那顆「刪除」（rpc_line_note_community_delete @ 20260909100000）：
// 真的刪掉社群列＋記一筆「這個群組不要」，之後同步不會再長回來。外鍵連帶：
//   貼文紀錄 line_note_posts → 留言加單紀錄 line_note_comments（CASCADE）、
//   廠商群組讀進來的 line_note_market_posts、記事本影片清單 line_note_videos（CASCADE）、
//   子群的 share_from_community_id（SET NULL ⇒ 子群變成獨立社群）。
// 不打 LINE ⇒ LINE 上的貼文還在；customer_orders 不指回留言 ⇒ 已加出來的訂單不動。
//
// 「停用」不等於「沒在用」，判斷要看四件事：
//   - 監聽：listen_enabled（畫面上「監聽」欄只看這個）。
//   - 開團自動發文：auto_post_on_open。開團自動發文只看它、不看監聽
//     （_line_note_on_campaign_open @ 20260929000000）⇒ 可能顯示「停用」卻每次開團都在發。
//   - 子群身上的 auto_post_on_open 意思是「母社群發文後自動分享」
//     （_line_note_fanout_sub_shares @ 20260925070000 只看這個）。
//   - 社群選品「廠商來源 → LINE 群組」用的是同一列的 crawl_enabled
//     （rpc_line_note_set_crawl / _line_note_enqueue_crawls @ 20261101000040）。
// 另外母社群被刪的那一瞬間，子群會變成獨立社群；自動分享開著的話下次開團就自己發文了
// ⇒ 勾母社群要連子群一起刪，而且子群一定排在母社群前面。
//
// ⓘ 一個 import 都沒有：純計算＋措辭，`node --test` 直接吃 .ts 就驗得到（同 forceStockout.ts）。

/** 只列這裡用得到的欄位；頁面上的 Community 型別可以直接傳進來 */
export type BulkCommunity = {
  id: number;
  home_id: string;
  home_name: string | null;
  listen_enabled: boolean;
  auto_post_on_open: boolean;
  crawl_enabled?: boolean | null;
  share_from_community_id: number | null;
};

export const IN_USE_LISTEN = "監聽中";
export const IN_USE_AUTO_POST = "開團會自動發文";
export const IN_USE_AUTO_SHARE = "子群自動分享中";
export const IN_USE_CRAWL = "社群選品・廠商來源在讀";
export const inUseSubsLabel = (n: number) => `有 ${n} 個子群跟著`;

/** 沒在用的超過這麼多個，確認視窗只列前幾個 */
export const CONFIRM_LIST_LIMIT = 10;

export const communityName = (c: BulkCommunity) => c.home_name || c.home_id;
export const isSubCommunity = (c: BulkCommunity) => c.share_from_community_id != null;

/** 直接跟著這個社群分享的子群 */
export function subsOf(id: number, all: readonly BulkCommunity[]): BulkCommunity[] {
  return all.filter((x) => x.share_from_community_id === id);
}

/** 這一列「還在用」的理由；空陣列＝沒在用（全選只勾這種） */
export function inUseReasons(c: BulkCommunity, all: readonly BulkCommunity[]): string[] {
  const reasons: string[] = [];
  const sub = isSubCommunity(c);
  if (!sub && c.listen_enabled) reasons.push(IN_USE_LISTEN);
  if (!sub && c.auto_post_on_open) reasons.push(IN_USE_AUTO_POST);
  if (sub && c.auto_post_on_open) reasons.push(IN_USE_AUTO_SHARE);
  if (c.crawl_enabled) reasons.push(IN_USE_CRAWL);
  const n = subsOf(c.id, all).length;
  if (n > 0) reasons.push(inUseSubsLabel(n));
  return reasons;
}

/** 表頭「全選」要勾的：沒有任何還在用理由的列 */
export function selectAllIds(all: readonly BulkCommunity[]): number[] {
  return all.filter((c) => inUseReasons(c, all).length === 0).map((c) => c.id);
}

/**
 * 補上被勾母社群底下的子群（子群的子群也一路補，資料庫目前不讓掛兩層，但不靠這個假設）。
 * ids：要刪的全部（勾的在前、補進來的在後，清單裡已經沒有的 id 丟掉）；
 * added：是因為母社群才被帶進來的子群。
 */
export function expandWithSubs(selectedIds: Iterable<number>, all: readonly BulkCommunity[]): { ids: number[]; added: number[] } {
  const known = new Set(all.map((c) => c.id));
  const ids: number[] = [];
  const seen = new Set<number>();
  for (const id of selectedIds) {
    if (!known.has(id) || seen.has(id)) continue;
    seen.add(id);
    ids.push(id);
  }
  const added: number[] = [];
  for (let i = 0; i < ids.length; i++) {
    for (const s of subsOf(ids[i], all)) {
      if (seen.has(s.id)) continue;
      seen.add(s.id);
      ids.push(s.id);
      added.push(s.id);
    }
  }
  return { ids, added };
}

/**
 * 刪除順序：子群全部排在母社群前面（掛得越深越先刪），同一層維持傳進來的順序。
 * 反過來的話，母社群先刪的那一瞬間子群會變成獨立社群，剛好有團開就會自己發文。
 */
export function deleteOrder(ids: Iterable<number>, all: readonly BulkCommunity[]): number[] {
  const byId = new Map(all.map((c) => [c.id, c]));
  const depth = (id: number) => {
    let d = 0;
    const seen = new Set<number>([id]);
    let p = byId.get(id)?.share_from_community_id ?? null;
    while (p != null && byId.has(p) && !seen.has(p)) {
      d++;
      seen.add(p);
      p = byId.get(p)?.share_from_community_id ?? null;
    }
    return d;
  };
  return [...new Set(ids)]
    .map((id, i) => ({ id, i, d: depth(id) }))
    .sort((a, b) => b.d - a.d || a.i - b.i)
    .map((x) => x.id);
}

/**
 * 輪到刪母社群時，它底下還有哪幾個子群沒刪掉（刪失敗的）。
 * 有的話母社群先不刪 —— 不然那些子群會變成獨立社群自己發文。
 */
export function undeletedSubs(id: number, all: readonly BulkCommunity[], deleted: ReadonlySet<number>): BulkCommunity[] {
  return subsOf(id, all).filter((s) => !deleted.has(s.id));
}

/** 確認視窗要的數字；null＝數不出來（不是 0） */
export type BulkDeleteCounts = { posts: number | null; comments: number | null; error: string | null };

/** 第一次確認視窗的全文 */
export function bulkDeleteConfirmText(ids: readonly number[], added: readonly number[], all: readonly BulkCommunity[], counts: BulkDeleteCounts): string {
  const byId = new Map(all.map((c) => [c.id, c]));
  const addedSet = new Set(added);
  const targets = ids.map((id) => byId.get(id)).filter((c): c is BulkCommunity => c !== undefined);
  const parentName = (c: BulkCommunity) => {
    const p = c.share_from_community_id == null ? undefined : byId.get(c.share_from_community_id);
    return p ? communityName(p) : String(c.share_from_community_id);
  };

  const inUse = targets.map((c) => ({ c, reasons: inUseReasons(c, all) })).filter((x) => x.reasons.length > 0);
  const subs = targets.filter((c) => addedSet.has(c.id));
  const idle = targets.filter((c) => !addedSet.has(c.id) && inUseReasons(c, all).length === 0);

  const out: string[] = [`刪除 ${targets.length} 個社群設定？`];
  if (inUse.length) {
    out.push("", `⚠ 其中 ${inUse.length} 個還在用：`);
    for (const { c, reasons } of inUse) out.push(`・「${communityName(c)}」：${reasons.join("、")}`);
    if (inUse.some(({ reasons }) => reasons.includes(IN_USE_CRAWL))) {
      out.push("　（廠商來源在讀的：刪了廠商來源清單會少這群、不再讀新貼文，選品候選卡片上的廠商貼文圖會不見；候選商品本身留著）");
    }
  }
  if (subs.length) {
    out.push("", `因為母社群一起刪的子群 ${subs.length} 個：`);
    for (const c of subs) out.push(`・「${communityName(c)}」（母社群「${parentName(c)}」）`);
  }
  if (idle.length) {
    out.push("", `沒在用的 ${idle.length} 個：`);
    for (const c of idle.slice(0, CONFIRM_LIST_LIMIT)) out.push(`・「${communityName(c)}」`);
    if (idle.length > CONFIRM_LIST_LIMIT) out.push(`・…等 ${idle.length} 個`);
  }

  const num = (n: number | null, unit: string) => (n == null ? "數不出來" : `${n} ${unit}`);
  out.push("", `會一起消失的後台紀錄：貼文紀錄 ${num(counts.posts, "篇")}、留言加單紀錄 ${num(counts.comments, "則")}。`);
  if (counts.posts == null || counts.comments == null) {
    out.push(`（數量查詢失敗${counts.error ? `：${counts.error}` : ""}；不確定的話先按取消，等一下再試）`);
  }
  out.push(
    "",
    "・LINE 上的貼文不會被刪。",
    "・已經加出來的訂單不會動。",
    "・之後按「同步社群」不會再自動長回來（要的話用「＋ 新增社群」再選一次）。",
  );
  return out.join("\n");
}

/** 有還在用的才跳：第二次確認，點明連還在用的也要刪。沒有還在用的回 null */
export function bulkDeleteSecondConfirmText(ids: readonly number[], all: readonly BulkCommunity[]): string | null {
  const byId = new Map(all.map((c) => [c.id, c]));
  const inUse = ids
    .map((id) => byId.get(id))
    .filter((c): c is BulkCommunity => c !== undefined)
    .map((c) => ({ c, reasons: inUseReasons(c, all) }))
    .filter((x) => x.reasons.length > 0);
  if (inUse.length === 0) return null;
  return [
    `再確認一次：連還在用的 ${inUse.length} 個也要刪？`,
    "",
    ...inUse.map(({ c, reasons }) => `・「${communityName(c)}」：${reasons.join("、")}`),
    "",
    "刪了之後這些群組的監聽、開團自動發文、自動分享、廠商來源讀取都會停掉，後台的舊紀錄救不回來。",
  ].join("\n");
}
