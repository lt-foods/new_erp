// LINE 記事本「社群設定」勾選批次刪除：還在用的判斷、子群帶入、刪除順序、確認視窗措辭的純函式測試
//   node --test apps/admin/src/lib/lineNoteCommunityBulk.test.mjs
// （Node 22.18+／24 會直接吃 .ts；測試檔用 .mjs 是為了不進 admin 的型別檢查範圍）
import test from "node:test";
import assert from "node:assert/strict";
import {
  CONFIRM_LIST_LIMIT,
  IN_USE_AUTO_POST,
  IN_USE_AUTO_SHARE,
  IN_USE_CRAWL,
  IN_USE_LISTEN,
  bulkDeleteConfirmText,
  bulkDeleteSecondConfirmText,
  deleteOrder,
  expandWithSubs,
  inUseReasons,
  inUseSubsLabel,
  selectAllIds,
  undeletedSubs,
} from "./lineNoteCommunityBulk.ts";

/** 全部開關都關的一列（同步長出來的樣子），要什麼再蓋 */
const comm = (id, over = {}) => ({
  id,
  home_id: `c${id}`,
  home_name: `群組${id}`,
  listen_enabled: false,
  auto_post_on_open: false,
  crawl_enabled: false,
  share_from_community_id: null,
  ...over,
});

const COUNTS = { posts: 34, comments: 120, error: null };

// ============================================================
// 一、還在用的判斷
// ============================================================

test("全部開關都關＝沒在用", () => {
  const all = [comm(1)];
  assert.deepEqual(inUseReasons(all[0], all), []);
});

test("停用（監聽關）但開團自動發文開著＝還在用", () => {
  const all = [comm(1, { listen_enabled: false, auto_post_on_open: true })];
  assert.deepEqual(inUseReasons(all[0], all), [IN_USE_AUTO_POST]);
});

test("監聽中＝還在用", () => {
  const all = [comm(1, { listen_enabled: true })];
  assert.deepEqual(inUseReasons(all[0], all), [IN_USE_LISTEN]);
});

test("監聽關、自動發文關，但社群選品廠商來源在讀＝還在用", () => {
  const all = [comm(1, { crawl_enabled: true })];
  assert.deepEqual(inUseReasons(all[0], all), [IN_USE_CRAWL]);
});

test("crawl_enabled 沒帶（舊資料／欄位缺）當成沒在讀", () => {
  const c = comm(1);
  delete c.crawl_enabled;
  assert.deepEqual(inUseReasons(c, [c]), []);
});

test("全部開關都關的子群不算還在用（監聽欄的 — 不會被誤判）", () => {
  const all = [comm(1, { listen_enabled: true }), comm(2, { share_from_community_id: 1, listen_enabled: false })];
  assert.deepEqual(inUseReasons(all[1], all), []);
});

test("子群自動分享開著＝還在用，而且理由是「自動分享」不是「開團會自動發文」", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1, auto_post_on_open: true })];
  assert.deepEqual(inUseReasons(all[1], all), [IN_USE_AUTO_SHARE]);
});

test("有子群跟著的母社群＝還在用，並寫出幾個子群", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 1 })];
  assert.deepEqual(inUseReasons(all[0], all), [inUseSubsLabel(2)]);
  assert.equal(inUseSubsLabel(2), "有 2 個子群跟著");
});

test("理由會全部列出來", () => {
  const all = [comm(1, { listen_enabled: true, auto_post_on_open: true, crawl_enabled: true }), comm(2, { share_from_community_id: 1 })];
  assert.deepEqual(inUseReasons(all[0], all), [IN_USE_LISTEN, IN_USE_AUTO_POST, IN_USE_CRAWL, inUseSubsLabel(1)]);
});

// ============================================================
// 二、全選
// ============================================================

test("全選不含任何還在用的", () => {
  const all = [
    comm(1),                                                   // 沒在用
    comm(2, { listen_enabled: true }),                          // 監聽
    comm(3, { auto_post_on_open: true }),                       // 停用但開團自動發文
    comm(4, { crawl_enabled: true }),                           // 廠商來源
    comm(5),                                                    // 母社群（有子群）
    comm(6, { share_from_community_id: 5 }),                    // 子群，開關全關
    comm(7, { share_from_community_id: 5, auto_post_on_open: true }), // 子群，自動分享
    comm(8),                                                    // 沒在用
  ];
  assert.deepEqual(selectAllIds(all), [1, 6, 8]);
  for (const id of selectAllIds(all)) {
    const c = all.find((x) => x.id === id);
    assert.deepEqual(inUseReasons(c, all), [], `全選勾到還在用的 ${id}`);
  }
});

test("全選：空清單回空陣列", () => {
  assert.deepEqual(selectAllIds([]), []);
});

// ============================================================
// 三、勾母社群帶出子群
// ============================================================

test("勾母社群會帶出它的子群，並標記是被帶進來的", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 1 }), comm(4)];
  assert.deepEqual(expandWithSubs([1], all), { ids: [1, 2, 3], added: [2, 3] });
});

test("子群自己也勾了：不算「被帶進來的」、也不重複", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 1 })];
  assert.deepEqual(expandWithSubs([2, 1], all), { ids: [2, 1, 3], added: [3] });
});

test("只勾子群不會反過來帶出母社群", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 })];
  assert.deepEqual(expandWithSubs([2], all), { ids: [2], added: [] });
});

test("子群的子群也一路帶出來（資料庫目前不讓掛兩層，但不靠這個假設）", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 2 })];
  assert.deepEqual(expandWithSubs([1], all), { ids: [1, 2, 3], added: [2, 3] });
});

test("清單裡已經沒有的 id（重新載入後被刪掉的）丟掉；重複的只算一次", () => {
  const all = [comm(1), comm(2)];
  assert.deepEqual(expandWithSubs([99, 1, 1, 2], all), { ids: [1, 2], added: [] });
});

test("空輸入：帶不出任何東西", () => {
  assert.deepEqual(expandWithSubs([], [comm(1)]), { ids: [], added: [] });
  assert.deepEqual(expandWithSubs(new Set(), []), { ids: [], added: [] });
});

// ============================================================
// 四、刪除順序：子群一定在母社群前面
// ============================================================

test("刪除順序：子群全部排在母社群前面", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3), comm(4, { share_from_community_id: 3 }), comm(5)];
  const { ids } = expandWithSubs([1, 3, 5], all);
  const order = deleteOrder(ids, all);
  assert.equal(order.length, 5);
  assert.deepEqual(new Set(order), new Set([1, 2, 3, 4, 5]));
  for (const c of all) {
    if (c.share_from_community_id == null) continue;
    assert.ok(order.indexOf(c.id) < order.indexOf(c.share_from_community_id), `子群 ${c.id} 要排在母社群 ${c.share_from_community_id} 前面`);
  }
});

test("刪除順序：同一層維持原本的順序", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 1 }), comm(4), comm(5)];
  assert.deepEqual(deleteOrder([5, 1, 4, 2, 3], all), [2, 3, 5, 1, 4]);
});

test("刪除順序：掛兩層時最深的先刪", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 2 })];
  assert.deepEqual(deleteOrder([1, 2, 3], all), [3, 2, 1]);
});

test("刪除順序：母社群不在清單裡、或指來指去的壞資料，不會卡死", () => {
  const all = [comm(2, { share_from_community_id: 999 }), comm(3, { share_from_community_id: 4 }), comm(4, { share_from_community_id: 3 })];
  const order = deleteOrder([2, 3, 4], all);
  assert.deepEqual(new Set(order), new Set([2, 3, 4]));
});

test("刪除順序：空輸入回空陣列；重複 id 只刪一次", () => {
  assert.deepEqual(deleteOrder([], [comm(1)]), []);
  assert.deepEqual(deleteOrder([1, 1], [comm(1)]), [1]);
});

test("子群刪失敗時，母社群底下還有沒刪掉的子群", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 }), comm(3, { share_from_community_id: 1 })];
  assert.deepEqual(undeletedSubs(1, all, new Set([2])).map((c) => c.id), [3]);
  assert.deepEqual(undeletedSubs(1, all, new Set([2, 3])), []);
  assert.deepEqual(undeletedSubs(2, all, new Set()), []);
});

// ============================================================
// 五、確認視窗措辭
// ============================================================

test("確認視窗：要刪幾個、還在用的點名＋理由、子群點名、紀錄數量、三句保證", () => {
  const all = [
    comm(1, { home_name: "母社群甲", listen_enabled: true }),
    comm(2, { home_name: "子群乙", share_from_community_id: 1, auto_post_on_open: true }),
    comm(3, { home_name: "子群丙", share_from_community_id: 1 }),
    comm(4, { home_name: "閒置丁" }),
    comm(5, { home_name: "廠商戊", crawl_enabled: true }),
  ];
  const { ids, added } = expandWithSubs([1, 4, 5], all);
  const text = bulkDeleteConfirmText(ids, added, all, COUNTS);
  assert.match(text, /^刪除 5 個社群設定？/);
  assert.match(text, /其中 3 個還在用/);
  assert.match(text, /「母社群甲」：監聽中、有 2 個子群跟著/);
  assert.match(text, /「子群乙」：子群自動分享中/);
  assert.match(text, /「廠商戊」：社群選品・廠商來源在讀/);
  assert.match(text, /候選卡片上的廠商貼文圖會不見/);
  assert.match(text, /因為母社群一起刪的子群 2 個/);
  assert.match(text, /「子群丙」（母社群「母社群甲」）/);
  assert.match(text, /沒在用的 1 個：\n・「閒置丁」/);
  assert.match(text, /貼文紀錄 34 篇、留言加單紀錄 120 則/);
  assert.match(text, /LINE 上的貼文不會被刪/);
  assert.match(text, /已經加出來的訂單不會動/);
  assert.match(text, /不會再自動長回來/);
  assert.match(text, /＋ 新增社群/);
});

test("確認視窗：沒有還在用的就不出現警告；沒有廠商群組就不講候選卡片", () => {
  const all = [comm(1), comm(2)];
  const text = bulkDeleteConfirmText([1, 2], [], all, COUNTS);
  assert.doesNotMatch(text, /還在用/);
  assert.doesNotMatch(text, /候選卡片/);
  assert.doesNotMatch(text, /因為母社群/);
});

test(`確認視窗：沒在用的超過 ${CONFIRM_LIST_LIMIT} 個只列前 ${CONFIRM_LIST_LIMIT} 個＋「等 N 個」`, () => {
  const all = Array.from({ length: 23 }, (_, i) => comm(i + 1));
  const text = bulkDeleteConfirmText(all.map((c) => c.id), [], all, COUNTS);
  assert.match(text, /沒在用的 23 個/);
  assert.match(text, /「群組10」/);
  assert.doesNotMatch(text, /「群組11」/);
  assert.match(text, /…等 23 個/);
});

test("確認視窗：剛好 10 個不出現「等 N 個」", () => {
  const all = Array.from({ length: 10 }, (_, i) => comm(i + 1));
  const text = bulkDeleteConfirmText(all.map((c) => c.id), [], all, COUNTS);
  assert.match(text, /「群組10」/);
  assert.doesNotMatch(text, /…等/);
});

test("確認視窗：數不出來就寫數不出來，不能當成 0", () => {
  const all = [comm(1)];
  const text = bulkDeleteConfirmText([1], [], all, { posts: null, comments: null, error: "連線逾時" });
  assert.match(text, /貼文紀錄 數不出來、留言加單紀錄 數不出來/);
  assert.match(text, /數量查詢失敗：連線逾時/);
  assert.doesNotMatch(text, / 0 篇/);
  assert.doesNotMatch(text, / 0 則/);
});

test("確認視窗：只有留言數不出來時，貼文照寫數字", () => {
  const text = bulkDeleteConfirmText([1], [], [comm(1)], { posts: 0, comments: null, error: "x" });
  assert.match(text, /貼文紀錄 0 篇、留言加單紀錄 數不出來/);
});

test("確認視窗：顯示名稱空白時用 homeId", () => {
  const all = [comm(1, { home_name: null, home_id: "c-abc" })];
  assert.match(bulkDeleteConfirmText([1], [], all, COUNTS), /「c-abc」/);
});

test("第二次確認：只有勾到還在用的才跳，並點名", () => {
  const all = [comm(1), comm(2, { home_name: "開團會發的", auto_post_on_open: true }), comm(3, { crawl_enabled: true })];
  assert.equal(bulkDeleteSecondConfirmText([1], all), null);
  assert.equal(bulkDeleteSecondConfirmText([], all), null);
  const text = bulkDeleteSecondConfirmText([1, 2, 3], all);
  assert.match(text, /連還在用的 2 個也要刪/);
  assert.match(text, /「開團會發的」：開團會自動發文/);
  assert.match(text, /「群組3」：社群選品・廠商來源在讀/);
  assert.doesNotMatch(text, /「群組1」/);
});
