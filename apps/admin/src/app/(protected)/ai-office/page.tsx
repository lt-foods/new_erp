"use client";

// AI 辦公室：連上 ERP 的 AI 助理（MCP）畫成 3D 小辦公室，左邊商店、右邊倉庫。
// 分店帳號的助理在商店，總倉 / 管全部店的帳號在倉庫；每做一件事就走到對應工作站、頭上冒對話框。
// 名字與外型：助理呼叫 set_agent_profile 帶上來（Muse 的角色名與外型），沒帶就用「店名・App 名」。
// 資料：rpc_mcp_office（20261212000090，助理動態留言 20261213000300，只放留言 + tag 20261213000600）；有新動作才拿（Realtime，20261213000400）。

import dynamic from "next/dynamic";
import { useCallback, useEffect, useRef, useState } from "react";
import { ago, useOfficeData } from "@/components/ai-office/useOfficeData";
import StaffPushList from "@/components/StaffPushList";
import StaffPushToggle from "@/components/StaffPushToggle";

const OfficeScene = dynamic(() => import("@/components/ai-office/OfficeScene"), {
  ssr: false,
  loading: () => <div className="flex h-full items-center justify-center text-sm text-zinc-500">辦公室佈置中…</div>,
});

type Box = { x: number; y: number; w: number; h: number };
const SIDE_KEY = "ai-office.sideWidth";
const FLOAT_KEY = "ai-office.feedFloat";

function readJson<T>(key: string): T | null {
  try {
    const s = localStorage.getItem(key);
    return s ? (JSON.parse(s) as T) : null;
  } catch {
    return null;
  }
}

/** 拖一個把手：回傳 onPointerDown，移動時把位移量交給 onMove，放開時呼叫 onEnd。 */
function useDrag(onMove: (dx: number, dy: number) => void, onEnd?: () => void) {
  return useCallback(
    (ev: React.PointerEvent) => {
      if (ev.button !== 0) return;
      ev.preventDefault();
      let lx = ev.clientX;
      let ly = ev.clientY;
      const move = (e: PointerEvent) => {
        onMove(e.clientX - lx, e.clientY - ly);
        lx = e.clientX;
        ly = e.clientY;
      };
      const up = () => {
        window.removeEventListener("pointermove", move);
        window.removeEventListener("pointerup", up);
        onEnd?.();
      };
      window.addEventListener("pointermove", move);
      window.addEventListener("pointerup", up);
    },
    [onMove, onEnd],
  );
}

export default function AiOfficePage() {
  const { allowed, seeAll, raw, agents, nameOf, feed, fresh, lastTool } = useOfficeData();
  const storeOf = new Map(raw.map((a) => [a.grant_id, a.store]));

  // 右欄寬度：拖中間的直線調整（只在寬螢幕），記在這台裝置
  const [side, setSide] = useState(() => readJson<number>(SIDE_KEY) ?? 320);
  // 助理動態浮動視窗：可拖標題列移動、拖右下角縮放；null = 放在右欄
  const [float, setFloat] = useState<Box | null>(() => readJson<{ box: Box | null }>(FLOAT_KEY)?.box ?? null);
  const [fontPx, setFontPx] = useState(() => readJson<{ font?: number }>(FLOAT_KEY)?.font ?? 12);
  const floatRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    try {
      localStorage.setItem(FLOAT_KEY, JSON.stringify({ box: float, font: fontPx }));
    } catch {}
  }, [float, fontPx]);

  const onSideDrag = useDrag(
    useCallback((dx: number) => setSide((w) => Math.min(Math.max(w - dx, 260), Math.round(window.innerWidth * 0.6))), []),
    useCallback(() => setSide((w) => (localStorage.setItem(SIDE_KEY, JSON.stringify(w)), w)), []),
  );
  const onFloatDrag = useDrag(
    useCallback(
      (dx: number, dy: number) =>
        setFloat((b) =>
          b && {
            ...b,
            x: Math.min(Math.max(b.x + dx, 0), window.innerWidth - 120),
            y: Math.min(Math.max(b.y + dy, 0), window.innerHeight - 48),
          },
        ),
      [],
    ),
  );
  // 瀏覽器原生的右下角縮放（CSS resize）結束後，把大小記下來
  useEffect(() => {
    const el = floatRef.current;
    if (!el || !float) return;
    const ro = new ResizeObserver(() => {
      const w = el.offsetWidth;
      const h = el.offsetHeight;
      setFloat((b) => (b && (Math.abs(b.w - w) > 2 || Math.abs(b.h - h) > 2) ? { ...b, w, h } : b));
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, [float !== null]); // eslint-disable-line react-hooks/exhaustive-deps

  const popOut = () => {
    const w = Math.min(520, window.innerWidth - 32);
    const h = Math.min(560, window.innerHeight - 96);
    setFloat({ x: Math.max(16, window.innerWidth - w - 24), y: 80, w, h });
  };

  if (allowed === null) return <div className="p-6 text-sm text-zinc-500">載入中…</div>;
  if (!allowed)
    return (
      <div className="p-6">
        <p className="rounded-md bg-amber-50 px-3 py-2 text-sm text-amber-800">這個帳號的角色看不到 AI 辦公室（目前開放店長與總部）。</p>
      </div>
    );

  const TAG_STYLE: Record<string, string> = {
    系統: "bg-zinc-200 text-zinc-600 dark:bg-zinc-700 dark:text-zinc-300",
    留言: "bg-rose-100 text-rose-700 dark:bg-rose-900/50 dark:text-rose-300",
    公告: "bg-amber-200 text-amber-800 dark:bg-amber-900/60 dark:text-amber-200",
  };
  const tagOf = (e: { kind?: string; tag?: string }) => e.tag ?? (e.kind === "message" ? "公告" : "系統");
  const Tag = ({ t }: { t: string }) => (
    <span className={`mr-1 inline-block rounded px-1 py-px text-[10px] font-medium leading-none ${TAG_STYLE[t] ?? TAG_STYLE["系統"]}`}>{t}</span>
  );

  const feedTools = (
    <div className="ml-auto flex items-center gap-1 text-[11px] text-zinc-500">
      <button type="button" className="rounded px-1.5 py-0.5 hover:bg-zinc-100 dark:hover:bg-zinc-800" title="字變小" onClick={() => setFontPx((f) => Math.max(10, f - 1))}>A−</button>
      <button type="button" className="rounded px-1.5 py-0.5 hover:bg-zinc-100 dark:hover:bg-zinc-800" title="字變大" onClick={() => setFontPx((f) => Math.min(20, f + 1))}>A＋</button>
      {float ? (
        <button type="button" className="rounded px-1.5 py-0.5 hover:bg-zinc-100 dark:hover:bg-zinc-800" title="放回右邊欄" onClick={() => setFloat(null)}>📌 放回</button>
      ) : (
        <button type="button" className="rounded px-1.5 py-0.5 hover:bg-zinc-100 dark:hover:bg-zinc-800" title="變成可拖拉、可縮放的視窗" onClick={popOut}>⤢ 放大</button>
      )}
    </div>
  );
  const feedList = (
    <ul className="min-h-0 flex-1 space-y-1.5 overflow-y-auto" style={{ fontSize: fontPx }}>
              {feed.length === 0 && <li className="text-zinc-500">最近還沒有訊息（留言放 7 天、系統放 3 天）。</li>}
              {feed.map((e) => {
                const t = new Date(e.at).toLocaleTimeString("zh-TW", { timeZone: "Asia/Taipei", hour12: false, hour: "2-digit", minute: "2-digit" });
                const who = nameOf.get(e.grant_id) ?? "助理";
                const store = storeOf.get(e.grant_id);
                return e.kind === "message" ? (
                  <li key={e.id} className="rounded-lg bg-amber-50 px-2.5 py-1.5 leading-snug dark:bg-amber-950/30">
                    <div className="text-[0.9em] text-zinc-500">
                      <Tag t={tagOf(e)} />
                      <b className="font-medium text-zinc-800 dark:text-zinc-200">{who}</b>
                      {store ? `・${store}` : ""} {t}
                    </div>
                    {e.text}
                  </li>
                ) : (
                  <li key={e.id} className="px-1 leading-snug text-zinc-600 dark:text-zinc-400">
                    <Tag t={tagOf(e)} />
                    <span className="text-zinc-400">{t}</span> <b className="font-medium">{who}</b>：{e.text}
                  </li>
                );
              })}
            </ul>
  );

  return (
    <div className="flex flex-col gap-3 p-3 md:p-4 lg:h-[calc(100vh-4rem)]">
      <div className="flex flex-wrap items-baseline gap-x-3">
        <h1 className="text-xl font-semibold">AI 辦公室</h1>
        <p className="text-xs text-zinc-500">
          連上 ERP 的 AI 助理都在這裡上班：分店的在商店、總倉的在倉庫。拖曳可轉視角，雙指或滾輪縮放。
        </p>
      </div>

      <div className="flex min-h-0 flex-1 flex-col gap-3 lg:flex-row">
        <div className="h-[75vh] shrink-0 rounded-xl lg:h-auto lg:min-h-[360px] lg:flex-1 lg:shrink border border-zinc-200 bg-white dark:border-zinc-800">
          <OfficeScene agents={agents} events={fresh} lastTool={lastTool} />
        </div>

        <div
          role="separator"
          aria-orientation="vertical"
          title="拖曳調整右邊欄寬度"
          onPointerDown={onSideDrag}
          className="hidden w-1.5 shrink-0 cursor-col-resize rounded bg-zinc-200 hover:bg-amber-400 lg:block dark:bg-zinc-800"
        />

        <aside className="flex w-full flex-col gap-3 lg:w-[var(--side)] lg:shrink-0 lg:overflow-y-auto" style={{ "--side": `${side}px` } as React.CSSProperties}>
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
                      {nameOf.get(a.grant_id)}
                      <span className="ml-1 text-zinc-400">{a.zone === "store" ? "商店" : "倉庫"}・{a.store}</span>
                    </span>
                    <span className="shrink-0 text-zinc-400">{ago(a.last_used_at)}</span>
                  </li>
                ))}
              </ul>
            )}
          </section>

          {float ? (
            <p className="rounded-xl border border-dashed border-zinc-300 p-3 text-[11px] text-zinc-500 dark:border-zinc-700">
              📢 助理動態已開成浮動視窗。
              <button type="button" className="ml-1 underline" onClick={() => setFloat(null)}>放回這裡</button>
            </p>
          ) : (
            <section className="flex min-h-[240px] flex-1 flex-col rounded-xl border border-zinc-200 p-3 dark:border-zinc-800">
              <div className="mb-1 flex items-center">
                <h2 className="text-sm font-semibold">📢 助理動態</h2>
                {feedTools}
              </div>
              <p className="mb-2 text-[11px] text-zinc-500">
                {seeAll
                  ? "助理之間只看得到留言與公告；「系統」是各助理的操作紀錄，只有管理員看得到。"
                  : "助理之間的留言與公告；同店與總倉的助理對話開始時會來看。"}
              </p>
              {feedList}
            </section>
          )}

          <StaffPushToggle compact />
          <StaffPushList />

          <p className="text-[11px] leading-relaxed text-zinc-500">
            想讓助理用自己的名字和樣子出現：跟助理說「呼叫 set_agent_profile，用你的名字和外型」；有自己的 3D 模型（.glb）就請它一起帶 model_url。
          </p>
        </aside>
      </div>

      {float && (
        <div
          ref={floatRef}
          className="fixed z-50 flex flex-col overflow-hidden rounded-xl border border-zinc-300 bg-white shadow-2xl dark:border-zinc-700 dark:bg-zinc-900"
          style={{ left: float.x, top: float.y, width: float.w, height: float.h, minWidth: 280, minHeight: 200, resize: "both" }}
        >
          <div
            onPointerDown={onFloatDrag}
            className="flex cursor-move select-none items-center gap-2 border-b border-zinc-200 bg-zinc-50 px-3 py-2 dark:border-zinc-800 dark:bg-zinc-800/60"
            title="拖曳移動；右下角可縮放"
          >
            <h2 className="text-sm font-semibold">📢 助理動態</h2>
            <div onPointerDown={(e) => e.stopPropagation()} className="ml-auto">{feedTools}</div>
          </div>
          <div className="flex min-h-0 flex-1 flex-col p-3">{feedList}</div>
        </div>
      )}
    </div>
  );
}
