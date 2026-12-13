"use client";

// 已開手機通知的人（rpc_staff_push_list，20261213001100）：一列一台裝置。
// 管理員看全部；其他人只看跟自己管的店有交集的人。

import { useEffect, useState } from "react";
import { ago } from "@/components/ai-office/useOfficeData";
import { getSupabase } from "@/lib/supabase";

type Device = {
  id: number;
  is_me: boolean;
  name: string;
  agent: string | null;
  store: string;
  device: string;
  created_at: string;
  last_ok_at: string | null;
};

export default function StaffPushList() {
  const [rows, setRows] = useState<Device[] | null>(null);

  useEffect(() => {
    let alive = true;
    const load = async () => {
      const { data } = await getSupabase().rpc("rpc_staff_push_list");
      const d = data as { allowed?: boolean; devices?: Device[] } | null;
      if (alive) setRows(d?.allowed ? d.devices ?? [] : []);
    };
    load();
    const t = setInterval(load, 60_000);
    return () => {
      alive = false;
      clearInterval(t);
    };
  }, []);

  if (rows === null) return null;
  const people = new Set(rows.map((r) => `${r.name}|${r.store}`)).size;

  return (
    <section className="rounded-xl border border-zinc-200 p-3 dark:border-zinc-800">
      <h2 className="mb-2 text-sm font-semibold">
        📲 已開通知（{people} 人・{rows.length} 台）
      </h2>
      {rows.length === 0 ? (
        <p className="text-xs text-zinc-500">還沒有人開啟手機通知。</p>
      ) : (
        <ul className="max-h-40 space-y-1 overflow-y-auto text-xs">
          {rows.map((r) => (
            <li key={r.id} className="flex items-center justify-between gap-2">
              <span className="truncate">
                {r.name}
                {r.agent && r.agent !== r.name ? <span className="text-zinc-400">（{r.agent}）</span> : null}
                {r.is_me ? <span className="ml-1 text-zinc-400">你</span> : null}
                <span className="ml-1 text-zinc-400">
                  {r.store}・{r.device}
                </span>
              </span>
              <span className="shrink-0 text-zinc-400" title={`開啟：${new Date(r.created_at).toLocaleString("zh-TW")}`}>
                {r.last_ok_at ? `收到 ${ago(r.last_ok_at)}` : `開啟 ${ago(r.created_at)}`}
              </span>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}
