"use client";

// 打開後台（或切回前景）就把 App 圖示上的紅色數字歸零：
// 清掉圖示，並通知 service worker 把計數歸零（public/staff-push-sw.js 收到推播時 +1）。
// 沒開通知（沒有 service worker）就什麼都不做。

import { useEffect } from "react";

export default function AppBadgeReset() {
  useEffect(() => {
    const reset = () => {
      if (document.visibilityState !== "visible") return;
      const nav = navigator as Navigator & { clearAppBadge?: () => Promise<void> };
      nav.clearAppBadge?.().catch(() => {});
      navigator.serviceWorker?.getRegistrations?.()
        .then((regs) => regs.forEach((r) => r.active?.postMessage({ type: "badge-reset" })))
        .catch(() => {});
    };
    reset();
    document.addEventListener("visibilitychange", reset);
    return () => document.removeEventListener("visibilitychange", reset);
  }, []);
  return null;
}
