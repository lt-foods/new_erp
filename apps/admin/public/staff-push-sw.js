// 後台的手機通知（只處理推播，不攔任何網路請求）。
// 推播內容由 mcp 函式送出：{ title, body, tag, path }，path 相對於後台根目錄（例：ai-office/）。
self.addEventListener("install", function () { self.skipWaiting(); });
self.addEventListener("activate", function (e) { e.waitUntil(self.clients.claim()); });

self.addEventListener("push", function (event) {
  var d = {};
  try { d = event.data ? event.data.json() : {}; } catch (_) { d = { body: event.data ? event.data.text() : "" }; }
  var scope = self.registration.scope;
  event.waitUntil(self.registration.showNotification(d.title || "團購 ERP", {
    body: d.body || "",
    tag: d.tag || undefined,
    icon: scope + "icons/android/launchericon-192x192.png",
    badge: scope + "icons/android/launchericon-96x96.png",
    data: { url: scope + (d.path || "") },
  }));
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
