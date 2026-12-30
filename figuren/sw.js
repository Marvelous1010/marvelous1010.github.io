/* Figuren-Werkstatt 1.16: liegt ganz auf dem Gerät, neue Versionen kommen im Hintergrund */
const V = '1.16', LAGER = 'figuren-' + V, DATEIEN = ["./","manifest.webmanifest","icon-180.png","icon-192.png","icon-512.png","schrift/baloo2.woff2","schrift/nunito.woff2","schrift/pacifico.woff2","schrift/lilita.ttf","bilder/basteln-aac0be08.webp","bilder/beweglich-edc00329.webp","bilder/dinos-7bfc1397.webp","bilder/erfunden-aaaac86c.webp","bilder/fahrzeuge-de84532a.webp","bilder/fantasie-0a724dcb.webp","bilder/feste-2d275cb9.webp","bilder/laden-23ce0fcd.webp","bilder/meer-7281377a.webp","bilder/namen-76ae845c.webp","bilder/persoenlich-1d5bce39.webp","bilder/spiele-02b1320f.webp","bilder/tiere-5544f197.webp","bilder/welt-40b6cf8d.webp","bilder/zuhause-321cf5ad.webp"];
self.addEventListener('install', e => e.waitUntil(caches.open(LAGER).then(c => Promise.all(DATEIEN.map(async u => { const r = await fetch(new Request(u + (u.includes('?') ? '&' : '?') + 'v=' + V, { cache: 'reload' })); if (!r.ok) throw new Error(u + ' ' + r.status); await c.put(new URL(u, self.registration.scope).href, new Response(await r.blob(), { headers: { 'content-type': r.headers.get('content-type') || 'application/octet-stream' } })); })))));
self.addEventListener('activate', e => e.waitUntil(caches.keys().then(l => Promise.all(l.filter(n => n.startsWith('figuren-') && n !== LAGER).map(n => caches.delete(n)))).then(() => self.clients.claim())));
self.addEventListener('message', e => { if (e.data === 'los') self.skipWaiting(); });
self.addEventListener('fetch', e => {
  const q = e.request, u = new URL(q.url); if (q.method !== 'GET' || u.origin !== location.origin || !u.href.startsWith(self.registration.scope) || u.pathname.endsWith('/version.json')) return;
  const ziel = q.mode === 'navigate' ? new URL('./', self.registration.scope).href : u.origin + u.pathname;
  e.respondWith(caches.open(LAGER).then(c => c.match(ziel)).then(r => r || fetch(q)));
});
