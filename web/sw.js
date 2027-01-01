// Keeps the whole app on the phone, one version at a time, so it opens with no connection.
//
// The server writes its version into this file. A new build therefore changes these bytes, which is what
// makes the browser install it. All or nothing: a phone never runs new code against an old stylesheet.
const VERSION = '__VERSION__';
// Every app on this address shares one cache store, so the prefix marks which caches are ours to delete.
const CACHE = `timeslice-${VERSION}`;
const FILES = ['./', 'app.js', 'ui.js', 'metrics.js', 'search.js', 'sheets.js', 'feedback.js', 'style.css', 'manifest.webmanifest', 'icon-180.png', 'icon-192.png'];

self.addEventListener('install', e => e.waitUntil((async () => {
  const cache = await caches.open(CACHE);
  await cache.addAll(FILES.map(f => new Request(f, { cache: 'reload' })));
  await self.skipWaiting();
})()));

self.addEventListener('activate', e => e.waitUntil((async () => {
  for (const key of await caches.keys()) {
    if (key.startsWith('timeslice-') && key !== CACHE) await caches.delete(key);
  }
  await self.clients.claim();
})()));

// The server decides when, by the iPhone app's own rules, and sends the words. See Nudges.swift.
self.addEventListener('push', e => {
  const nudge = e.data?.json() ?? { title: 'Timeslice', body: '' };
  e.waitUntil(self.registration.showNotification(nudge.title, { body: nudge.body, tag: nudge.kind, renotify: true, icon: 'icon-192.png', data: nudge }));
});

// An iPhone web app gets no buttons on its notifications, so tapping one opens the same choices.
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const nudge = e.notification.data ?? {};
  e.waitUntil((async () => {
    const [open] = await self.clients.matchAll({ type: 'window' });
    if (!open) return self.clients.openWindow(`./?nudge=${nudge.kind}`);
    open.postMessage({ nudge: nudge.kind });
    return open.focus();
  })());
});

self.addEventListener('fetch', e => {
  const url = new URL(e.request.url);
  const scope = new URL(self.registration.scope).pathname;
  if (e.request.method !== 'GET' || url.origin !== location.origin
      || !url.pathname.startsWith(scope) || url.pathname.startsWith(`${scope}api/`)) return;
  e.respondWith((async () => {
    const cache = await caches.open(CACHE);
    const hit = await cache.match(e.request.mode === 'navigate' ? './' : e.request, { ignoreSearch: true });
    return hit ?? fetch(e.request);
  })());
});
