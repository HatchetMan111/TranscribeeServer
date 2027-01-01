/* Transcribee Service Worker (vom Installer aus diesem Template erzeugt).
 *
 * Die App ist online-only: Transkription, Login und Bearbeitung brauchen den
 * Server. Offline bleibt nur die App-Shell verfügbar und zeigt eine klare
 * Offline-Meldung (kein Fake-Offline, keine gecachten API-/Mediendaten).
 */
const CACHE_NAME = 'transcribee-shell-__CACHE_VERSION__';
const CORE_ASSETS = [
  '/',
  '/manifest.webmanifest',
  '/favicon.svg',
  '/favicon.ico',
  '/icons/icon-192.png',
  '/icons/icon-512.png',
  '/icons/icon-maskable-512.png',
  '/icons/apple-touch-icon-180.png',
];

const OFFLINE_FALLBACK =
  '<!doctype html><html lang="de"><head><meta charset="utf-8">' +
  '<meta name="viewport" content="width=device-width, initial-scale=1">' +
  '<title>Transcribee – offline</title>' +
  '<style>body{margin:0;min-height:100vh;display:flex;align-items:center;' +
  'justify-content:center;background:#171717;color:#fff;font:16px/1.5 system-ui,sans-serif}' +
  'main{max-width:28rem;padding:2rem;text-align:center}h1{font-size:1.25rem}' +
  'a{color:#ffd468}</style></head><body><main>' +
  '<h1>Offline</h1><p>Keine Verbindung zum Transcribee-Server. Transkription und ' +
  'Bearbeitung brauchen eine Verbindung – bitte Netzwerk prüfen und die Seite neu laden.</p>' +
  '<p><a href="/">Erneut versuchen</a></p></main></body></html>';

async function precacheShell() {
  const cache = await caches.open(CACHE_NAME);

  await Promise.all(CORE_ASSETS.map(async (url) => {
    try {
      const response = await fetch(url, { cache: 'no-store' });
      if (response.ok) await cache.put(url, response);
    } catch (_error) {
      // Einzelne optionale Dateien (z. B. favicon.ico) dürfen fehlen.
    }
  }));

  try {
    const response = await fetch('/', { cache: 'no-store' });
    if (!response.ok) return;
    const html = await response.text();
    await cache.put('/', new Response(html, {
      status: 200,
      headers: { 'Content-Type': 'text/html; charset=utf-8' },
    }));

    const assets = new Set();
    for (const match of html.matchAll(/(?:src|href)="(\/assets\/[^"]+)"/g)) {
      assets.add(match[1]);
    }

    await Promise.all([...assets].map(async (url) => {
      try {
        const assetResponse = await fetch(url, { cache: 'no-store' });
        if (!assetResponse.ok) return;
        await cache.put(url, assetResponse.clone());
        if (url.endsWith('.css')) {
          const css = await assetResponse.text();
          for (const fontMatch of css.matchAll(/url\((['"]?)(\/assets\/[^)'"]+)\1\)/g)) {
            try {
              const fontResponse = await fetch(fontMatch[2], { cache: 'no-store' });
              if (fontResponse.ok) await cache.put(fontMatch[2], fontResponse);
            } catch (_error) {
              // Fehlende Font-Datei blockiert die Shell nicht.
            }
          }
        }
      } catch (_error) {
        // Shell bleibt nutzbar, auch wenn ein Chunk nicht geladen werden konnte.
      }
    }));
  } catch (_error) {
    // Offline-Fallback unten greift, falls beim Precaching kein Netz da ist.
  }
}

self.addEventListener('install', (event) => {
  event.waitUntil(precacheShell().then(() => self.skipWaiting()));
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(
        keys.filter((key) => key !== CACHE_NAME).map((key) => caches.delete(key)),
      ))
      .then(() => self.clients.claim()),
  );
});

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') return;

  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;

  // API- und Mediendaten werden nie gecacht (Auth-Tokens, personenbezogene Daten).
  if (url.pathname.startsWith('/api/') || url.pathname.startsWith('/media/')) return;

  if (request.mode === 'navigate') {
    event.respondWith(
      fetch(request)
        .then((response) => {
          if (response.ok) {
            const copy = response.clone();
            caches.open(CACHE_NAME)
              .then((cache) => cache.put('/', copy))
              .catch(() => {});
          }
          return response;
        })
        .catch(async () => {
          const cached = await caches.match('/');
          if (cached) return cached;
          return new Response(OFFLINE_FALLBACK, {
            status: 200,
            headers: { 'Content-Type': 'text/html; charset=utf-8' },
          });
        }),
    );
    return;
  }

  if (url.pathname.startsWith('/assets/')
      || url.pathname.startsWith('/icons/')
      || url.pathname === '/favicon.svg'
      || url.pathname === '/favicon.ico'
      || url.pathname === '/manifest.webmanifest') {
    event.respondWith(
      caches.match(request).then((cached) => {
        if (cached) return cached;
        return fetch(request).then((response) => {
          if (response.ok) {
            const copy = response.clone();
            caches.open(CACHE_NAME)
              .then((cache) => cache.put(request, copy))
              .catch(() => {});
          }
          return response;
        });
      }),
    );
  }
});
