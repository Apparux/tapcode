// Tap-Code 網頁版（Flutter）的 service worker：只管系統推送（Web Push）與點通知回到會話，跟 React 網頁端的 web/public/sw.js 同一套
// 寫法（推送的內容、主畫面圖示上的數字、重新訂閱、點通知），不做離線殼、不攔請求（頁面的檔案照後端的快取規則，見
// server/src/app_site.rs）。
// 檔名、作用範圍跟 React 那一支一樣（`/sw.js`、整個網站）：以後同一個網址換成 Flutter 網頁版時，瀏覽器比對 sw.js 的內容換成這一支，
// 啟用時清掉 React 那一支存的頁面與分塊（tap-code-shell-v1、tap-code-assets-v1：它把 /assets/ 當成不會變的檔，Flutter 的 assets/ 檔名
// 不帶雜湊，留著會一直讀到舊的那一份）。

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) =>
  event.waitUntil(
    (async () => {
      try {
        for (const name of await caches.keys()) {
          if (name.startsWith('tap-code-') || name.startsWith('flutter-')) {
            await caches.delete(name).catch(() => {});
            continue;
          }
          // 清理其他殘留快取中指向已退役 /manage/ 與 /api/frontend/ 路徑的條目，避免舊管理頁長期殘留。
          try {
            const cache = await caches.open(name);
            for (const req of await cache.keys()) {
              try {
                const rawPath = new URL(req.url).pathname;
                let decoded = rawPath;
                try {
                  decoded = decodeURIComponent(rawPath);
                } catch {}
                const segments = decoded
                  .replace(/\\/g, '/')
                  .split('/')
                  .filter((seg) => seg && seg !== '.');
                const first = (segments[0] || '').toLowerCase();
                const second = (segments[1] || '').toLowerCase();
                if (first === 'manage' || (first === 'api' && second === 'frontend')) {
                  await cache.delete(req);
                }
              } catch {}
            }
          } catch {}
        }
      } catch {}
      await self.clients.claim();
    })(),
  ),
);

// 後端推來的通知（內容由瀏覽器解密）：{title, body, tag, url, badge?, at}（server/src/push.rs 的 Message）。
// 每一則都要顯示：iPhone 規定推送一定要有通知，不顯示會被取消訂閱。
// 同一個會話用同一個 tag，新的通知取代舊的、照樣提醒。
self.addEventListener('push', (event) => {
  let data = {};
  try {
    data = event.data ? event.data.json() : {};
  } catch {
    data = { body: event.data ? event.data.text() : '' };
  }
  if (!data || typeof data !== 'object') data = {};
  const text = (value) => (typeof value === 'string' ? value : '');
  const options = {
    body: text(data.body),
    icon: '/icons/icon-192.png',
    data: { url: text(data.url) || '/' },
  };
  if (text(data.tag)) Object.assign(options, { tag: data.tag, renotify: true });
  if (typeof data.at === 'number') options.timestamp = data.at;
  // 主畫面圖示上的數字：卡在你身上的會話數（沒有這個欄位時不動）。不支援或不允許時略過，不能因此擋掉通知。
  const badge = async () => {
    if (typeof data.badge !== 'number') return;
    if (data.badge > 0) await self.navigator.setAppBadge?.(data.badge);
    else await self.navigator.clearAppBadge?.();
  };
  event.waitUntil(
    Promise.all([
      self.registration.showNotification(text(data.title) || 'Tap-Code', options),
      badge().catch(() => {}),
    ]),
  );
});

// 推送服務換了訂閱：用同樣的設定重新訂閱，再請開著的頁面交給後端（後端的憑據只在頁面裡）。沒有頁面開著時，下次打開會補交。
self.addEventListener('pushsubscriptionchange', (event) => {
  event.waitUntil(
    (async () => {
      const options = event.oldSubscription?.options;
      if (options) await self.registration.pushManager.subscribe(options).catch(() => {});
      const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
      for (const client of windows) client.postMessage({ type: 'push-renew' });
    })(),
  );
});

// 點通知：回到已開啟的頁面並切到該會話（頁面聽 `open`，見 app/lib/state/web_push.dart）；沒有頁面時開新視窗（網址是
// `/#/s/<會話>`，頁面打開時照它打開那個會話）。
self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const url = new URL(event.notification.data?.url || '/', self.location.origin).href;
  event.waitUntil(
    (async () => {
      const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
      const existing = windows.find((client) => new URL(client.url).origin === self.location.origin);
      if (existing) {
        await existing.focus();
        existing.postMessage({ type: 'open', url });
        return;
      }
      await self.clients.openWindow(url);
    })(),
  );
});
