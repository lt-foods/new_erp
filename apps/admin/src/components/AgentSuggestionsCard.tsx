"use client";

// 儀表板「待你確認」：系統每 30 分鐘自己掃出來、等店長說好的事（agent_suggestions，20261213000000）。
// 跟 AI 助理的 list_suggestions / decide_suggestion 是同一批、同一支決定函式 —— 誰先按都行，另一邊會看到已處理。
//
// - aid_surplus（今天總倉多派）：按「發到互助」→ 先預覽（真的跑一次再回滾）→ 確認才發。
// - pickup_reminder（貨到 3 天未取）：LINE 在後台還不能一次發，按「去取貨頁」或請 AI 助理發。
// 沒有權限（店員以下）或沒有建議就整張不顯示。

import Link from "next/link";
import { useEffect, useState } from "react";
import { getSupabase } from "@/lib/supabase";

type Item = { sku_id: number; item: string; qty: number };
type Suggestion = {
  id: number;
  kind: "aid_surplus" | "pickup_reminder";
  store_id: number;
  store: string;
  title: string;
  detail: { date?: string; items?: Item[]; total?: number; order_nos?: string[] };
  updated_at: string;
};
type Preview = { id: number; will_post: Item[]; skipped: { item?: string; reason: string }[] };

const SHOW = 5;

export default function AgentSuggestionsCard({ storeId }: { storeId: number | null }) {
  const [list, setList] = useState<Suggestion[] | null>(null);
  const [busy, setBusy] = useState<number | null>(null);
  const [preview, setPreview] = useState<Preview | null>(null);
  const [msg, setMsg] = useState<string | null>(null);
  const [all, setAll] = useState(false);

  const [tick, setTick] = useState(0);

  useEffect(() => {
    let alive = true;
    const fetchList = () =>
      getSupabase()
        .rpc("rpc_list_agent_suggestions", { p_store_id: storeId })
        .then(({ data, error }) => {
          if (!alive) return;
          setList(error || !data || data.error ? [] : (data.suggestions as Suggestion[]));
        });
    void fetchList();
    const t = setInterval(() => void fetchList(), 60_000);
    return () => {
      alive = false;
      clearInterval(t);
    };
  }, [storeId, tick]);

  async function decide(s: Suggestion, accept: boolean, confirm: boolean) {
    setBusy(s.id);
    setMsg(null);
    try {
      const { data, error } = await getSupabase().rpc("rpc_decide_agent_suggestion", {
        p_id: s.id, p_accept: accept, p_confirm: confirm,
      });
      if (error) {
        setMsg(`失敗：${error.message}`);
        return;
      }
      if (data?.error) {
        setMsg(data.message ?? `失敗：${data.error}`);
        return;
      }
      if (data?.preview) {
        setPreview({ id: s.id, will_post: data.will_post ?? [], skipped: data.skipped ?? [] });
        return;
      }
      setPreview(null);
      if (data?.already) setMsg(data.message);
      else if (!accept) setMsg("已略過");
      else if (data?.posted) setMsg(`已發到互助板 ${data.posted.length} 項`);
      setTick((n) => n + 1);
    } finally {
      setBusy(null);
    }
  }

  if (!list || list.length === 0) return null;
  const shown = all ? list : list.slice(0, SHOW);

  return (
    <section className="rounded-xl border border-amber-200 bg-amber-50/60 dark:border-amber-900/60 dark:bg-amber-950/20">
      <div className="flex items-center justify-between px-4 py-2.5">
        <h2 className="text-sm font-semibold">📋 待你確認 <span className="font-normal text-zinc-500">· 系統找到 {list.length} 件事</span></h2>
        <span className="hidden text-[11px] text-zinc-500 md:inline">AI 助理也看得到，誰先處理都可以</span>
      </div>
      {msg && <p className="px-4 pb-1 text-xs text-emerald-700 dark:text-emerald-400">{msg}</p>}
      <ul className="divide-y divide-amber-100 dark:divide-amber-900/40">
        {shown.map((s) => (
          <li key={s.id} className="px-4 py-3 text-sm">
            <div className="flex flex-wrap items-start justify-between gap-2">
              <div className="min-w-0">
                <span className="mr-1.5 rounded bg-white px-1.5 py-0.5 text-[11px] text-zinc-600 shadow-sm dark:bg-zinc-800 dark:text-zinc-300">
                  {s.store}
                </span>
                {s.kind === "aid_surplus" ? "🤝 " : "📣 "}
                {s.title}
              </div>
              <div className="flex shrink-0 gap-2">
                {s.kind === "aid_surplus" ? (
                  <button
                    disabled={busy === s.id}
                    onClick={() => void decide(s, true, false)}
                    className="rounded-md bg-emerald-600 px-2.5 py-1 text-xs font-medium text-white hover:bg-emerald-700 disabled:opacity-50"
                  >
                    發到互助…
                  </button>
                ) : (
                  <Link
                    href="/pickup"
                    className="rounded-md bg-emerald-600 px-2.5 py-1 text-xs font-medium text-white hover:bg-emerald-700"
                  >
                    去取貨頁
                  </Link>
                )}
                <button
                  disabled={busy === s.id}
                  onClick={() => void decide(s, false, true)}
                  className="rounded-md border border-zinc-300 bg-white px-2.5 py-1 text-xs text-zinc-600 hover:bg-zinc-50 disabled:opacity-50 dark:border-zinc-700 dark:bg-zinc-900 dark:text-zinc-300"
                >
                  略過
                </button>
              </div>
            </div>
            {s.kind === "aid_surplus" && s.detail.items && (
              <p className="mt-1 text-xs text-zinc-500">
                {s.detail.items.slice(0, 6).map((it) => `${it.item} ×${it.qty}`).join("、")}
                {s.detail.items.length > 6 ? ` 等 ${s.detail.items.length} 項` : ""}
              </p>
            )}
            {s.kind === "pickup_reminder" && (
              <p className="mt-1 text-xs text-zinc-500">
                也可以跟 AI 助理說「照系統建議提醒客人取貨」，它會先給你看要發給誰再發。
              </p>
            )}
            {preview?.id === s.id && (
              <div className="mt-2 rounded-lg border border-emerald-200 bg-white p-3 text-xs dark:border-emerald-900 dark:bg-zinc-900">
                {preview.will_post.length > 0 ? (
                  <>
                    <p className="mb-1 font-medium">會發到互助板（3 天後下架）：</p>
                    <ul className="mb-2 list-disc pl-4">
                      {preview.will_post.map((it) => <li key={it.sku_id}>{it.item} ×{it.qty}</li>)}
                    </ul>
                  </>
                ) : (
                  <p className="mb-2">現在沒有可以發的品項了。</p>
                )}
                {preview.skipped.length > 0 && (
                  <p className="mb-2 text-zinc-500">不會發：{preview.skipped.map((k) => `${k.item ?? ""} ${k.reason}`).join("；")}</p>
                )}
                <div className="flex gap-2">
                  {preview.will_post.length > 0 && (
                    <button
                      disabled={busy === s.id}
                      onClick={() => void decide(s, true, true)}
                      className="rounded-md bg-emerald-600 px-2.5 py-1 font-medium text-white hover:bg-emerald-700 disabled:opacity-50"
                    >
                      確認發出
                    </button>
                  )}
                  <button onClick={() => setPreview(null)} className="rounded-md border border-zinc-300 px-2.5 py-1 dark:border-zinc-700">
                    取消
                  </button>
                </div>
              </div>
            )}
          </li>
        ))}
      </ul>
      {list.length > SHOW && (
        <button onClick={() => setAll((v) => !v)} className="w-full border-t border-amber-100 py-2 text-xs text-zinc-500 dark:border-amber-900/40">
          {all ? "收起" : `還有 ${list.length - SHOW} 件，全部顯示`}
        </button>
      )}
    </section>
  );
}
