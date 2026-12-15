// Minya Service service worker — network-first for HTML (never stale build),
// cache-first for icons/manifest only. Versioned cache; bump on icon change.
const CACHE = 'minya-pwa-v3-20261215';
const ASSETS = ['./icon-192.png', './icon-512.png', './icon-maskable-512.png',
                './apple-touch-icon.png', './manifest.webmanifest'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(ASSETS)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (e) => {
  e.waitUntil(caches.keys()
    .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});

self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || url.origin !== self.location.origin) return;
  const isAsset = ASSETS.some((a) => url.pathname.endsWith(a.slice(1)));
  if (isAsset) {
    e.respondWith(caches.match(e.request).then((hit) => hit || fetch(e.request)));
    return;
  }
  // HTML and everything else: network first, cache only as offline fallback.
  e.respondWith(fetch(e.request).catch(() => caches.match(e.request)));
});

/* ===== Web Push: إشعارات التليفون من فوق حتى والتطبيق مقفول ===== */
self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (err) { d = { title: 'خدمات المنيا', body: e.data ? e.data.text() : '' }; }
  const title = d.title || 'خدمات المنيا — Minya Service';
  const opts = {
    body: d.body || '',
    icon: './icon-192.png',
    badge: './icon-192.png',
    dir: 'rtl', lang: 'ar',
    tag: d.tag || 'minya-notif',
    renotify: true,
    vibrate: [120, 60, 120],
    data: { url: d.url || './?push=1' },
  };
  e.waitUntil(self.registration.showNotification(title, opts));
});

self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const target = (e.notification.data && e.notification.data.url) || './?push=1';
  e.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((list) => {
      for (const c of list) {
        if ('focus' in c) { c.navigate(target).catch(() => {}); return c.focus(); }
      }
      return self.clients.openWindow(target);
    })
  );
});

self.addEventListener('pushsubscriptionchange', (e) => {
  /* الاشتراك اتجدد من المتصفح: التطبيق هيعيد الاشتراك والحفظ عند الفتح الجاي */
});
