"use client";

// 今日總倉多派 → 發到互助（互助交流板頁的「🚚 今日多派」）
//
// 清單 = rpc_aid_surplus_candidates：今天從總倉收進來、扣掉已承諾給客人與已掛在互助板上的量之後多出來的。
// 一律由店長勾選確認才發（rpc_aid_post_surplus），送出時 DB 會再算一次可發量，超過就跳過。
// AI 助理那邊是同一套（mcp 的 list_aid_surplus / post_aid_surplus），見 20261212000010。

import { useEffect, useState } from "react";
import { Modal } from "@/components/Modal";
import SpinButton from "@/components/SpinButton";
import { getSupabase } from "@/lib/supabase";

type Store = { id: number; name: string };
type Item = {
  sku_id: number;
  label: string;
  received_qty: number;
  on_hand: number;
  committed_qty: number;
  listed_qty: number;
  suggested_qty: number;
};

const ERRORS: Record<string, string> = {
  role_not_allowed: "這個帳號不能發（目前開放店長與總部）。",
  store_not_allowed: "這個帳號看不到這家店。",
};

export function AidSurplusModal({
  open,
  onClose,
  stores,
  defaultStoreId,
  onPosted,
}: {
  open: boolean;
  onClose: () => void;
  stores: Store[];
  defaultStoreId: number | null;
  onPosted: () => void;
}) {
  const [storeId, setStoreId] = useState<number | "">(defaultStoreId ?? "");
  const [items, setItems] = useState<Item[] | null>(null);
  const [qty, setQty] = useState<Record<number, string>>({});
  const [picked, setPicked] = useState<Record<number, boolean>>({});
  const [days, setDays] = useState("3");
  const [err, setErr] = useState<string | null>(null);
  const [result, setResult] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    if (!open || storeId === "") return;
    let alive = true;
    void getSupabase()
      .rpc("rpc_aid_surplus_candidates", { p_store_id: storeId })
      .then(({ data, error }) => {
        if (!alive) return;
        const r = data as { items?: Item[]; error?: string } | null;
        if (error || !r || r.error) {
          setErr(ERRORS[r?.error ?? ""] ?? "讀取失敗，請再試一次。");
          setItems([]);
          return;
        }
        const list = r.items ?? [];
        setErr(null);
        setItems(list);
        setQty(Object.fromEntries(list.map((i) => [i.sku_id, String(i.suggested_qty)])));
        setPicked(Object.fromEntries(list.map((i) => [i.sku_id, true])));
      });
    return () => {
      alive = false;
    };
  }, [open, storeId, tick]);

  async function submit() {
    if (storeId === "" || !items) return;
    const payload = items
      .filter((i) => picked[i.sku_id])
      .map((i) => ({ sku_id: i.sku_id, qty: Number(qty[i.sku_id]) }));
    if (payload.length === 0) { setErr("請至少勾一項"); return; }
    const bad = payload.find((p) => !Number.isFinite(p.qty) || p.qty <= 0);
    if (bad) { setErr("數量要大於 0"); return; }
    const over = items.find((i) => picked[i.sku_id] && Number(qty[i.sku_id]) > i.suggested_qty);
    if (over) { setErr(`「${over.label}」最多只能發 ${over.suggested_qty}`); return; }

    setBusy(true);
    setErr(null);
    const { data, error } = await getSupabase().rpc("rpc_aid_post_surplus", {
      p_store_id: storeId,
      p_items: payload,
      p_expires_days: Number(days) || 3,
    });
    setBusy(false);
    const r = data as { posted?: unknown[]; skipped?: { item?: string; reason: string }[]; error?: string } | null;
    if (error || !r || r.error) {
      setErr(ERRORS[r?.error ?? ""] ?? "發文失敗，請再試一次。");
      return;
    }
    const skipped = r.skipped ?? [];
    setResult(
      `已發 ${r.posted?.length ?? 0} 項到互助板` +
        (skipped.length ? `；${skipped.length} 項沒發：${skipped.map((s) => `${s.item ?? ""} ${s.reason}`).join("、")}` : "。"),
    );
    onPosted();
    setTick((n) => n + 1);
  }

  return (
    <Modal open={open} onClose={onClose} title="🚚 今日總倉多派 → 發到互助" maxWidth="max-w-3xl">
      <div className="flex flex-col gap-3 text-sm">
        <p className="rounded-md border border-amber-200 bg-amber-50/60 p-2 text-xs text-amber-900 dark:border-amber-900 dark:bg-amber-950/30 dark:text-amber-300">
          今天從總倉收進來的貨，扣掉已經答應給客人的量（與已經掛在互助板上的）之後多出來的。
          勾選確認後才會發到互助交流板，讓別家店認領。
        </p>

        {stores.length > 1 && (
          <label className="flex items-center gap-2">
            <span className="text-zinc-600 dark:text-zinc-400">門市</span>
            <select
              value={storeId}
              onChange={(e) => {
                setItems(null);
                setResult(null);
                setStoreId(e.target.value ? Number(e.target.value) : "");
              }}
              className="rounded-md border border-zinc-300 bg-white px-2 py-1 dark:border-zinc-700 dark:bg-zinc-900"
            >
              <option value="">選擇門市</option>
              {stores.map((s) => (
                <option key={s.id} value={s.id}>{s.name}</option>
              ))}
            </select>
          </label>
        )}

        {err && <div className="rounded-md border border-red-200 bg-red-50 p-2 text-xs text-red-800">{err}</div>}
        {result && <div className="rounded-md border border-emerald-200 bg-emerald-50 p-2 text-xs text-emerald-800">{result}</div>}

        {storeId === "" ? (
          <p className="text-zinc-500">請先選門市。</p>
        ) : items === null ? (
          <p className="text-zinc-500">讀取中…</p>
        ) : items.length === 0 ? (
          <p className="text-zinc-500">今天沒有多派的貨。</p>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-xs">
              <thead className="text-left text-zinc-500">
                <tr>
                  <th className="p-1" />
                  <th className="p-1">商品</th>
                  <th className="p-1 text-right">今天收到</th>
                  <th className="p-1 text-right">店內庫存</th>
                  <th className="p-1 text-right">已承諾</th>
                  <th className="p-1 text-right">已在互助</th>
                  <th className="p-1 text-right">要發幾件</th>
                </tr>
              </thead>
              <tbody>
                {items.map((i) => (
                  <tr key={i.sku_id} className="border-t border-zinc-100 dark:border-zinc-800">
                    <td className="p-1">
                      <input
                        type="checkbox"
                        checked={!!picked[i.sku_id]}
                        onChange={(e) => setPicked((p) => ({ ...p, [i.sku_id]: e.target.checked }))}
                      />
                    </td>
                    <td className="p-1">{i.label}</td>
                    <td className="p-1 text-right">{i.received_qty}</td>
                    <td className="p-1 text-right">{i.on_hand}</td>
                    <td className="p-1 text-right">{i.committed_qty}</td>
                    <td className="p-1 text-right">{i.listed_qty}</td>
                    <td className="p-1 text-right">
                      <input
                        type="number"
                        min={1}
                        max={i.suggested_qty}
                        value={qty[i.sku_id] ?? ""}
                        onChange={(e) => setQty((q) => ({ ...q, [i.sku_id]: e.target.value }))}
                        className="w-16 rounded border border-zinc-300 px-1 py-0.5 text-right dark:border-zinc-700 dark:bg-zinc-900"
                      />
                      <span className="ml-1 text-zinc-400">/ {i.suggested_qty}</span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}

        <div className="flex items-center justify-end gap-2">
          <label className="mr-auto flex items-center gap-1 text-xs text-zinc-600 dark:text-zinc-400">
            貼文
            <select
              value={days}
              onChange={(e) => setDays(e.target.value)}
              className="rounded border border-zinc-300 bg-white px-1 py-0.5 dark:border-zinc-700 dark:bg-zinc-900"
            >
              {["1", "2", "3", "5", "7"].map((d) => (
                <option key={d} value={d}>{d} 天</option>
              ))}
            </select>
            後下架
          </label>
          <button type="button" onClick={onClose} className="rounded-md border border-zinc-300 px-3 py-1.5 dark:border-zinc-700">
            關閉
          </button>
          <SpinButton
            type="button"
            onClick={submit}
            disabled={busy || !items || items.length === 0}
            className="rounded-md bg-amber-600 px-3 py-1.5 font-medium text-white hover:bg-amber-700 disabled:opacity-50"
          >
            {busy ? "發文中…" : "確認發到互助"}
          </SpinButton>
        </div>
      </div>
    </Modal>
  );
}
