"use client";

// AI 辦公室的資料：rpc_mcp_office（20261212000090），只拿上次之後的新動作。
// 不再每 5 秒問：訂閱 ai_office_pings（20261213000400，有新動作才變）的 Realtime 變動，收到才拿；
// 另外每 60 秒補問一次，免得 Realtime 斷線時畫面停住。/ai-office 整頁與儀表板的小卡共用。

import { useEffect, useMemo, useRef, useState } from "react";
import { getSupabase } from "@/lib/supabase";
import type { OfficeAgent, OfficeEvent } from "./OfficeScene";

export type RawAgent = {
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

const FALLBACK_MS = 60_000;

export function useOfficeData() {
  const [allowed, setAllowed] = useState<boolean | null>(null);
  const [seeAll, setSeeAll] = useState(false);
  const [raw, setRaw] = useState<RawAgent[]>([]);
  const [feed, setFeed] = useState<OfficeEvent[]>([]);
  const [fresh, setFresh] = useState<OfficeEvent[]>([]);
  const [lastTool, setLastTool] = useState<Record<number, string>>({});
  const sinceRef = useRef<number | null>(null);

  useEffect(() => {
    let alive = true;
    let timer: ReturnType<typeof setTimeout> | null = null;
    let busy = false;
    let again = false;

    const poll = async () => {
      // 同時只跑一趟；跑的時候又來通知就跑完再補一趟
      if (busy) {
        again = true;
        return;
      }
      busy = true;
      if (timer) clearTimeout(timer);
      const first = sinceRef.current === null;
      const { data, error } = await getSupabase().rpc("rpc_mcp_office", { p_since_id: sinceRef.current });
      if (!alive) return;
      if (!error && data) {
        const d = data as { allowed: boolean; see_all?: boolean; agents?: RawAgent[]; events?: OfficeEvent[] };
        setAllowed(d.allowed);
        setSeeAll(!!d.see_all);
        if (!d.allowed) return; // 角色看不到就不用一直問
        setRaw((prev) => (JSON.stringify(prev) === JSON.stringify(d.agents) ? prev : d.agents ?? []));
        const ev = d.events ?? [];
        if (ev.length) {
          sinceRef.current = ev[ev.length - 1].id;
          setFeed((f) => [...ev.slice().reverse(), ...f].slice(0, 200));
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
      } else if (first) {
        setAllowed(false);
      }
      busy = false;
      if (again) {
        again = false;
        void poll();
        return;
      }
      timer = setTimeout(poll, FALLBACK_MS);
    };
    void poll();
    const sb = getSupabase();
    const channel = sb
      .channel("ai-office-pings")
      .on("postgres_changes", { event: "*", schema: "public", table: "ai_office_pings" }, () => void poll())
      .subscribe();
    return () => {
      alive = false;
      if (timer) clearTimeout(timer);
      void sb.removeChannel(channel);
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
  const nameOf = useMemo(() => new Map(agents.map((a) => [a.grant_id, a.name])), [agents]);

  return { allowed, seeAll, raw, agents, nameOf, feed, fresh, lastTool };
}

export function ago(ts: string): string {
  const s = Math.max(0, (Date.now() - new Date(ts).getTime()) / 1000);
  if (s < 60) return "剛剛";
  if (s < 3600) return `${Math.floor(s / 60)} 分鐘前`;
  if (s < 86400) return `${Math.floor(s / 3600)} 小時前`;
  return `${Math.floor(s / 86400)} 天前`;
}
