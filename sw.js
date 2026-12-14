// Minya Service service worker — network-first for HTML (never stale build),
// cache-first for icons/manifest only. Versioned cache; bump on icon change.
const CACHE = 'minya-pwa-v2-20261214';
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
