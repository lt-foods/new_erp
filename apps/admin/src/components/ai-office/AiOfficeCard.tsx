"use client";

// 儀表板上的 AI 辦公室小卡：手機直式（商店 / 倉庫上下排），桌機橫式。
// 沒有權限或最近沒有助理連上來就整張不顯示。

import dynamic from "next/dynamic";
import Link from "next/link";
import { useOfficeData } from "./useOfficeData";

const OfficeScene = dynamic(() => import("./OfficeScene"), {
  ssr: false,
  loading: () => <div className="flex h-full items-center justify-center text-sm text-zinc-500">辦公室佈置中…</div>,
});

export default function AiOfficeCard() {
  const { allowed, agents, nameOf, feed, fresh, lastTool } = useOfficeData();
  if (!allowed || agents.length === 0) return null;

  return (
    <section className="overflow-hidden rounded-xl border border-zinc-200 bg-white dark:border-zinc-800 dark:bg-zinc-900">
      <div className="flex items-center justify-between px-4 py-2.5">
        <h2 className="text-sm font-semibold">🏢 AI 辦公室 <span className="font-normal text-zinc-500">· {agents.length} 位助理</span></h2>
        <Link href="/ai-office" className="text-xs text-zinc-500 hover:text-zinc-800 dark:hover:text-zinc-200">
          全螢幕 →
        </Link>
      </div>
      <div className="aspect-[3/4] w-full md:aspect-auto md:h-[440px]">
        <OfficeScene agents={agents} events={fresh} lastTool={lastTool} />
      </div>
      {feed.length > 0 && (
        <ul className="space-y-1 border-t border-zinc-100 px-4 py-2.5 text-xs dark:border-zinc-800">
          {feed.slice(0, 3).map((e) => (
            <li key={e.id} className="truncate">
              <span className="text-zinc-400">
                {new Date(e.at).toLocaleTimeString("zh-TW", { timeZone: "Asia/Taipei", hour12: false, hour: "2-digit", minute: "2-digit" })}
              </span>{" "}
              <b className="font-medium">{nameOf.get(e.grant_id) ?? "助理"}</b>：{e.text}
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}
