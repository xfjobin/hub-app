// Hub service worker: keeps the app and the last data usable with no signal.
// Network first; the cached copy is only used when the network fails.
// Episode audio is cached by the page itself (cache "hub-media"), not here.
const V = 'hub-v3';

self.addEventListener('install', e => {
  e.waitUntil(caches.open(V).then(c => c.addAll(['./', 'manifest.webmanifest', 'icon-180.png', 'icon-512.png'])));
  self.skipWaiting();
});

self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(
    ks.filter(k => k.startsWith('hub-v') && k !== V).map(k => caches.delete(k)))));
  self.clients.claim();
});

self.addEventListener('fetch', e => {
  const r = e.request;
  if (r.method !== 'GET') return;
  const u = new URL(r.url);
  if (u.origin !== location.origin) return;
  if (u.pathname.endsWith('.mp3') || u.pathname.includes('/f/')) return;
  e.respondWith(
    fetch(r).then(res => {
      if (res.ok) { const cp = res.clone(); caches.open(V).then(c => c.put(r, cp)); }
      return res;
    }).catch(() => caches.match(r).then(m => {
      if (!m) return Response.error();
      if (!u.pathname.startsWith('/api/')) return m;
      // data from the cache: say so, so the page can show how old it is ("Updated 05:02")
      const h = new Headers(m.headers); h.set('X-Hub-Cached', '1');
      return new Response(m.body, {status: m.status, statusText: m.statusText, headers: h});
    }))
  );
});
