"use client";

import { useEffect, useRef } from "react";

/**
 * 點圖放大的黑底大圖：兩指縮放、點兩下放大／還原、放大後單指拖動。
 *
 * 會員站的 viewport 設了 maximumScale: 1（整站不讓瀏覽器縮放），
 * 所以放大只能自己做；手勢全部掛在整個黑底上（手指落在圖外也能縮放），
 * transform 直接寫 style、不走 React state，拖動才不會卡。
 *
 * 關閉：✕，或沒放大時點黑底。放大時點黑底不關（常常是拖完手指剛好落在外面）。
 */
const MAX_SCALE = 5;
const DOUBLE_TAP_SCALE = 2.5;

export default function ImageZoomViewer({ src, onClose }: { src: string; onClose: () => void }) {
  const wrapRef = useRef<HTMLDivElement | null>(null);
  const imgRef = useRef<HTMLImageElement | null>(null);
  const onCloseRef = useRef(onClose);
  useEffect(() => {
    onCloseRef.current = onClose;
  }, [onClose]);

  useEffect(() => {
    const wrap = wrapRef.current;
    const img = imgRef.current;
    if (!wrap || !img) return;

    let s = 1;
    let tx = 0;
    let ty = 0;

    const apply = (animate: boolean) => {
      img.style.transition = animate ? "transform 0.2s ease-out" : "none";
      img.style.transform = `translate3d(${tx}px, ${ty}px, 0) scale(${s})`;
    };

    // 圖片沒變形時的中心點（getBoundingClientRect 已含目前的位移／縮放）
    const baseCenter = () => {
      const r = img.getBoundingClientRect();
      return { x: r.left + r.width / 2 - tx, y: r.top + r.height / 2 - ty };
    };
    const baseSize = () => {
      const r = img.getBoundingClientRect();
      return { w: r.width / s, h: r.height / s };
    };

    const clamp = () => {
      if (s <= 1.01) {
        s = 1;
        tx = 0;
        ty = 0;
        return;
      }
      const { w, h } = baseSize();
      const maxX = Math.max(0, (w * s - window.innerWidth) / 2);
      const maxY = Math.max(0, (h * s - window.innerHeight) / 2);
      tx = Math.min(maxX, Math.max(-maxX, tx));
      ty = Math.min(maxY, Math.max(-maxY, ty));
    };

    // 以螢幕上的 (px, py) 為中心縮放到 next
    const zoomAt = (next: number, px: number, py: number) => {
      const c0 = baseCenter();
      const cx = (px - c0.x - tx) / s;
      const cy = (py - c0.y - ty) / s;
      s = next;
      tx = px - c0.x - s * cx;
      ty = py - c0.y - s * cy;
    };

    let mode: "none" | "pan" | "pinch" = "none";
    let startS = 1;
    let startTx = 0;
    let startTy = 0;
    let startX = 0;
    let startY = 0;
    let startDist = 1;
    let pinchCx = 0; // 捏合中心對應到的圖內座標（相對中心、未縮放）
    let pinchCy = 0;
    let moved = false;
    let gestured = false; // 這一輪碰觸有縮放/拖動過 → 吞掉之後的 click
    let lastTapAt = 0;
    let lastTapX = 0;
    let lastTapY = 0;

    const dist = (t: TouchList) =>
      Math.hypot(t[0].clientX - t[1].clientX, t[0].clientY - t[1].clientY) || 1;

    const onStart = (e: TouchEvent) => {
      if (e.touches.length === 2) {
        mode = "pinch";
        gestured = true;
        startS = s;
        startDist = dist(e.touches);
        const mx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
        const my = (e.touches[0].clientY + e.touches[1].clientY) / 2;
        const c0 = baseCenter();
        pinchCx = (mx - c0.x - tx) / s;
        pinchCy = (my - c0.y - ty) / s;
      } else if (e.touches.length === 1) {
        mode = "pan";
        moved = false;
        if (e.timeStamp - lastTapAt > 400) gestured = false;
        startX = e.touches[0].clientX;
        startY = e.touches[0].clientY;
        startTx = tx;
        startTy = ty;
      }
    };

    const onMove = (e: TouchEvent) => {
      if (e.cancelable) e.preventDefault(); // 不讓底下頁面跟著捲
      if (mode === "pinch" && e.touches.length >= 2) {
        const mx = (e.touches[0].clientX + e.touches[1].clientX) / 2;
        const my = (e.touches[0].clientY + e.touches[1].clientY) / 2;
        const next = Math.min(MAX_SCALE, Math.max(0.8, (startS * dist(e.touches)) / startDist));
        const c0 = baseCenter();
        s = next;
        tx = mx - c0.x - s * pinchCx;
        ty = my - c0.y - s * pinchCy;
        apply(false);
      } else if (mode === "pan" && e.touches.length === 1) {
        const dx = e.touches[0].clientX - startX;
        const dy = e.touches[0].clientY - startY;
        if (Math.abs(dx) > 6 || Math.abs(dy) > 6) moved = true;
        if (s > 1 && moved) {
          gestured = true;
          tx = startTx + dx;
          ty = startTy + dy;
          apply(false);
        }
      }
    };

    const onEnd = (e: TouchEvent) => {
      if (mode === "pinch") {
        if (e.touches.length === 1) {
          // 放開一指 → 改成以剩下那指拖動
          mode = "pan";
          moved = true;
          startX = e.touches[0].clientX;
          startY = e.touches[0].clientY;
          startTx = tx;
          startTy = ty;
          return;
        }
        mode = "none";
        clamp();
        apply(true);
        return;
      }
      if (mode === "pan" && e.touches.length === 0) {
        mode = "none";
        if (!moved) {
          const t = e.changedTouches[0];
          const isDouble =
            e.timeStamp - lastTapAt < 300 &&
            Math.abs(t.clientX - lastTapX) < 30 &&
            Math.abs(t.clientY - lastTapY) < 30;
          if (isDouble) {
            lastTapAt = 0;
            gestured = true;
            if (s > 1) {
              s = 1;
              tx = 0;
              ty = 0;
            } else {
              zoomAt(DOUBLE_TAP_SCALE, t.clientX, t.clientY);
              clamp();
            }
            apply(true);
            if (e.cancelable) e.preventDefault(); // 擋掉 iOS 第二下的 click
            return;
          }
          lastTapAt = e.timeStamp;
          lastTapX = t.clientX;
          lastTapY = t.clientY;
        } else {
          clamp();
          apply(true);
        }
      }
    };

    // 桌機：滾輪縮放、雙擊放大
    const onWheel = (e: WheelEvent) => {
      e.preventDefault();
      const next = Math.min(MAX_SCALE, Math.max(1, s * Math.exp(-e.deltaY * 0.002)));
      zoomAt(next, e.clientX, e.clientY);
      clamp();
      apply(false);
    };
    const onDblClick = (e: MouseEvent) => {
      if (s > 1) {
        s = 1;
        tx = 0;
        ty = 0;
      } else {
        zoomAt(DOUBLE_TAP_SCALE, e.clientX, e.clientY);
        clamp();
      }
      apply(true);
    };

    // 點黑底關閉：只在沒放大、也不是剛做完手勢時；點圖本身不關
    const onClick = (e: MouseEvent) => {
      if (gestured || s > 1) return;
      if (e.target === img) return;
      onCloseRef.current();
    };

    const onResize = () => {
      clamp();
      apply(false);
    };

    wrap.addEventListener("touchstart", onStart, { passive: true });
    wrap.addEventListener("touchmove", onMove, { passive: false });
    wrap.addEventListener("touchend", onEnd, { passive: false });
    wrap.addEventListener("touchcancel", onEnd, { passive: false });
    wrap.addEventListener("wheel", onWheel, { passive: false });
    img.addEventListener("dblclick", onDblClick);
    wrap.addEventListener("click", onClick);
    window.addEventListener("resize", onResize);
    return () => {
      wrap.removeEventListener("touchstart", onStart);
      wrap.removeEventListener("touchmove", onMove);
      wrap.removeEventListener("touchend", onEnd);
      wrap.removeEventListener("touchcancel", onEnd);
      wrap.removeEventListener("wheel", onWheel);
      img.removeEventListener("dblclick", onDblClick);
      wrap.removeEventListener("click", onClick);
      window.removeEventListener("resize", onResize);
    };
  }, [src]);

  return (
    <div
      ref={wrapRef}
      className="fixed inset-0 z-[60] flex items-center justify-center overflow-hidden bg-black/90"
      style={{ touchAction: "none" }}
    >
      {/* eslint-disable-next-line @next/next/no-img-element */}
      <img
        ref={imgRef}
        src={src}
        alt=""
        draggable={false}
        className="max-h-[90vh] max-w-[94vw] select-none object-contain"
        style={{ transformOrigin: "center center", willChange: "transform" }}
      />
      <button
        type="button"
        aria-label="關閉"
        onClick={(e) => {
          e.stopPropagation();
          onClose();
        }}
        className="absolute right-4 flex h-9 w-9 items-center justify-center rounded-full bg-white/15 text-[20px] text-white backdrop-blur"
        style={{ top: "calc(env(safe-area-inset-top) + 12px)" }}
      >
        ✕
      </button>
      <div
        className="pointer-events-none absolute inset-x-0 text-center text-[12px] text-white/60"
        style={{ bottom: "calc(env(safe-area-inset-bottom) + 16px)" }}
      >
        兩指可放大・點兩下放大／還原
      </div>
    </div>
  );
}
