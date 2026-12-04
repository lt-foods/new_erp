// LINE 記事本「社群設定」勾選批次刪除：還在用的判斷、子群帶入、刪除順序、確認彈窗分類的純函式測試
//   node --test apps/admin/src/lib/lineNoteCommunityBulk.test.mjs
// （Node 22.18+／24 會直接吃 .ts；測試檔用 .mjs 是為了不進 admin 的型別檢查範圍）
import test from "node:test";
import assert from "node:assert/strict";
import {
  IN_USE_AUTO_POST,
  IN_USE_AUTO_SHARE,
  IN_USE_CRAWL,
  IN_USE_LISTEN,
  bulkDeleteSummary,
  communityName,
  countText,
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
// 五、確認彈窗的分類（文字與紅字樣式在頁面上）
// ============================================================

test("確認彈窗：還在用的點名＋理由、被母社群帶進來的子群歸類、沒在用的不含子群", () => {
  const all = [
    comm(1, { home_name: "母社群甲", listen_enabled: true }),
    comm(2, { home_name: "子群乙", share_from_community_id: 1, auto_post_on_open: true }),
    comm(3, { home_name: "子群丙", share_from_community_id: 1 }),
    comm(4, { home_name: "閒置丁" }),
    comm(5, { home_name: "廠商戊", crawl_enabled: true }),
  ];
  const { ids, added } = expandWithSubs([1, 4, 5], all);
  const s = bulkDeleteSummary(ids, added, all);
  assert.equal(s.total, 5);
  // 還在用的：照要刪的順序，被帶進來但自動分享開著的子群也算
  assert.deepEqual(s.inUse.map(({ c, reasons }) => [c.id, reasons]), [
    [1, [IN_USE_LISTEN, inUseSubsLabel(2)]],
    [5, [IN_USE_CRAWL]],
    [2, [IN_USE_AUTO_SHARE]],
  ]);
  assert.equal(s.crawl, true);
  assert.deepEqual(s.subs.map(({ c, parentName }) => [c.id, parentName]), [[2, "母社群甲"], [3, "母社群甲"]]);
  // 子群丙開關全關，但它是被母社群帶進來的 ⇒ 不列在「沒在用」
  assert.deepEqual(s.idle.map((c) => c.id), [4]);
  assert.equal(s.needsInUseAck, true);
});

test("確認彈窗：自己勾的子群（母社群沒勾）開關全關＝沒在用，不算「因母社群一起刪」", () => {
  const all = [comm(1), comm(2, { share_from_community_id: 1 })];
  const s = bulkDeleteSummary([2], [], all);
  assert.deepEqual(s.idle.map((c) => c.id), [2]);
  assert.deepEqual(s.subs, []);
  assert.deepEqual(s.inUse, []);
});

test("確認彈窗：沒有還在用的 ⇒ 不用勾必勾框、沒有廠商說明、沒有子群區", () => {
  const all = [comm(1), comm(2)];
  const s = bulkDeleteSummary([1, 2], [], all);
  assert.deepEqual(s.inUse, []);
  assert.equal(s.needsInUseAck, false);
  assert.equal(s.crawl, false);
  assert.deepEqual(s.subs, []);
  assert.deepEqual(s.idle.map((c) => c.id), [1, 2]);
});

test("確認彈窗：只要有一個還在用就要勾必勾框；監聽中、開團自動發文都算", () => {
  const all = [comm(1), comm(2, { auto_post_on_open: true }), comm(3, { listen_enabled: true })];
  assert.equal(bulkDeleteSummary([1, 2], [], all).needsInUseAck, true);
  assert.equal(bulkDeleteSummary([1, 3], [], all).needsInUseAck, true);
  assert.equal(bulkDeleteSummary([1], [], all).needsInUseAck, false);
  assert.equal(bulkDeleteSummary([], [], all).needsInUseAck, false);
});

test("確認彈窗：沒在用的全部列出來，不截斷", () => {
  const all = Array.from({ length: 23 }, (_, i) => comm(i + 1));
  const s = bulkDeleteSummary(all.map((c) => c.id), [], all);
  assert.equal(s.total, 23);
  assert.equal(s.idle.length, 23);
});

test("確認彈窗：清單裡已經沒有的 id 不算在要刪的數量裡", () => {
  const s = bulkDeleteSummary([1, 99], [], [comm(1)]);
  assert.equal(s.total, 1);
  assert.deepEqual(s.idle.map((c) => c.id), [1]);
});

test("確認彈窗：顯示名稱空白時用 homeId（母社群名也是）", () => {
  const all = [comm(1, { home_name: null, home_id: "c-abc" }), comm(2, { home_name: "", home_id: "c-def", share_from_community_id: 1 })];
  assert.equal(communityName(all[0]), "c-abc");
  assert.equal(communityName(all[1]), "c-def");
  const s = bulkDeleteSummary([1, 2], [2], all);
  assert.deepEqual(s.subs.map(({ parentName }) => parentName), ["c-abc"]);
});

test("確認彈窗：母社群不在清單裡時，母社群名退回它的 id", () => {
  const all = [comm(2, { share_from_community_id: 999 })];
  const s = bulkDeleteSummary([2], [2], all);
  assert.deepEqual(s.subs.map(({ parentName }) => parentName), ["999"]);
});

test("確認彈窗的數量：數不出來就寫數不出來，不能當成 0", () => {
  assert.equal(countText(null, "篇"), "數不出來");
  assert.equal(countText(0, "篇"), "0 篇");
  assert.equal(countText(120, "則"), "120 則");
});
