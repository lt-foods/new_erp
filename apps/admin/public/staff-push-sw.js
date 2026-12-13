// 後台的手機通知（只處理推播，不攔任何網路請求）。
// 推播內容由 mcp 函式送出：{ title, body, tag, path }，path 相對於後台根目錄（例：ai-office/）。
self.addEventListener("install", function () { self.skipWaiting(); });
self.addEventListener("activate", function (e) { e.waitUntil(self.clients.claim()); });

// App 圖示上的紅色數字：收到一則 +1（存在 Cache 裡，service worker 被關掉也不會忘），
// 打開 App 時頁面送 {type:"badge-reset"} 歸零（components/AppBadgeReset.tsx）。
var BADGE_CACHE = "staff-push-badge";
var BADGE_KEY = "/__badge_count";
function readBadge() {
  return caches.open(BADGE_CACHE).then(function (c) { return c.match(BADGE_KEY); })
    .then(function (r) { return r ? r.text() : "0"; })
    .then(function (t) { var n = parseInt(t, 10); return isNaN(n) ? 0 : n; })
    .catch(function () { return 0; });
}
function writeBadge(n) {
  return caches.open(BADGE_CACHE).then(function (c) { return c.put(BADGE_KEY, new Response(String(n))); })
    .catch(function () {});
}
function showBadge(n) {
  try {
    if (n > 0 && self.navigator.setAppBadge) return self.navigator.setAppBadge(n).catch(function () {});
    if (self.navigator.clearAppBadge) return self.navigator.clearAppBadge().catch(function () {});
  } catch (_) {}
  return Promise.resolve();
}

self.addEventListener("push", function (event) {
  var d = {};
  try { d = event.data ? event.data.json() : {}; } catch (_) { d = { body: event.data ? event.data.text() : "" }; }
  var scope = self.registration.scope;
  var show = self.registration.showNotification(d.title || "團購 ERP", {
    body: d.body || "",
    tag: d.tag || undefined,
    icon: scope + "icons/android/launchericon-192x192.png",
    badge: scope + "icons/android/launchericon-96x96.png",
    data: { url: scope + (d.path || "") },
  });
  var badge = readBadge().then(function (n) { n = n + 1; return writeBadge(n).then(function () { return showBadge(n); }); });
  event.waitUntil(Promise.all([show, badge]));
});

self.addEventListener("message", function (event) {
  if (event.data && event.data.type === "badge-reset") {
    event.waitUntil(writeBadge(0).then(function () { return showBadge(0); }));
  }
});

self.addEventListener("notificationclick", function (event) {
  event.notification.close();
  var url = (event.notification.data && event.notification.data.url) || self.registration.scope;
  event.waitUntil(self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(function (list) {
    for (var i = 0; i < list.length; i++) {
      if (list[i].url.indexOf(self.registration.scope) === 0 && "focus" in list[i]) {
        return list[i].focus().then(function (c) { return c.navigate ? c.navigate(url) : c; });
      }
    }
    return self.clients.openWindow(url);
  }));
});
