/* DOC Tracker — Service Worker v1.7 */
// v6 drops copies of doc-booking.html cached by earlier versions.
const CACHE = 'doc-tracker-v6';
const CDN_CACHE = 'doc-tracker-cdn-v3';

// Two pages share this origin (and therefore the Supabase session):
// index.html = DOC Tracker (downstream), hatchery-os.html = HatcheryOS (upstream).
const APP_SHELL = ['./index.html', './hatchery-os.html', './manifest.json'];

const CDN_URLS = [
  'https://unpkg.com/@supabase/supabase-js@2/dist/umd/supabase.js',
  'https://unpkg.com/chart.js@4.4.0/dist/chart.umd.min.js',
  'https://unpkg.com/chartjs-plugin-datalabels@2/dist/chartjs-plugin-datalabels.min.js',
  'https://cdnjs.cloudflare.com/ajax/libs/html2canvas/1.4.1/html2canvas.min.js',
  'https://cdnjs.cloudflare.com/ajax/libs/jspdf/2.5.1/jspdf.umd.min.js',
  'https://cdnjs.cloudflare.com/ajax/libs/xlsx/0.18.5/xlsx.full.min.js',
  'https://unpkg.com/jsqr@1.4.0/dist/jsQR.js',
  'https://unpkg.com/@emailjs/browser@4/dist/email.min.js',
  'https://fonts.googleapis.com/css2?family=Sarabun:wght@400;500;600;700&display=swap'
];

// ── Install: cache app shell ──────────────────────────────────────────────────
self.addEventListener('install', event => {
  self.skipWaiting();
  event.waitUntil(
    caches.open(CACHE).then(cache => cache.addAll(APP_SHELL)).catch(e => console.warn('[SW] Shell cache failed:', e))
  );
});

// ── Activate: remove old caches ───────────────────────────────────────────────
self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys().then(keys => Promise.all(
      keys.filter(k => k !== CACHE && k !== CDN_CACHE).map(k => caches.delete(k))
    ))
  );
  self.clients.claim();
});

// ── Fetch strategy ────────────────────────────────────────────────────────────
self.addEventListener('fetch', event => {
  const { request } = event;
  const url = new URL(request.url);

  // Skip non-GET and chrome-extension requests
  if (request.method !== 'GET') return;
  if (!url.protocol.startsWith('http')) return;

  // DOC Booking has no offline mode: a cached copy would show stale capacity and
  // hide new releases, so the browser loads it straight from the network.
  if (url.origin === self.location.origin && url.pathname.endsWith('/doc-booking.html')) return;

  // Skip Supabase auth/realtime — always network
  if (url.hostname.includes('supabase.co') || url.hostname.includes('supabase.in')) return;

  // Skip Google Maps API — always network
  if (url.hostname.includes('maps.googleapis.com') || url.hostname.includes('places.googleapis.com')) return;

  // CDN assets — cache first, network fallback
  if (
    url.hostname.includes('unpkg.com') ||
    url.hostname.includes('cdnjs.cloudflare.com') ||
    url.hostname.includes('fonts.googleapis.com') ||
    url.hostname.includes('fonts.gstatic.com')
  ) {
    event.respondWith(
      caches.open(CDN_CACHE).then(async cache => {
        const cached = await cache.match(request);
        if (cached) return cached;
        try {
          const response = await fetch(request);
          if (response.ok) cache.put(request, response.clone());
          return response;
        } catch {
          return new Response('/* offline */', { headers: { 'Content-Type': 'application/javascript' } });
        }
      })
    );
    return;
  }

  // App shell — network first, cache fallback
  event.respondWith(
    fetch(request)
      .then(response => {
        if (response.ok) {
          const toCache = response.clone();
          caches.open(CACHE).then(c => c.put(request, toCache));
        }
        return response;
      })
      // Offline: serve the cached response, else the shell of whichever app was asked for
      .catch(() => caches.match(request).then(
        c => c || caches.match(url.pathname.includes('hatchery-os') ? './hatchery-os.html' : './index.html')
      ))
  );
});

// ── Background Sync ───────────────────────────────────────────────────────────
self.addEventListener('sync', event => {
  if (event.tag === 'sync-offline-records') {
    event.waitUntil(notifyClientsToSync());
  }
});

async function notifyClientsToSync() {
  const clients = await self.clients.matchAll({ type: 'window' });
  clients.forEach(c => c.postMessage({ type: 'SW_SYNC_REQUIRED' }));
}

// ── Push Notifications (placeholder) ─────────────────────────────────────────
self.addEventListener('push', event => {
  const data = event.data?.json() || { title: 'DOC Tracker', body: 'New update available' };
  event.waitUntil(
    self.registration.showNotification(data.title, {
      body: data.body,
      icon: './icon-192.png',
      badge: './icon-192.png'
    })
  );
});
