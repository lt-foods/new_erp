"use client";

// AI 辦公室：連上 ERP 的 AI 助理（MCP）畫成 3D 小辦公室，左邊商店、右邊倉庫。
// 分店帳號的助理在商店，總倉 / 管全部店的帳號在倉庫；每做一件事就走到對應工作站、頭上冒對話框。
// 名字與外型：助理呼叫 set_agent_profile 帶上來（Muse 的角色名與外型），沒帶就用「店名・App 名」。
// 資料：rpc_mcp_office（20261212000090），每 5 秒拿一次新動作。

import dynamic from "next/dynamic";
import { useEffect, useMemo, useRef, useState } from "react";
import { getSupabase } from "@/lib/supabase";
import type { OfficeAgent, OfficeEvent } from "@/components/ai-office/OfficeScene";

const OfficeScene = dynamic(() => import("@/components/ai-office/OfficeScene"), {
  ssr: false,
  loading: () => <div className="flex h-full items-center justify-center text-sm text-zinc-500">辦公室佈置中…</div>,
});

type RawAgent = {
  grant_id: number;
  label: string;
  client: string | null;
  agent_name: string | null;
  look: Record<string, string>;
  role: string;
  zone: "store" | "warehouse";
  store: string;
  staff: string | null;
  last_used_at: string;
};

const POLL_MS = 5000;

function ago(ts: string): string {
  const s = Math.max(0, (Date.now() - new Date(ts).getTime()) / 1000);
  if (s < 60) return "剛剛";
  if (s < 3600) return `${Math.floor(s / 60)} 分鐘前`;
  if (s < 86400) return `${Math.floor(s / 3600)} 小時前`;
  return `${Math.floor(s / 86400)} 天前`;
}

export default function AiOfficePage() {
  const [allowed, setAllowed] = useState<boolean | null>(null);
  const [raw, setRaw] = useState<RawAgent[]>([]);
  const [feed, setFeed] = useState<OfficeEvent[]>([]);
  const [fresh, setFresh] = useState<OfficeEvent[]>([]);
  const [lastTool, setLastTool] = useState<Record<number, string>>({});
  const sinceRef = useRef<number | null>(null);

  useEffect(() => {
    let alive = true;
    let timer: ReturnType<typeof setTimeout> | null = null;

    const poll = async () => {
      const first = sinceRef.current === null;
      const { data, error } = await getSupabase().rpc("rpc_mcp_office", { p_since_id: sinceRef.current });
      if (!alive) return;
      if (!error && data) {
        const d = data as { allowed: boolean; agents?: RawAgent[]; events?: OfficeEvent[] };
        setAllowed(d.allowed);
        if (d.allowed) {
          setRaw((prev) => (JSON.stringify(prev) === JSON.stringify(d.agents) ? prev : d.agents ?? []));
          const ev = d.events ?? [];
          if (ev.length) {
            sinceRef.current = ev[ev.length - 1].id;
            setFeed((f) => [...ev.slice().reverse(), ...f].slice(0, 80));
            setLastTool((m) => {
              const n = { ...m };
              ev.forEach((e) => (n[e.grant_id] = e.tool));
              return n;
            });
            // 第一次載入只讓兩分鐘內的動作冒泡，免得一打開全部人同時講話
            const cutoff = Date.now() - 2 * 60 * 1000;
            setFresh(first ? ev.filter((e) => new Date(e.at).getTime() > cutoff) : ev);
          } else if (first) {
            sinceRef.current = 0;
          }
        }
      }
      timer = setTimeout(poll, POLL_MS);
    };
    void poll();
    return () => {
      alive = false;
      if (timer) clearTimeout(timer);
    };
  }, []);

  const agents: OfficeAgent[] = useMemo(
    () =>
      raw.map((a) => ({
        grant_id: a.grant_id,
        name: a.agent_name || a.staff || `${a.store}・${a.client || a.label}`,
        zone: a.zone,
        store: a.store,
        look: a.look ?? {},
      })),
    [raw],
  );
  const nameOf = useMemo(() => new Map(agents.map((a) => [a.grant_id, a])), [agents]);

  if (allowed === null) return <div className="p-6 text-sm text-zinc-500">載入中…</div>;
  if (!allowed)
    return (
      <div className="p-6">
        <p className="rounded-md bg-amber-50 px-3 py-2 text-sm text-amber-800">這個帳號的角色看不到 AI 辦公室（目前開放店長與總部）。</p>
      </div>
    );

  return (
    <div className="flex h-[calc(100vh-4rem)] flex-col gap-3 p-3 md:p-4">
      <div className="flex flex-wrap items-baseline gap-x-3">
        <h1 className="text-xl font-semibold">AI 辦公室</h1>
        <p className="text-xs text-zinc-500">
          連上 ERP 的 AI 助理都在這裡上班：分店的在左邊商店、總倉的在右邊倉庫。拖曳可轉視角、滾輪縮放。
        </p>
      </div>

      <div className="flex min-h-0 flex-1 flex-col gap-3 lg:flex-row">
        <div className="min-h-[360px] flex-1 rounded-xl border border-zinc-200 bg-white dark:border-zinc-800">
          <OfficeScene agents={agents} events={fresh} lastTool={lastTool} />
        </div>

        <aside className="flex w-full flex-col gap-3 lg:w-80">
          <section className="rounded-xl border border-zinc-200 p-3 dark:border-zinc-800">
            <h2 className="mb-2 text-sm font-semibold">在線助理（{agents.length}）</h2>
            {agents.length === 0 ? (
              <p className="text-xs text-zinc-500">最近 30 天沒有助理連上來。到「AI 助理連接」把助理接上 ERP。</p>
            ) : (
              <ul className="max-h-48 space-y-1 overflow-y-auto text-xs">
                {raw.map((a) => (
                  <li key={a.grant_id} className="flex items-center justify-between gap-2">
                    <span className="truncate">
                      {a.look?.emoji ? `${a.look.emoji} ` : ""}
                      {nameOf.get(a.grant_id)?.name}
                      <span className="ml-1 text-zinc-400">{a.zone === "store" ? "商店" : "倉庫"}・{a.store}</span>
                    </span>
                    <span className="shrink-0 text-zinc-400">{ago(a.last_used_at)}</span>
                  </li>
                ))}
              </ul>
            )}
          </section>

          <section className="flex min-h-0 flex-1 flex-col rounded-xl border border-zinc-200 p-3 dark:border-zinc-800">
            <h2 className="mb-2 text-sm font-semibold">最近動作</h2>
            <ul className="min-h-0 flex-1 space-y-1.5 overflow-y-auto text-xs">
              {feed.length === 0 && <li className="text-zinc-500">24 小時內還沒有動作。</li>}
              {feed.map((e) => (
                <li key={e.id} className="leading-snug">
                  <span className="text-zinc-400">
                    {new Date(e.at).toLocaleTimeString("zh-TW", { timeZone: "Asia/Taipei", hour12: false, hour: "2-digit", minute: "2-digit" })}
                  </span>{" "}
                  <b className="font-medium">{nameOf.get(e.grant_id)?.name ?? "助理"}</b>：{e.text}
                </li>
              ))}
            </ul>
          </section>

          <p className="text-[11px] leading-relaxed text-zinc-500">
            想讓助理用自己的名字和樣子出現：跟助理說「呼叫 set_agent_profile，用你的名字和外型」。
          </p>
        </aside>
      </div>
    </div>
  );
}
