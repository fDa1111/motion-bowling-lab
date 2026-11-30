/* Motion Bowling Lab: offline shell, v10. Keep controller code up to date. */
const CACHE = 'motion-bowling-shell-v10';
const PREFIX = 'motion-bowling-shell-';
const ASSETS = [
  './', './index.html', './manifest.webmanifest', './icon.svg',
  './icon-192.png', './icon-512.png',
  './styles.css', './controller.mjs', './motion-core.mjs', './pwa.js', './vendor/jsQR.js', './qr-pairing.mjs',
  './styles.css?v=0.8', './controller.mjs?v=0.8',
  './motion-core.mjs?v=0.8', './pwa.js?v=0.8', './qr-pairing.mjs?v=0.8'
];
self.addEventListener('install', event => {
  event.waitUntil(caches.open(CACHE).then(cache => cache.addAll(ASSETS)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', event => {
  event.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(key => key.startsWith(PREFIX) && key !== CACHE)
      .map(key => caches.delete(key))))
    .then(() => self.clients.claim()));
});
self.addEventListener('message', event => {
  if (event.data?.type === 'SKIP_WAITING') self.skipWaiting();
});
self.addEventListener('fetch', event => {
  const request = event.request;
  if (request.method !== 'GET') return;
  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;
  if (request.mode === 'navigate') {
    event.respondWith(fetch(request).catch(async () =>
      (await caches.open(CACHE)).match('./index.html') || Response.error()));
    return;
  }
  const known = ASSETS.some(path => new URL(path, self.registration.scope).href === url.href);
  if (!known) return;
  event.respondWith(fetch(request).then(async response => {
    if (response.ok) {
      const cache = await caches.open(CACHE);
      await cache.put(request, response.clone());
    }
    return response;
  }).catch(() => caches.match(request)));
});
