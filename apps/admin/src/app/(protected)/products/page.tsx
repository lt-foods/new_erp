"use client";

import { useEffect, useMemo, useRef, useState } from "react";
import { useRouter, useSearchParams } from "next/navigation";
import { Suspense } from "react";
import { useAuth } from "@/components/AuthProvider";
import { getSupabase } from "@/lib/supabase";
import { translateRpcError } from "@/lib/rpcError";
import { Modal } from "@/components/Modal";
import { ProductForm, type ProductFormValues } from "@/components/ProductForm";
import { ProductSkuSection, type ProductSkuSectionHandle } from "@/components/ProductSkuSection";
import { ProductCampaignsPanel } from "@/components/ProductCampaignsPanel";
import { CreateCampaignModal, type SelectedProduct, type StorageType } from "@/components/CreateCampaignModal";
import SpinButton from "@/components/SpinButton";
import SearchSpinner from "@/components/SearchSpinner";
import Spinner, { LoadingBlock } from "@/components/Spinner";
import { Table, THead, TBody, Tr, Th, Td, EmptyRow } from "@/components/DataTable";
import { exportShopeeXlsx, type ShopeeProduct } from "@/lib/exportShopeeXlsx";

type Status = "draft" | "active" | "inactive" | "discontinued";
type SortKey = "updated_at" | "product_code" | "name" | "status";
type SortDir = "asc" | "desc";

type ProductRow = {
  id: number;
  product_code: string;
  name: string;
  short_name: string | null;
  status: Status;
  brand_id: number | null;
  category_id: number | null;
  updated_at: string;
};

type LookupRow = { id: number; name: string; code: string };

const STATUS_LABEL: Record<Status, string> = {
  draft: "草稿",
  active: "上架",
  inactive: "下架",
  discontinued: "停產",
};

const PAGE_SIZE = 20;

/** 分店帳號判定 —— 與 DB 的 _is_branch_scoped_user() 同一套（店長／店員＋有綁店＋不含總倉）。
 *  資料庫那邊會擋寫入；這裡只是不讓店家打開一個存不了的編輯視窗。 */
function isBranchAccount(user: { app_metadata?: Record<string, unknown> } | null | undefined): boolean {
  const role = user?.app_metadata?.role;
  if (role !== "store_manager" && role !== "store_staff") return false;
  const stores = user?.app_metadata?.stores;
  return Array.isArray(stores) && stores.length > 0 && !stores.includes("總倉");
}

// ============================================================
// Main page (wrapped in Suspense for useSearchParams)
// ============================================================
export default function ProductListPage() {
  const { user, loading } = useAuth();
  if (loading) return <LoadingBlock />;
  if (isBranchAccount(user)) {
    return <div className="p-6 text-sm text-zinc-600 dark:text-zinc-300">商品資料由總倉管理</div>;
  }
  return (
    <Suspense fallback={<LoadingBlock />}>
      <PageContent />
    </Suspense>
  );
}

function PageContent() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const campaignMode = searchParams.get("mode") === "campaign";
  const urlEditId = searchParams.get("id");

  const [rows, setRows] = useState<ProductRow[] | null>(null);
  const [total, setTotal] = useState(0);
  const [skuCounts, setSkuCounts] = useState<Map<number, number>>(new Map());
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  // filters
  const [queryDraft, setQueryDraft] = useState("");
  const [query, setQuery] = useState("");
  const [searching, setSearching] = useState(false);
  const [categoryId, setCategoryId] = useState<string>("");
  const [brandId, setBrandId] = useState<string>("");
  const [status, setStatus] = useState<string>("");

  // sort + page
  const [sortBy, setSortBy] = useState<SortKey>("updated_at");
  const [sortDir, setSortDir] = useState<SortDir>("desc");
  const [page, setPage] = useState(1);

  // lookups
  const [brands, setBrands] = useState<LookupRow[]>([]);
  const [categories, setCategories] = useState<LookupRow[]>([]);

  // multi-select for 開團
  const [selectedIds, setSelectedIds] = useState<Set<number>>(new Set());
  const [campaignModal, setCampaignModal] = useState<SelectedProduct[] | null>(null);
  const [bulkUpdating, setBulkUpdating] = useState<Status | null>(null);

  // product edit modal
  const [modal, setModal] = useState<
    | { mode: "new" }
    | { mode: "edit"; values: ProductFormValues }
    | null
  >(null);
  const [reloadTick, setReloadTick] = useState(0);
  const newSkuRef = useRef<ProductSkuSectionHandle | null>(null);
  const lastUrlEditId = useRef<string | null>(null);

  async function openEdit(id: number) {
    const { data, error: err } = await getSupabase()
      .from("products")
      .select(
        "id, product_code, name, short_name, brand_id, category_id, description, status, images, " +
          "storage_type, default_supplier_id, " +
          "stop_shipping, is_for_shop, customized_id, customized_text, storage_location, " +
          "user_note, user_note_public, vip_level_min"
      )
      .eq("id", id)
      .maybeSingle();
    if (err || !data) {
      setError(err?.message ?? "找不到此商品");
      return;
    }
    const d = data as unknown as {
      id: number; product_code: string; name: string; short_name: string | null;
      brand_id: number | null; category_id: number | null; description: string | null;
      status: ProductFormValues["status"]; images: string[] | null;
      storage_type: ProductFormValues["storage_type"];
      default_supplier_id: number | null;
      stop_shipping: boolean | null; is_for_shop: boolean | null;
      customized_id: string | null; customized_text: string | null;
      storage_location: string | null; user_note: string | null;
      user_note_public: string | null; vip_level_min: number | null;
    };
    setModal({
      mode: "edit",
      values: {
        id: d.id,
        product_code: d.product_code,
        name: d.name,
        short_name: d.short_name ?? "",
        brand_id: d.brand_id,
        category_id: d.category_id,
        description: d.description ?? "",
        status: d.status,
        images: Array.isArray(d.images) ? d.images : [],
        storage_type: d.storage_type ?? null,
        default_supplier_id: d.default_supplier_id,
        stop_shipping: d.stop_shipping ?? false,
        is_for_shop: d.is_for_shop ?? true,
        customized_id: d.customized_id ?? "",
        customized_text: d.customized_text ?? "",
        storage_location: d.storage_location ?? "",
        user_note: d.user_note ?? "",
        user_note_public: d.user_note_public ?? "",
        vip_level_min: d.vip_level_min ?? 0,
      },
    });
  }

  // 批次切換商品狀態
  async function bulkUpdateStatus(target: Status, label: string) {
    const ids = Array.from(selectedIds);
    if (ids.length === 0) return;
    if (!window.confirm(`確定要將已選的 ${ids.length} 項商品設為「${label}」？`)) return;
    setBulkUpdating(target);
    setError(null);
    try {
      const { data, error: err } = await getSupabase().rpc("rpc_bulk_update_product_status", {
        p_ids: ids,
        p_status: target,
        p_reason: null,
      });
      if (err) throw err;
      setSelectedIds(new Set());
      setReloadTick((t) => t + 1);
      const changed = typeof data === "number" ? data : 0;
      const skipped = ids.length - changed;
      if (skipped > 0) {
        // 不擋流程：用 console + 一行訊息提示，避免 UX 中斷
        console.info(`bulk_update_product_status: ${changed} updated, ${skipped} skipped (already ${target} or cross-tenant)`);
      }
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBulkUpdating(null);
    }
  }

  // 刪除商品（硬刪除：實體刪除 product + 規格 + 價格/條碼等設定）
  // 守門：上架中不可刪（鈕已隱藏）、有關聯開團或顧客訂單不可刪（RPC 擋下並回中文）
  async function deleteProduct(id: number, name: string) {
    if (
      !window.confirm(
        `確定刪除商品「${name}」？\n\n` +
          `此操作會「永久刪除」商品與其所有規格、價格、條碼等設定資料，無法復原。\n` +
          `（上架中、仍有關聯開團、或已有顧客訂單的商品無法刪除）`
      )
    )
      return;
    setError(null);
    try {
      const { error: err } = await getSupabase().rpc("rpc_delete_product", { p_id: id });
      if (err) throw err;
      setSelectedIds((prev) => {
        const next = new Set(prev);
        next.delete(id);
        return next;
      });
      setReloadTick((t) => t + 1);
    } catch (e) {
      setError(translateRpcError(e));
    }
  }

  // open 開團 modal: fetch storage_type for selected product ids
  async function openCampaignModal() {
    const ids = Array.from(selectedIds);
    if (ids.length === 0) return;
    const { data, error: err } = await getSupabase()
      .from("products")
      .select("id, name, storage_type")
      .in("id", ids);
    if (err || !data) { setError(err?.message ?? "載入商品失敗"); return; }
    setCampaignModal(
      (data as { id: number; name: string; storage_type: StorageType }[]).map((p) => ({
        id: p.id,
        name: p.name,
        storage_type: p.storage_type,
      }))
    );
  }

  // 匯出蝦皮大量上架檔：勾選商品 → 下載 xlsx，貼進蝦皮賣家中心的大量上架範本
  async function exportShopee() {
    const ids = Array.from(selectedIds);
    if (ids.length === 0) return;
    setError(null);
    try {
      const sb = getSupabase();
      const [prodRes, skuRes] = await Promise.all([
        sb.from("products").select("id, product_code, name, description, images").in("id", ids),
        sb.from("skus")
          .select("id, product_id, sku_code, variant_name, weight_g")
          .in("product_id", ids)
          .neq("status", "discontinued")
          .order("id"),
      ]);
      if (prodRes.error) throw prodRes.error;
      if (skuRes.error) throw skuRes.error;
      const skuRows = (skuRes.data ?? []) as {
        id: number; product_id: number; sku_code: string; variant_name: string | null; weight_g: number | null;
      }[];
      const priceBySku = new Map<number, number>();
      if (skuRows.length > 0) {
        const { data: priceRows, error: priceErr } = await sb
          .from("prices")
          .select("sku_id, price, effective_from")
          .eq("scope", "retail")
          .is("effective_to", null)
          .in("sku_id", skuRows.map((s) => s.id))
          .order("effective_from", { ascending: false });
        if (priceErr) throw priceErr;
        for (const r of (priceRows ?? []) as { sku_id: number; price: number | string }[]) {
          if (!priceBySku.has(r.sku_id)) priceBySku.set(r.sku_id, Number(r.price));
        }
      }
      const storage = sb.storage.from("products");
      const products: ShopeeProduct[] = (
        (prodRes.data ?? []) as {
          id: number; product_code: string; name: string; description: string | null; images: string[] | null;
        }[]
      ).map((p) => ({
        product_code: p.product_code,
        name: p.name,
        description: p.description,
        image_urls: (Array.isArray(p.images) ? p.images : []).map((path) => storage.getPublicUrl(path).data.publicUrl),
        skus: skuRows
          .filter((s) => s.product_id === p.id)
          .map((s) => ({
            sku_code: s.sku_code,
            variant_name: s.variant_name,
            weight_g: s.weight_g === null ? null : Number(s.weight_g),
            price: priceBySku.get(s.id) ?? null,
          })),
      }));
      const d = new Date();
      const stamp = `${d.getFullYear()}${String(d.getMonth() + 1).padStart(2, "0")}${String(d.getDate()).padStart(2, "0")}`;
      const { exported, skipped } = await exportShopeeXlsx(products, `蝦皮上架_${stamp}.xlsx`);
      if (skipped.length > 0) {
        window.alert(
          `已匯出 ${exported} 項商品。\n\n以下 ${skipped.length} 項沒有匯出：\n` +
            skipped.map((s) => `・${s.product_code} ${s.name}（${s.reason}）`).join("\n"),
        );
      }
    } catch (e) {
      setError(translateRpcError(e));
    }
  }

  // 從 URL ?id=X 自動開啟商品編輯 modal（給 CampaignItemsTable 跳轉用）
  useEffect(() => {
    if (!urlEditId) return;
    if (lastUrlEditId.current === urlEditId) return;
    const idNum = Number(urlEditId);
    if (!Number.isFinite(idNum) || idNum <= 0) return;
    lastUrlEditId.current = urlEditId;
    openEdit(idNum);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [urlEditId]);

  // debounce search
  useEffect(() => {
    // 草稿與已套用的搜尋字串不同時，代表 debounce 後會觸發一次新查詢 → 開轉圈圈
    setSearching((prev) => (queryDraft !== query ? true : prev));
    const t = setTimeout(() => { setQuery(queryDraft); setPage(1); }, 250);
    return () => clearTimeout(t);
  }, [queryDraft, query]);

  // reset page when filter changes
  useEffect(() => { setPage(1); }, [categoryId, brandId, status, sortBy, sortDir]);

  // fetch lookups once
  useEffect(() => {
    (async () => {
      const sb = getSupabase();
      const [b, c] = await Promise.all([
        sb.from("brands").select("id, name, code").order("name"),
        sb.from("categories").select("id, name, code").order("level").order("sort_order"),
      ]);
      if (b.data) setBrands(b.data as LookupRow[]);
      if (c.data) setCategories(c.data as LookupRow[]);
    })();
  }, []);

  // fetch rows
  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    (async () => {
      try {
        let q = getSupabase()
          .from("products")
          .select("id, product_code, name, short_name, status, brand_id, category_id, updated_at", {
            count: "exact",
          })
          .eq("is_virtual", false)
          .order(sortBy, { ascending: sortDir === "asc" })
          .range((page - 1) * PAGE_SIZE, page * PAGE_SIZE - 1);

        if (query.trim()) {
          const safe = query.replace(/[%,()]/g, " ").trim();
          q = q.or(`name.ilike.%${safe}%,product_code.ilike.%${safe}%,short_name.ilike.%${safe}%`);
        }
        if (categoryId) q = q.eq("category_id", Number(categoryId));
        if (brandId) q = q.eq("brand_id", Number(brandId));
        if (status) q = q.eq("status", status);

        const { data, count, error } = await q;
        if (cancelled) return;
        if (error) { setError(error.message); return; }
        setError(null);
        const productRows = (data ?? []) as ProductRow[];
        setRows(productRows);
        setTotal(count ?? 0);

        // 撈每個商品的非停產 SKU 數
        if (productRows.length > 0) {
          const ids = productRows.map((p) => p.id);
          const { data: skuRows } = await getSupabase()
            .from("skus")
            .select("product_id")
            .in("product_id", ids)
            .neq("status", "discontinued");
          if (cancelled) return;
          const counts = new Map<number, number>();
          for (const row of (skuRows ?? []) as { product_id: number }[]) {
            counts.set(row.product_id, (counts.get(row.product_id) ?? 0) + 1);
          }
          setSkuCounts(counts);
        } else {
          setSkuCounts(new Map());
        }
      } catch (e) {
        if (!cancelled) setError(e instanceof Error ? e.message : String(e));
      } finally {
        if (!cancelled) {
          setLoading(false);
          setSearching(false);
        }
      }
    })();
    return () => { cancelled = true; };
  }, [query, categoryId, brandId, status, sortBy, sortDir, page, reloadTick]);

  const brandMap = useMemo(() => new Map(brands.map((b) => [b.id, b])), [brands]);
  const categoryMap = useMemo(() => new Map(categories.map((c) => [c.id, c])), [categories]);

  const totalPages = Math.max(1, Math.ceil(total / PAGE_SIZE));
  const fromIdx = total === 0 ? 0 : (page - 1) * PAGE_SIZE + 1;
  const toIdx = Math.min(page * PAGE_SIZE, total);

  function toggleSort(key: SortKey) {
    if (sortBy === key) {
      setSortDir((d) => (d === "asc" ? "desc" : "asc"));
    } else {
      setSortBy(key);
      setSortDir(key === "updated_at" ? "desc" : "asc");
    }
  }

  function toggleSelect(id: number) {
    setSelectedIds((prev) => {
      // 1 campaign : 1 product invariant — campaign mode 改成單選
      if (campaignMode) {
        return prev.has(id) ? new Set() : new Set([id]);
      }
      const next = new Set(prev);
      if (next.has(id)) next.delete(id); else next.add(id);
      return next;
    });
  }

  function toggleAll() {
    if (!rows) return;
    const allOnPage = rows.map((r) => r.id);
    const allSelected = allOnPage.every((id) => selectedIds.has(id));
    setSelectedIds((prev) => {
      const next = new Set(prev);
      if (allSelected) { allOnPage.forEach((id) => next.delete(id)); }
      else { allOnPage.forEach((id) => next.add(id)); }
      return next;
    });
  }

  const allOnPageSelected = !!rows && rows.length > 0 && rows.every((r) => selectedIds.has(r.id));
  const someOnPageSelected = !!rows && rows.some((r) => selectedIds.has(r.id));

  return (
    <div className="flex flex-1 flex-col gap-4 p-6">
      <header className="flex items-center justify-between">
        <div>
          <h1 className="text-xl font-semibold">商品</h1>
          <p className="text-sm text-zinc-500">
            {loading ? (
              <Spinner size={14} className="inline-block align-[-2px]" />
            ) : total === 0 ? (
              "共 0 筆"
            ) : (
              `共 ${total} 筆（顯示 ${fromIdx}-${toIdx}）`
            )}
          </p>
        </div>
        <SpinButton
          onClick={() => setModal({ mode: "new" })}
          className="rounded-md bg-zinc-900 px-3 py-2 text-sm font-medium text-white hover:bg-zinc-800 dark:bg-zinc-50 dark:text-zinc-900 dark:hover:bg-zinc-200"
        >
          新增商品
        </SpinButton>
      </header>

      {/* 開團模式提示 */}
      {campaignMode && (
        <div className="rounded-md border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-200">
          勾選商品後按「開團」即可建立團購活動
        </div>
      )}

      {/* 多選工具列 */}
      {selectedIds.size > 0 && (
        <div className="flex flex-wrap items-center gap-3 rounded-md border border-zinc-300 bg-white px-4 py-2 text-sm dark:border-zinc-700 dark:bg-zinc-900">
          <span className="text-zinc-600 dark:text-zinc-400">已選 <span className="font-semibold">{selectedIds.size}</span> 項商品</span>
          <SpinButton
            onClick={openCampaignModal}
            className="rounded-md bg-green-700 px-3 py-1.5 text-sm font-medium text-white hover:bg-green-600"
          >
            開團
          </SpinButton>
          <SpinButton
            onClick={exportShopee}
            className="rounded-md bg-orange-100 px-3 py-1.5 text-sm font-medium text-orange-800 hover:bg-orange-200 dark:bg-orange-950 dark:text-orange-300 dark:hover:bg-orange-900"
          >
            匯出蝦皮
          </SpinButton>
          {!campaignMode && (
            <>
              <span className="mx-1 h-5 w-px bg-zinc-300 dark:bg-zinc-700" />
              <SpinButton
                onClick={() => bulkUpdateStatus("active", "上架")}
                disabled={bulkUpdating !== null}
                className="rounded-md bg-green-100 px-3 py-1.5 text-sm font-medium text-green-800 hover:bg-green-200 disabled:opacity-50 dark:bg-green-950 dark:text-green-300 dark:hover:bg-green-900"
              >
                {bulkUpdating === "active" ? "上架中…" : "批次上架"}
              </SpinButton>
              <SpinButton
                onClick={() => bulkUpdateStatus("inactive", "下架")}
                disabled={bulkUpdating !== null}
                className="rounded-md bg-amber-100 px-3 py-1.5 text-sm font-medium text-amber-800 hover:bg-amber-200 disabled:opacity-50 dark:bg-amber-950 dark:text-amber-300 dark:hover:bg-amber-900"
              >
                {bulkUpdating === "inactive" ? "下架中…" : "批次下架"}
              </SpinButton>
            </>
          )}
          <SpinButton
            onClick={() => setSelectedIds(new Set())}
            className="ml-auto text-xs text-zinc-400 hover:text-zinc-700 dark:hover:text-zinc-200"
          >
            清除選取
          </SpinButton>
        </div>
      )}

      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <div className="relative">
          <input
            type="search"
            placeholder="搜尋 編號 / 名稱 / 簡稱"
            value={queryDraft}
            onChange={(e) => setQueryDraft(e.target.value)}
            className="w-full rounded-md border border-zinc-300 bg-white px-3 py-2 pr-8 text-sm focus:border-zinc-500 focus:outline-none dark:border-zinc-700 dark:bg-zinc-800"
          />
          <SearchSpinner active={searching} />
        </div>
        <select
          value={categoryId}
          onChange={(e) => setCategoryId(e.target.value)}
          className="rounded-md border border-zinc-300 bg-white px-3 py-2 text-sm dark:border-zinc-700 dark:bg-zinc-800"
        >
          <option value="">全部分類</option>
          {categories.map((c) => (
            <option key={c.id} value={c.id}>{c.name} ({c.code})</option>
          ))}
        </select>
        <select
          value={brandId}
          onChange={(e) => setBrandId(e.target.value)}
          className="rounded-md border border-zinc-300 bg-white px-3 py-2 text-sm dark:border-zinc-700 dark:bg-zinc-800"
        >
          <option value="">全部品牌</option>
          {brands.map((b) => (
            <option key={b.id} value={b.id}>{b.name} ({b.code})</option>
          ))}
        </select>
        <select
          value={status}
          onChange={(e) => setStatus(e.target.value)}
          className="rounded-md border border-zinc-300 bg-white px-3 py-2 text-sm dark:border-zinc-700 dark:bg-zinc-800"
        >
          <option value="">全部狀態</option>
          <option value="draft">草稿</option>
          <option value="active">上架</option>
          <option value="inactive">下架</option>
          <option value="discontinued">停產</option>
        </select>
      </div>

      {error && (
        <div className="rounded-md border border-red-200 bg-red-50 p-4 text-sm text-red-800 dark:border-red-900 dark:bg-red-950 dark:text-red-300">
          <p className="font-medium">讀取失敗</p>
          <p className="mt-1 font-mono text-xs">{error}</p>
        </div>
      )}

      <Table>
        <THead>
          <Th className="w-10">
            <input
              type="checkbox"
              checked={allOnPageSelected}
              ref={(el) => { if (el) el.indeterminate = !allOnPageSelected && someOnPageSelected; }}
              onChange={toggleAll}
              className="cursor-pointer"
            />
          </Th>
          <ThSort label="商品編號" col="product_code" sortBy={sortBy} sortDir={sortDir} onToggle={toggleSort} />
          <ThSort label="名稱" col="name" sortBy={sortBy} sortDir={sortDir} onToggle={toggleSort} />
          <Th>品牌 / 分類</Th>
          <ThSort label="狀態" col="status" sortBy={sortBy} sortDir={sortDir} onToggle={toggleSort} />
          <ThSort label="更新時間" col="updated_at" sortBy={sortBy} sortDir={sortDir} onToggle={toggleSort} align="right" />
          <Th>{""}</Th>
        </THead>
        <TBody>
          {rows === null ? (
            <SkeletonRows />
          ) : rows.length === 0 ? (
            <EmptyRow colSpan={7}>
              {total === 0 && !query && !categoryId && !brandId && !status
                ? "還沒有商品，按「新增商品」開始建立。"
                : "沒有符合條件的商品。"}
            </EmptyRow>
          ) : (
            rows.map((r) => (
              <Tr
                key={r.id}
                onClick={() => openEdit(r.id)}
                className={selectedIds.has(r.id) ? "bg-blue-50 dark:bg-blue-950/30" : ""}
              >
                  <Td className="w-10">
                    <input
                      type="checkbox"
                      checked={selectedIds.has(r.id)}
                      onClick={(e) => e.stopPropagation()}
                      onChange={() => toggleSelect(r.id)}
                      className="cursor-pointer"
                    />
                  </Td>
                  <Td className="font-mono">{r.product_code}</Td>
                  <Td>
                    <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
                      <span>{r.name}</span>
                      <span className="rounded bg-zinc-100 px-1.5 py-0.5 text-[10px] font-medium text-zinc-600 dark:bg-zinc-800 dark:text-zinc-400">
                        {skuCounts.get(r.id) ?? 0} 品項
                      </span>
                    </div>
                    {r.short_name && <div className="text-xs text-zinc-500">{r.short_name}</div>}
                  </Td>
                  <Td className="text-xs text-zinc-600 dark:text-zinc-400">
                    {r.brand_id ? brandMap.get(r.brand_id)?.name ?? "—" : "—"}
                    {r.category_id ? ` / ${categoryMap.get(r.category_id)?.name ?? "—"}` : ""}
                  </Td>
                  <Td>
                    <StatusBadge status={r.status} />
                  </Td>
                  <Td align="right" className="text-zinc-500">
                    {new Date(r.updated_at).toLocaleString("zh-TW")}
                  </Td>
                  <Td>
                    <div className="flex items-center gap-3" onClick={(e) => e.stopPropagation()}>
                      <SpinButton
                        onClick={() => openEdit(r.id)}
                        className="text-xs text-blue-600 hover:underline dark:text-blue-400"
                      >
                        編輯
                      </SpinButton>
                      {r.status !== "active" && (
                        <SpinButton
                          onClick={() => deleteProduct(r.id, r.name)}
                          className="text-xs text-red-600 hover:underline disabled:opacity-50 dark:text-red-400"
                        >
                          刪除
                        </SpinButton>
                      )}
                    </div>
                  </Td>
                </Tr>
              ))
            )}
          </TBody>
        </Table>

      {totalPages > 1 && (
        <div className="flex items-center justify-end gap-2 text-sm">
          <PagerBtn onClick={() => setPage(1)} disabled={page === 1}>« 第一頁</PagerBtn>
          <PagerBtn onClick={() => setPage((p) => Math.max(1, p - 1))} disabled={page === 1}>‹ 上頁</PagerBtn>
          <span className="px-2 text-zinc-500">{page} / {totalPages}</span>
          <PagerBtn onClick={() => setPage((p) => Math.min(totalPages, p + 1))} disabled={page === totalPages}>下頁 ›</PagerBtn>
          <PagerBtn onClick={() => setPage(totalPages)} disabled={page === totalPages}>最末頁 »</PagerBtn>
        </div>
      )}

      {/* Product Edit Modal */}
      <Modal
        open={!!modal}
        onClose={() => setModal(null)}
        title={modal?.mode === "edit" ? `編輯商品 ${modal.values.product_code}` : "新增商品"}
        maxWidth="max-w-4xl"
      >
        {modal?.mode === "new" && (
          <ProductForm
            onSaved={async (id) => {
              try {
                await newSkuRef.current?.flush(id);
              } catch (e) {
                setError(e instanceof Error ? e.message : String(e));
              }
              setReloadTick((t) => t + 1);
              await openEdit(id);
            }}
            onCancel={() => setModal(null)}
            midSlot={<ProductSkuSection ref={newSkuRef} productId={null} />}
          />
        )}
        {modal?.mode === "edit" && (
          <div className="space-y-6">
            <ProductForm
              initial={modal.values}
              onSaved={() => { setModal(null); setReloadTick((t) => t + 1); }}
              onCancel={() => setModal(null)}
              midSlot={
                modal.values.id !== null ? (
                  <ProductSkuSection productId={modal.values.id} />
                ) : null
              }
            />
            {modal.values.id !== null && (
              <div className="border-t border-zinc-200 pt-4 dark:border-zinc-800">
                <ProductCampaignsPanel productId={modal.values.id} />
              </div>
            )}
          </div>
        )}
      </Modal>

      {/* 開團 Modal */}
      <Modal
        open={!!campaignModal}
        onClose={() => setCampaignModal(null)}
        title="建立開團"
        maxWidth="max-w-2xl"
      >
        {campaignModal && (
          <CreateCampaignModal
            products={campaignModal}
            onClose={() => setCampaignModal(null)}
            onCreated={(campaignId) => {
              setCampaignModal(null);
              setSelectedIds(new Set());
              router.push(`/campaigns`);
            }}
          />
        )}
      </Modal>
    </div>
  );
}

function PagerBtn({ onClick, disabled, children }: { onClick: () => void; disabled?: boolean; children: React.ReactNode }) {
  return (
    <SpinButton
      onClick={onClick}
      disabled={disabled}
      className="rounded-md border border-zinc-300 px-2 py-1 hover:bg-zinc-100 disabled:opacity-40 disabled:hover:bg-transparent dark:border-zinc-700 dark:hover:bg-zinc-800 dark:disabled:hover:bg-transparent"
    >
      {children}
    </SpinButton>
  );
}

function ThSort({
  label, col, sortBy, sortDir, onToggle, align = "left",
}: {
  label: string; col: SortKey; sortBy: SortKey; sortDir: SortDir;
  onToggle: (c: SortKey) => void; align?: "left" | "right";
}) {
  const active = sortBy === col;
  const arrow = active ? (sortDir === "asc" ? "↑" : "↓") : "";
  return (
    <th
      onClick={() => onToggle(col)}
      className={`cursor-pointer px-4 py-2 text-xs font-medium uppercase tracking-wide text-zinc-500 select-none hover:text-zinc-900 dark:hover:text-zinc-100 ${align === "right" ? "text-right" : "text-left"}`}
    >
      {label} <span className="text-zinc-400">{arrow}</span>
    </th>
  );
}

function StatusBadge({ status }: { status: Status }) {
  const styles: Record<Status, string> = {
    draft: "bg-zinc-100 text-zinc-700 dark:bg-zinc-800 dark:text-zinc-300",
    active: "bg-green-100 text-green-800 dark:bg-green-950 dark:text-green-300",
    inactive: "bg-amber-100 text-amber-800 dark:bg-amber-950 dark:text-amber-300",
    discontinued: "bg-red-100 text-red-800 dark:bg-red-950 dark:text-red-300",
  };
  return (
    <span className={`inline-block rounded px-2 py-0.5 text-xs ${styles[status]}`}>
      {STATUS_LABEL[status]}
    </span>
  );
}

function SkeletonRows() {
  return (
    <>
      {Array.from({ length: 5 }).map((_, i) => (
        <tr key={i}>
          <td colSpan={7} className="p-3">
            <div className="h-4 animate-pulse rounded bg-zinc-100 dark:bg-zinc-800" />
          </td>
        </tr>
      ))}
    </>
  );
}
