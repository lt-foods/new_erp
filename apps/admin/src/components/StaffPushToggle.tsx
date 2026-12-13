"use client";

// 手機通知開關：助理留言（指定／公告）或發互助時，手機跳通知（20261213000800 / 000900）。
// 推播由 mcp 函式送出（VAPID 跟會員推播同一組），service worker 在 public/staff-push-sw.js。
// iPhone 只有「加入主畫面」後從桌面圖示開啟才有推播（Safari 分頁裡 PushManager 不存在）。

import { useEffect, useState } from "react";
import { BASE_PATH } from "@/lib/basePath";
import { invokeEdge } from "@/lib/edgeInvoke";
import { getSupabase } from "@/lib/supabase";

const VAPID_PUBLIC_KEY =
  "BPu5IptVgyuZFTpZEMkP3CB9C-EDkd16kcGIY3cAMnM2VeqeixebwRm4r-giCPX9UeewLLHQgsVabx04Uxss-xE";
const SW_URL = `${BASE_PATH}/staff-push-sw.js`;
const SW_SCOPE = `${BASE_PATH}/`;

type State = "checking" | "unsupported" | "ios-home" | "denied" | "off" | "on" | "busy";

function keyBytes(b64: string): Uint8Array<ArrayBuffer> {
  const s = (b64 + "=".repeat((4 - (b64.length % 4)) % 4)).replace(/-/g, "+").replace(/_/g, "/");
  const raw = atob(s);
  const out = new Uint8Array(new ArrayBuffer(raw.length));
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

function isIos() {
  return /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
}
function isStandalone() {
  return window.matchMedia?.("(display-mode: standalone)").matches || (navigator as { standalone?: boolean }).standalone === true;
}

async function currentSub(): Promise<PushSubscription | null> {
  const reg = await navigator.serviceWorker.getRegistration(SW_SCOPE);
  return reg ? reg.pushManager.getSubscription() : null;
}

export default function StaffPushToggle({ compact = false }: { compact?: boolean }) {
  const [state, setState] = useState<State>("checking");
  const [msg, setMsg] = useState<string | null>(null);

  useEffect(() => {
    let alive = true;
    (async () => {
      const supported = "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
      if (!supported) return alive && setState(isIos() && !isStandalone() ? "ios-home" : "unsupported");
      if (Notification.permission === "denied") return alive && setState("denied");
      try {
        const sub = await currentSub();
        if (!sub) return alive && setState("off");
        // 伺服器那邊可能已經因為推不到而刪掉了
        const { data } = await getSupabase().rpc("rpc_staff_push_status", { p_endpoint: sub.endpoint });
        if (alive) setState((data as { subscribed?: boolean } | null)?.subscribed ? "on" : "off");
      } catch {
        if (alive) setState("off");
      }
    })();
    return () => {
      alive = false;
    };
  }, []);

  async function enable() {
    setState("busy");
    setMsg(null);
    try {
      const perm = await Notification.requestPermission();
      if (perm !== "granted") {
        setState(perm === "denied" ? "denied" : "off");
        return;
      }
      const reg = await navigator.serviceWorker.register(SW_URL, { scope: SW_SCOPE });
      await navigator.serviceWorker.ready;
      const sub =
        (await reg.pushManager.getSubscription()) ??
        (await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: keyBytes(VAPID_PUBLIC_KEY) }));
      const j = sub.toJSON() as { endpoint?: string; keys?: { p256dh?: string; auth?: string } };
      const { data, error } = await getSupabase().rpc("rpc_staff_push_subscribe", {
        p_endpoint: j.endpoint,
        p_p256dh: j.keys?.p256dh,
        p_auth: j.keys?.auth,
        p_user_agent: navigator.userAgent,
      });
      const err = error?.message ?? (data as { error?: string } | null)?.error;
      if (err) throw new Error(err);
      setState("on");
      setMsg("已開啟。助理留言或發互助時，這台裝置會跳通知。");
    } catch (e) {
      setState("off");
      setMsg(`開啟失敗：${e instanceof Error ? e.message : String(e)}`);
    }
  }

  async function disable() {
    setState("busy");
    setMsg(null);
    try {
      const sub = await currentSub();
      if (sub) {
        await getSupabase().rpc("rpc_staff_push_unsubscribe", { p_endpoint: sub.endpoint });
        await sub.unsubscribe();
      }
      setState("off");
    } catch (e) {
      setState("on");
      setMsg(`關閉失敗：${e instanceof Error ? e.message : String(e)}`);
    }
  }

  // 推一則給自己這台裝置（mcp 函式的 /push-test，用登入憑證驗身份）
  async function test() {
    setMsg("送出中…");
    try {
      const sub = await currentSub();
      const { data, error } = await invokeEdge<{ ok?: boolean; sent?: number; failed?: string[] }>(
        getSupabase(), "mcp/push-test", { endpoint: sub?.endpoint ?? null }, "測試通知送不出去",
      );
      if (error) return setMsg(`測試失敗：${error}`);
      setMsg(data?.ok
        ? "已送出，幾秒內手機應該會跳通知。沒跳的話，看一下手機的「設定 → 通知」有沒有允許這個 App。"
        : `推播服務拒收：${(data?.failed ?? []).join("；") || "原因不明"}。請按「關閉」再「開啟」一次。`);
    } catch (e) {
      setMsg(`測試失敗：${e instanceof Error ? e.message : String(e)}`);
    }
  }

  const hint: Record<State, string> = {
    checking: "檢查中…",
    unsupported: "這個瀏覽器不支援通知，請改用 Chrome、Edge 或手機。",
    "ios-home": "iPhone：先按 Safari 下面的「分享」→「加入主畫面」，再從桌面的圖示打開這一頁，才能開啟通知。",
    denied: "通知被封鎖了：到瀏覽器（或手機設定）的網站權限把通知改成「允許」，再回來按開啟。",
    off: "助理留言給你（或你這家店）、發公告、發互助時，手機跳通知。每台裝置要各自開一次。",
    on: "這台裝置已開啟通知。",
    busy: "處理中…",
  };

  return (
    <section className={`rounded-lg border border-zinc-200 dark:border-zinc-800 ${compact ? "p-3" : "space-y-2 p-4"}`}>
      <div className="flex items-center justify-between gap-3">
        <h2 className={compact ? "text-sm font-semibold" : "font-medium"}>📲 手機通知</h2>
        {state === "on" ? (
          <div className="flex gap-2">
            <button onClick={test} className="rounded-md bg-zinc-900 px-3 py-1 text-xs text-white dark:bg-zinc-100 dark:text-zinc-900">
              送測試通知
            </button>
            <button onClick={disable} className="rounded-md border border-zinc-300 px-3 py-1 text-xs dark:border-zinc-700">
              關閉
            </button>
          </div>
        ) : state === "off" || state === "busy" ? (
          <button
            onClick={enable}
            disabled={state === "busy"}
            className="rounded-md bg-zinc-900 px-3 py-1 text-xs text-white disabled:opacity-50 dark:bg-zinc-100 dark:text-zinc-900"
          >
            開啟
          </button>
        ) : null}
      </div>
      <p className="mt-1 text-[11px] leading-relaxed text-zinc-500">{msg ?? hint[state]}</p>
    </section>
  );
}
