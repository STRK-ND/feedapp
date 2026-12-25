// Cloudflare Worker for Curated Feeds.
//
// Endpoints:
//   GET    /articles?page=N&pageSize=M   → paginated merged feed
//   GET    /articles/refresh             → bypass cache
//   GET    /sources                      → canonical source list
//   PUT    /sources                      → override source list (signed admin request)
//   POST   /subscribe                    → register FCM token for new-articles
//   DELETE /subscribe                    → remove FCM token
//   GET    /health                       → liveness
//
// Architecture: KV-backed article cache (5-min TTL via `expirationTtl` on
// put), refreshed on demand when expired, plus a 5-min cron that pre-warms.
// No module-scope mutable state: cache + seen-id set both live in KV.
//
// Secrets (configure via `wrangler secret put NAME`):
//   FCM_SERVICE_ACCOUNT  — JSON.stringify of the service account private key
//                          from Firebase console. Without it, push multicast
//                          is silently skipped.
//   FCM_PROJECT_ID       — Firebase project id ("curatedfeeds").
//   API_SECRET           — shared app secret. The distributed APK embeds it
//                          (it authenticates app-side reads with side
//                          effects: /subscribe, /articles/refresh), so treat
//                          it as public knowledge, not a security boundary.
//   ADMIN_SECRET         — REQUIRED HMAC key for PUT /sources (canonical
//                          list override = global content injection). Must
//                          never be embedded in the app; CLI/wrangler only.
//                          Admin requests carry x-timestamp + x-signature,
//                          where the signature is hex HMAC-SHA256 over
//                          "<METHOD>\n<PATH>\n<TIMESTAMP>\n<sha256hex(body)>"
//                          and must be within ±300s. Fail closed when unset.
//                          Any future inbound webhook receiver MUST verify
//                          its signature over the raw payload before side
//                          effects (401 on failure).

// ---------------------------------------------------------------------------
// Canonical source list — served by GET /sources and THE source of truth.
// The app's bundled seed (lib/services/rss_feed_service.dart) is only an
// offline bootstrap fallback; keep its entries in sync with this list.
// ---------------------------------------------------------------------------

const SOURCES = [
  { id: 'verge',        name: 'The Verge',     url: 'https://www.theverge.com/rss/index.xml',        category: 'Tech',          color: '#60A5FA', icon: 'devices' },
  { id: 'wired',        name: 'Wired',         url: 'https://www.wired.com/feed/rss',                category: 'Tech',          color: '#60A5FA', icon: 'memory' },
  { id: 'bbc',          name: 'BBC World',     url: 'https://feeds.bbci.co.uk/news/rss.xml',          category: 'News',          color: '#DC2626', icon: 'public' },
  { id: 'newscientist', name: 'New Scientist', url: 'https://www.newscientist.com/feed/home?format=rss', category: 'Science',       color: '#22D3EE', icon: 'biotech' },
  { id: 'skysports',    name: 'Sky Sports',    url: 'https://www.skysports.com/rss/12040',            category: 'Sports',        color: '#34D399', icon: 'sports_soccer' },
  { id: 'variety',      name: 'Variety',       url: 'https://variety.com/feed/',                      category: 'Entertainment', color: '#7C3AED', icon: 'theaters' },
  { id: 'arstechnica',  name: 'Ars Technica',  url: 'https://feeds.arstechnica.com/arstechnica/index', category: 'Tech',          color: '#60A5FA', icon: 'computer' },
  { id: 'techcrunch',   name: 'TechCrunch',    url: 'https://techcrunch.com/feed/',                   category: 'Tech',          color: '#60A5FA', icon: 'rocket_launch' },
  { id: 'engadget',     name: 'Engadget',      url: 'https://www.engadget.com/rss.xml',                category: 'Tech',          color: '#60A5FA', icon: 'devices_other' },
  { id: 'guardian',     name: 'The Guardian',  url: 'https://www.theguardian.com/world/rss',          category: 'News',          color: '#DC2626', icon: 'newspaper' },
  { id: 'ign',          name: 'IGN',           url: 'https://feeds.ign.com/ign/games-all',            category: 'Gaming',        color: '#A78BFA', icon: 'sports_esports' },
  { id: 'nasa',         name: 'NASA',          url: 'https://www.nasa.gov/rss/dyn/breaking_news.rss', category: 'Science',       color: '#22D3EE', icon: 'rocket' },
];

const ARTICLES_CACHE_KEY = 'articles:v1';
const SEEN_IDS_KEY = 'seen-ids:v1';
// Admin-managed canonical source list override (PUT /sources). Absent or
// empty → the bundled SOURCES list is used.
const SOURCES_OVERRIDE_KEY = 'config:sources';
const ARTICLES_TTL_SECONDS = 5 * 60;
const REFRESH_LOCK_KEY = 'refresh:lock';
const MAX_XML_BYTES = 5 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Teaser-feed full-text extraction (market roadmap Tier 1, feature 2).
// Many feeds ship only a headline + one sentence; when an item's body is a
// teaser, the refresh fetches the article page and extracts the main text
// server-side so the reader shows the whole story with no client fetch.
// Budget guards keep a refresh from blowing up or ballooning the KV cache.
// ---------------------------------------------------------------------------
const EXTRACT_MAX_ITEMS_PER_CYCLE = 25;
const EXTRACT_MIN_DESCRIPTION_CHARS = 400; // shorter → teaser candidate
const EXTRACT_FETCH_TIMEOUT_MS = 8000;
const EXTRACT_MAX_HTML_BYTES = 512 * 1024;
const EXTRACT_MAX_TEXT_CHARS = 12 * 1024;
// Only store the extracted body when it is materially longer than the
// teaser — P-1 taught us never to ship a fullContent that mirrors the
// description.
const EXTRACT_MATERIAL_RATIO = 1.5;
// Hard guard: the whole feed cache lives in one KV value (25 MiB hard
// limit). Shed extracted bodies before the serialized cache gets near it.
const CACHE_SOFT_LIMIT_BYTES = 20 * 1024 * 1024;
const CORS_ALLOWED_ORIGIN = 'https://curated-feeds-worker.raj15400881.workers.dev';
// Cache policy: public read responses may be stored at the CDN edge.
// s-maxage matches the 5-minute article-cache TTL (edge staleness can never
// exceed what the KV path already serves); no client max-age, since the app
// manages its own refresh cadence.
const PUBLIC_READ_CACHE = 'public, s-maxage=300, stale-while-revalidate=30';
// Side-effecting and per-user responses must never be stored by any cache.
const NO_STORE_CACHE = 'no-store';

function noStore(response) {
  response.headers.set('Cache-Control', NO_STORE_CACHE);
  return response;
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);

    if (request.method === 'OPTIONS') {
      return cors(new Response(null, { status: 204 }));
    }

    try {
      if (url.pathname === '/health') {
        return json({ ok: true, ts: Date.now() }, 200, { cache: NO_STORE_CACHE });
      }
      if (url.pathname === '/sources' && request.method === 'GET') {
        const srcIp = request.headers.get('CF-Connecting-IP') ?? 'local';
        if (!(await consumeRate(env, 'src:' + srcIp, 60, 60))) {
          return json({ error: 'rate_limited' }, 429);
        }
        // P-6: honour conditional requests before reading KV — an
        // unchanged source list is answered 304 with no body.
        const sourceList = await getSourceList(env);
        const etag = `"${await sha1Hex(JSON.stringify(sourceList))}"`;
        if (request.headers.get('If-None-Match') === etag) {
          return cors(new Response(null, {
            status: 304,
            headers: { ETag: etag, 'Cache-Control': PUBLIC_READ_CACHE },
          }));
        }
        return json({ sources: sourceList }, 200, { etag, cache: PUBLIC_READ_CACHE });
      }
      if (url.pathname === '/sources' && request.method === 'PUT') {
        // Admin mutations require a timestamped HMAC signature (see
        // verifyAdminSignature) — a static x-api-secret is not accepted.
        const bodyText = await request.text();
        if (!(await verifyAdminSignature(request, env, bodyText))) {
          return noStore(json({ error: 'unauthorized' }, 401));
        }
        return noStore(await handlePutSources(bodyText, env));
      }
      if (url.pathname === '/articles' && request.method === 'GET') {
        return await handleArticles(request, url, env);
      }
      if (url.pathname === '/articles/refresh' && request.method === 'GET') {
        if (!(await isAuthorized(request, env))) return noStore(json({ error: 'unauthorized' }, 401));
        const refreshIp = request.headers.get('CF-Connecting-IP') ?? 'local';
        if (!(await consumeRate(env, 'refresh:' + refreshIp, 5, 60))) {
          return noStore(json({ error: 'rate_limited' }, 429));
        }
        return noStore(await handleForceRefresh(ctx, env));
      }
      if (url.pathname === '/subscribe' && request.method === 'POST') {
        if (!(await isAuthorized(request, env))) return noStore(json({ error: 'unauthorized' }, 401));
        return noStore(await handleSubscribe(request, env));
      }
      if (url.pathname === '/subscribe' && request.method === 'DELETE') {
        if (!(await isAuthorized(request, env))) return noStore(json({ error: 'unauthorized' }, 401));
        return noStore(await handleUnsubscribe(request, env));
      }
      if (url.pathname === '/summarize' && request.method === 'POST') {
        return await handleSummarize(request, env);
      }
      return json({ error: 'not_found' }, 404);
    } catch (e) {
      // Log details to structured logs only — never echo exception text to
      // unauthenticated callers.
      console.error('worker_error', { path: url.pathname, error: String(e) });
      return json({ error: 'internal' }, 500);
    }
  },

  async scheduled(_event, env, ctx) {
    // waitUntil returns immediately, so an async rejection can't surface in
    // the try/catch — attach the handler to the returned promise instead.
    ctx.waitUntil(
      refreshArticlesAndMaybeNotify(env).catch((e) => {
        console.error('scheduled_refresh_failed', { error: String(e) });
      }),
    );
  },
};

// ---------------------------------------------------------------------------
// Route handlers
// ---------------------------------------------------------------------------

async function isAuthorized(request, env, level = 'app') {
  const provided = request.headers.get('x-api-secret') ?? '';

  // Admin authority (PUT /sources overrides the canonical list for every
  // user — global content injection if leaked). Only ADMIN_SECRET grants
  // it, and it must never ship inside the app: fail closed when unset.
  if (level === 'admin') {
    if (!env.ADMIN_SECRET) {
      console.error('admin_secret_not_configured');
      return false;
    }
    return await secretsMatch(provided, env.ADMIN_SECRET);
  }

  // App authority. Fail closed when API_SECRET is not configured: the
  // app-level routes guarded here (/subscribe, /articles/refresh) mutate
  // shared state, so an unconfigured secret must mean "locked", not
  // "open". Reads (GET /articles, GET /sources) stay public by design.
  if (!env.API_SECRET) {
    console.error('api_secret_not_configured');
    return false;
  }
  return await secretsMatch(provided, env.API_SECRET);
}

// Constant-time secret comparison. Both sides are hashed to fixed-length
// digests first, so neither length nor content can leak through timing;
// the XOR loop over the 32-byte digests takes identical time either way.
async function secretsMatch(provided, expected) {
  if (typeof provided !== 'string' || typeof expected !== 'string' || !expected) {
    return false;
  }
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest('SHA-256', enc.encode(provided)),
    crypto.subtle.digest('SHA-256', enc.encode(expected)),
  ]);
  return timingSafeEqual(new Uint8Array(a), new Uint8Array(b));
}

function timingSafeEqual(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

// ---------------------------------------------------------------------------
// Request signing for privileged admin mutations (PUT /sources).
//
// Canonical string: METHOD\nPATH\nTIMESTAMP\nSHA256_HEX(body)
// Headers: x-timestamp (unix seconds, ±300s skew allowed),
//          x-signature (hex HMAC-SHA256 using ADMIN_SECRET).
// The same contract is required for any future inbound webhook receiver:
// verify the signature over the raw payload BEFORE parsing or side effects.
// ---------------------------------------------------------------------------
const SIGNATURE_MAX_SKEW_SECONDS = 300;

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(text),
  );
  return [...new Uint8Array(digest)]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

async function hmacSha256Hex(secret, message) {
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign(
    'HMAC',
    key,
    new TextEncoder().encode(message),
  );
  return [...new Uint8Array(sig)]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

function canonicalAdminRequest(method, path, timestamp, bodyHashHex) {
  return `${method}\n${path}\n${timestamp}\n${bodyHashHex}`;
}

async function verifyAdminSignature(request, env, bodyText) {
  if (!env.ADMIN_SECRET) {
    console.error('admin_secret_not_configured');
    return false;
  }
  const timestamp = request.headers.get('x-timestamp') ?? '';
  const signature = (request.headers.get('x-signature') ?? '').toLowerCase();
  const ts = parseInt(timestamp, 10);
  if (!Number.isFinite(ts) || signature.length !== 64) return false;
  const now = Math.floor(Date.now() / 1000);
  if (Math.abs(now - ts) > SIGNATURE_MAX_SKEW_SECONDS) return false;
  const url = new URL(request.url);
  const bodyHash = await sha256Hex(bodyText ?? '');
  const expected = await hmacSha256Hex(
    env.ADMIN_SECRET,
    canonicalAdminRequest(request.method, url.pathname, timestamp, bodyHash),
  );
  return await secretsMatch(signature, expected);
}

// Per-isolate fast path for the rate limiter. The KV counter below was
// already advisory — no compare-and-swap, ~10% burst overshoot measured —
// so counting per isolate trades a wider burst ceiling for removing a KV
// read and a KV write from every single request (the write was the largest
// part of the read path's cost). Cloudflare keeps one isolate hot per colo,
// so an ordinary client still lands in one bucket; a caller who could
// deliberately spread requests across isolates sees a higher effective
// ceiling, which these generous limits absorb. If that ever stops being
// true, switch to a Rate Limiting binding and delete this.
const RATE_MEMORY = new Map();
const RATE_MEMORY_MAX = 1024;
// Flush to KV this often, and on window roll, so a cold isolate still learns
// the count an earlier one built rather than restarting from zero.
const RATE_FLUSH_EVERY = 16;

function ratePrune(win) {
  if (RATE_MEMORY.size < RATE_MEMORY_MAX) return;
  const stale = [...RATE_MEMORY.keys()].filter(k => Number(k.split(':').pop()) !== win);
  for (const k of stale) RATE_MEMORY.delete(k);
  // Still full (one huge window): drop the oldest insertion.
  if (RATE_MEMORY.size >= RATE_MEMORY_MAX) {
    for (const k of RATE_MEMORY.keys()) { RATE_MEMORY.delete(k); break; }
  }
}

async function consumeRate(env, key, limit, windowSec) {
  const win = Math.floor(Date.now() / (windowSec * 1000));
  const k = `rl:${key}:${win}`;
  ratePrune(win);

  const seen = RATE_MEMORY.get(k);
  if (seen !== undefined) {
    if (seen.n >= limit) return false;
    seen.n += 1;
    if (seen.n === 1 || seen.n % RATE_FLUSH_EVERY === 0) {
      await env.ARTICLES_KV.put(k, JSON.stringify({ n: seen.n }), { expirationTtl: windowSec * 2 });
    }
    return true;
  }

  const cur = await env.ARTICLES_KV.get(k, 'json');
  const n = typeof cur?.n === 'number' ? cur.n : 0;
  if (n >= limit) return false;
  RATE_MEMORY.set(k, { n: n + 1 });
  await env.ARTICLES_KV.put(k, JSON.stringify({ n: n + 1 }), { expirationTtl: windowSec * 2 });
  return true;
}

async function handleArticles(request, url, env) {
  const { page, pageSize, q, since, until, category, sources, sort, mute: muted } = parseArticleParams(url);

  // Per-IP throttle on the hot path. Generous (the app polls at most a
  // few times per minute plus retry bursts) but stops raw abuse.
  const artIp = request.headers.get('CF-Connecting-IP') ?? 'local';
  if (!(await consumeRate(env, 'art:' + artIp, 120, 60))) {
    return json({ error: 'rate_limited' }, 429);
  }

  let articles = await loadArticles(env);
  if (articles === null) {
    return json({ error: 'busy', message: 'Feed is refreshing' }, 503);
  }

  // P-3: remember whether applyFilters copies the array. With no filters
  // active it returns the shared cached array, which is persisted
  // pubDate DESC (fetchAllSources sorts before the KV put — that
  // invariant is what makes the sort skip below valid; keep it or this
  // becomes a latent correctness bug).
  const cached = articles;
  articles = applyFilters(articles, { q, since, until, category, sources, mute: muted });
  const isUnfilteredCache = articles === cached;

  // P-3: skip the redundant sort for the default order when the array is
  // already the sorted cache. Re-sorting the whole cache on every request
  // was O(n log n) regardless of pageSize (`pageSize=1` cost 90% of 50).
  const sorted =
    sort === 'date_desc' && isUnfilteredCache
      ? articles
      : [...articles].sort(
          sort === 'date_asc'
            ? (a, b) => (a.pubDate || 0) - (b.pubDate || 0)
            : sort === 'source'
              ? (a, b) =>
                  (a.sourceName || '').localeCompare(b.sourceName || '') ||
                  (b.pubDate || 0) - (a.pubDate || 0)
              : (a, b) => (b.pubDate || 0) - (a.pubDate || 0),
        );

  const total = sorted.length;
  const start = (page - 1) * pageSize;
  const items = sorted.slice(start, start + pageSize);
  const hasMore = start + pageSize < total;
  return json({ items, total, hasMore }, 200, { cache: PUBLIC_READ_CACHE });
}

// Parse + clamp the query params /articles understands. Kept pure so
// unit tests can pin the contract without a Worker runtime.
function parseArticleParams(url) {
  const pageRaw = parseInt(url.searchParams.get('page') || '1', 10);
  const page = Number.isFinite(pageRaw) ? Math.max(1, pageRaw) : 1;
  const sizeRaw = parseInt(url.searchParams.get('pageSize') || '50', 10);
  const pageSize = Number.isFinite(sizeRaw) ? Math.min(100, Math.max(1, sizeRaw)) : 50;
  const q = (url.searchParams.get('q') || '').trim().slice(0, 200);
  const sinceRaw = parseInt(url.searchParams.get('since') || '0', 10);
  const since = Number.isFinite(sinceRaw) && sinceRaw > 0 ? sinceRaw : 0;
  const untilRaw = parseInt(url.searchParams.get('until') || '0', 10);
  const until = Number.isFinite(untilRaw) && untilRaw > 0 ? untilRaw : 0;
  const category = (url.searchParams.get('category') || '').trim().slice(0, 64);
  const sources = (url.searchParams.get('source') || '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean)
    .slice(0, 50);
  const sortRaw = url.searchParams.get('sort') || '';
  const sort = ['date_asc', 'date_desc', 'source'].includes(sortRaw) ? sortRaw : 'date_desc';
  // Mute filter: comma-separated keywords the client has muted. Clamped
  // defensively (the client normalizes before sending): 1024 raw chars,
  // 50 terms, 64 chars each, lowercased and deduped (first seen wins).
  const muteRaw = (url.searchParams.get('mute') || '').slice(0, 1024);
  const muteSeen = new Set();
  const mute = [];
  for (const rawTerm of muteRaw.split(',')) {
    const term = rawTerm.trim().toLowerCase().slice(0, 64);
    if (!term || muteSeen.has(term)) continue;
    muteSeen.add(term);
    mute.push(term);
    if (mute.length >= 50) break;
  }
  return { page, pageSize, q, since, until, category, sources, sort, mute };
}

// Server-side search (`q`: substring over title/description/source name and
// category — the app previously sent `q=` and the worker ignored it), delta
// fetch (`since`/`until`: epoch ms), category + source narrowing. All
// predicates AND together; unknown values simply match nothing.
function applyFilters(articles, { q = '', since = 0, until = 0, category = '', sources = [], mute = [] } = {}) {
  let out = articles;
  const needle = (q || '').trim().toLowerCase();
  if (needle) {
    out = out.filter(a =>
      (a.title || '').toLowerCase().includes(needle) ||
      (a.description || '').toLowerCase().includes(needle) ||
      (a.sourceName || '').toLowerCase().includes(needle) ||
      (a.sourceCategory || '').toLowerCase().includes(needle)
    );
  }
  // Mute filter: drop articles whose title/description contains any muted
  // term. Mirrors the client's mute filter (lib/utils/mute_filter.dart) —
  // keep the two in lockstep. Source name is deliberately NOT matched:
  // removing a source is what unsubscribing is for.
  const mutedTerms = (mute || [])
    .map((t) => String(t).trim().toLowerCase())
    .filter(Boolean);
  if (mutedTerms.length > 0) {
    out = out.filter(a => !mutedTerms.some(t =>
      (a.title || '').toLowerCase().includes(t) ||
      (a.description || '').toLowerCase().includes(t)
    ));
  }
  const cat = (category || '').trim().toLowerCase();
  if (cat) {
    out = out.filter(a => (a.sourceCategory || '').toLowerCase() === cat);
  }
  const wanted = new Set(
    (sources || []).map((s) => s.trim().toLowerCase()).filter(Boolean)
  );
  if (wanted.size > 0) {
    out = out.filter(
      a => wanted.has((a.sourceId || '').toLowerCase()) || wanted.has((a.sourceName || '').toLowerCase())
    );
  }
  if (since > 0) {
    out = out.filter(a => (a.pubDate || 0) > since);
  }
  if (until > 0) {
    out = out.filter(a => (a.pubDate || 0) <= until);
  }
  return out;
}

async function handleForceRefresh(ctx, env) {
  const articles = await refreshArticlesAndMaybeNotify(env);
  if (articles === null) {
    return json({ error: 'busy', message: 'Feed is refreshing' }, 503);
  }
  return json({ items: articles.slice(0, 50), total: articles.length, refreshed: true });
}

// Subscription row contract (security audit finding: unbounded rows were
// re-read in full by the fan-out every announce cycle). Only the fields
// matchingTokens/rowMatchesCategories/rowClearsMutes consume are kept, each
// clamped like parseArticleParams clamps its inputs; anything else in the
// request body is dropped. The hard cap sits above the worst legal clamped
// row (~9 KiB: 4096-char token + topic + 20 categories + 50 muted terms) as
// a backstop against future schema drift — it is not the primary bound.
const SUB_ROW_MAX_BYTES = 16 * 1024;
const SUB_TOPIC_MAX_CHARS = 64;
const SUB_CATEGORIES_MAX = 20;
const SUB_MUTED_TERMS_MAX = 50;
const SUB_TERM_MAX_CHARS = 64;

function buildSubRow(token, body) {
  const prefs = body?.preferences && typeof body.preferences === 'object' ? body.preferences : {};
  const newArticles = prefs.newArticles !== false; // default on, matches rowMatchesCategories
  // Categories are lowercased here AND in rowMatchesCategories (both sides),
  // so the existing case-sensitive comparison keeps its semantics while the
  // stored form is normalized.
  const categories = Array.isArray(prefs.categories)
    ? prefs.categories
        .filter((c) => typeof c === 'string')
        .map((c) => c.trim().toLowerCase().slice(0, SUB_TERM_MAX_CHARS))
        .filter(Boolean)
        .slice(0, SUB_CATEGORIES_MAX)
    : [];
  const mutedTerms = Array.isArray(prefs.mutedTerms)
    ? prefs.mutedTerms
        .filter((t) => typeof t === 'string')
        .map((t) => t.trim().toLowerCase().slice(0, SUB_TERM_MAX_CHARS))
        .filter(Boolean)
        .slice(0, SUB_MUTED_TERMS_MAX)
    : [];
  const topic =
    typeof body.topic === 'string' && body.topic.trim()
      ? body.topic.trim().slice(0, SUB_TOPIC_MAX_CHARS)
      : 'new-articles';
  return JSON.stringify({
    token,
    topic,
    preferences: { newArticles, categories, mutedTerms },
    createdAt: Date.now(),
  });
}

async function handleSubscribe(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: 'invalid_json' }, 400);
  }
  const token = body?.token;
  if (typeof token !== 'string' || token.length < 10 || token.length > 4096) {
    return json({ error: 'missing_token' }, 400);
  }
  const row = buildSubRow(token, body);
  // Reject oversized rows BEFORE the KV put: a well-formed row is a few
  // hundred bytes, so 4 KiB means hostile or broken input, not a real
  // subscription.
  if (row.length > SUB_ROW_MAX_BYTES) {
    return json({ error: 'row_too_large' }, 413);
  }

  const subIp = request.headers.get('CF-Connecting-IP') ?? 'local';
  // M-2: key on the CALLER, not the token. Previously keyed
  // `sub:${token}${subIp}`, which meant the 10/min cap applied per token
  // and a caller could mint unlimited KV rows by varying it — and the
  // secret gating this route ships in the APK, so the route is
  // effectively public.
  if (!(await consumeRate(env, 'sub:' + subIp, 10, 60))) {
    return json({ error: 'rate_limited' }, 429);
  }

  // Store the subscription. 90-day rolling TTL; refreshed on each app launch.
  await env.ARTICLES_KV.put(`sub:${token}`, row, { expirationTtl: 90 * 24 * 3600 });

  // Push delivery is per-token (announceNewArticles reads the sub:* rows), so
  // no topic registration is needed — the stored row is enough.
  return json({ ok: true });
}

async function handleUnsubscribe(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: 'invalid_json' }, 400);
  }
  const token = body?.token;
  if (typeof token !== 'string' || token.length < 10 || token.length > 4096) {
    return json({ error: 'missing_token' }, 400);
  }

  const unsubIp = request.headers.get('CF-Connecting-IP') ?? 'local';
  // M-2 (same fix as POST /subscribe): key on the caller, not the token.
  if (!(await consumeRate(env, 'unsub:' + unsubIp, 10, 60))) {
    return json({ error: 'rate_limited' }, 429);
  }

  await env.ARTICLES_KV.delete(`sub:${token}`);

  // No IID topic cleanup needed — delivery is per-token via the sub:* rows,
  // and deleting the row is what stops future announces reaching the token.
  return json({ ok: true });
}

// ---------------------------------------------------------------------------
// Article cache (KV) — load with refresh-on-miss / refresh-on-stale
// ---------------------------------------------------------------------------

async function loadArticles(env) {
  const cached = await env.ARTICLES_KV.get(ARTICLES_CACHE_KEY, 'json');
  if (cached && Array.isArray(cached)) {
    return cached;
  }
  return refreshArticlesAndMaybeNotify(env);
}

async function refreshArticlesAndMaybeNotify(env) {
  const lock = await env.ARTICLES_KV.get(REFRESH_LOCK_KEY);
  if (lock === '1') {
    const cached = await env.ARTICLES_KV.get(ARTICLES_CACHE_KEY, 'json');
    if (Array.isArray(cached) && cached.length) return cached;
    // A refresh is mid-flight and there's no cache to serve. Return null so
    // callers (handleArticles / handleForceRefresh) answer 503 "busy" instead
    // of a misleading empty feed.
    return null;
  }
  // KV refuses expirationTtl < 60; a 60s lock is still far shorter than the
  // 5-min cron cadence, so the thundering-herd protection is unchanged.
  await env.ARTICLES_KV.put(REFRESH_LOCK_KEY, '1', { expirationTtl: 60 });
  try {
    const articles = await fetchAllSources(env);
    // Every source failed this cycle — don't clobber a good cache with an
    // empty feed (the app would read "nothing new" for a full TTL window).
    if (articles.length === 0) {
      const stale = await env.ARTICLES_KV.get(ARTICLES_CACHE_KEY, 'json');
      return Array.isArray(stale) && stale.length ? stale : [];
    }
    // Read previous seen-ids before overwriting
    const seen = (await env.ARTICLES_KV.get(SEEN_IDS_KEY, 'json')) || [];
    const seenSet = new Set(seen);

    const newIds = [];
    for (const a of articles) {
      if (!seenSet.has(a.id)) {
        newIds.push(a.id);
        seenSet.add(a.id);
      }
    }

    // Teaser-feed full text: extract server-side for genuinely-new teaser
    // items only (items already in the cache were handled in an earlier
    // cycle), newest first, capped per cycle. A failure anywhere is a
    // silent skip — the client falls back to the teaser body.
    const newIdSet = new Set(newIds);
    const teaserCandidates = articles
      .filter((a) => newIdSet.has(a.id) && isTeaser(a))
      .slice(0, EXTRACT_MAX_ITEMS_PER_CYCLE);
    if (teaserCandidates.length > 0) {
      try {
        await extractFullContentFor(teaserCandidates);
      } catch (e) {
        // Promise.all inside batches already swallows per-item failures;
        // this guards the orchestration itself.
        console.warn('extract_full_content_failed', { error: String(e) });
      }
    }

    // Persist — KV with TTL so we naturally expire to "cold" between crons.
    const serialized = shedFullContentForLimit(articles, CACHE_SOFT_LIMIT_BYTES);
    await env.ARTICLES_KV.put(ARTICLES_CACHE_KEY, serialized, {
      expirationTtl: ARTICLES_TTL_SECONDS * 2, // keep alive through 2 cron ticks
    });
    // Seen IDs get a longer TTL — we want them to outlive article cache so the
    // next refresh still recognises genuinely-new vs "we already know about"
    // articles.
    await env.ARTICLES_KV.put(SEEN_IDS_KEY, JSON.stringify([...seenSet]), {
      expirationTtl: 24 * 60 * 60,
    });

    if (newIds.length > 0 && env.FCM_SERVICE_ACCOUNT && env.FCM_PROJECT_ID) {
      try {
        await announceNewArticles(articles.slice(0, 3), env);
      } catch (e) {
        // A push failure must never fail a refresh that already succeeded.
        console.error('announce_failed', { error: String(e) });
      }
    }
    return articles;
  } finally {
    await env.ARTICLES_KV.delete(REFRESH_LOCK_KEY);
  }
}

// Canonical list the app and tests rely on. Overridable at runtime via
// KV (PUT /sources) so the list can be managed without a redeploy.
async function getSourceList(env) {
  const override = await env.ARTICLES_KV.get(SOURCES_OVERRIDE_KEY, 'json');
  if (Array.isArray(override) && override.length > 0) return override;
  return SOURCES;
}

// PUT /sources body: { sources: [{ id, name, url, category, color?, icon? }] }.
// Validates shape and caps size; an empty array is rejected so a bad call
// can never blank the feed.
async function handlePutSources(bodyText, env) {
  let body;
  try {
    body = JSON.parse(bodyText);
  } catch {
    return json({ error: 'invalid_json' }, 400);
  }
  const sources = body?.sources;
  if (!Array.isArray(sources) || sources.length === 0 || sources.length > 50) {
    return json({ error: 'invalid_sources', message: '1..50 sources required' }, 400);
  }
  for (const s of sources) {
    if (
      !s || typeof s !== 'object' ||
      typeof s.id !== 'string' || !s.id.trim() ||
      typeof s.name !== 'string' || !s.name.trim() ||
      typeof s.url !== 'string' || !/^https?:\/\//.test(s.url) ||
      typeof s.category !== 'string'
    ) {
      return json({ error: 'invalid_source_entry' }, 400);
    }
  }
  await env.ARTICLES_KV.put(SOURCES_OVERRIDE_KEY, JSON.stringify(sources));
  return json({ ok: true, count: sources.length });
}

async function fetchAllSources(env) {
  const sources = await getSourceList(env);
  const results = await Promise.allSettled(
    sources.map(source => fetchSourceArticles(source)),
  );
  const fresh = [];
  for (const r of results) {
    if (r.status === 'fulfilled') {
      fresh.push(...r.value);
    }
  }
  // Dedupe
  const seen = new Set();
  const deduped = [];
  for (const a of fresh) {
    if (!seen.has(a.id)) {
      seen.add(a.id);
      deduped.push(a);
    }
  }
  deduped.sort((a, b) => b.pubDate - a.pubDate);
  return deduped;
}

async function fetchSourceArticles(source) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 8000);
  try {
    const response = await fetch(source.url, {
      signal: controller.signal,
      headers: { 'User-Agent': 'Curated-Feeds-Worker/1.0 (+rss)' },
    });
    if (!response.ok) {
      console.warn('source_fetch_failed', { source: source.id, status: response.status });
      return [];
    }
    const xml = await readTextCapped(response, MAX_XML_BYTES);
    if (xml === null) {
      console.warn('source_too_large', { source: source.id });
      return [];
    }
    return parseRss(xml, source);
  } catch (e) {
    console.warn('source_fetch_error', { source: source.id, error: String(e) });
    return [];
  } finally {
    clearTimeout(timeout);
  }
}

// ---------------------------------------------------------------------------
// RSS / Atom parsing — minimal, tolerant, no external deps.
// ---------------------------------------------------------------------------

function parseRss(xml, source) {
  const isAtom = /<feed[\s>]/i.test(xml);
  return isAtom ? extractAtomEntries(xml, source) : extractRssItems(xml, source);
}

function extractRssItems(xml, source) {
  const items = [];
  const itemRe = /<item\b[^>]*>([\s\S]*?)<\/item>/gi;
  let m;
  while ((m = itemRe.exec(xml)) !== null && items.length < 50) {
    let article;
    try {
      article = buildArticle(m[1], source, {
        titleTag: 'title',
        linkTag: 'link',
        descTag: 'description',
        pubDateTag: 'pubDate',
        authorTag: 'author',
        fullContentTag: 'content:encoded',
      });
    } catch (e) {
      // One malformed item (e.g. an out-of-range numeric entity that makes
      // String.fromCodePoint throw) must not cost the source its remaining
      // items for this cycle.
      console.warn('item_build_failed', { source: source.id, index: items.length, error: String(e) });
      continue;
    }
    if (article) items.push(article);
  }
  return items;
}

function extractAtomEntries(xml, source) {
  const items = [];
  const entryRe = /<entry\b[^>]*>([\s\S]*?)<\/entry>/gi;
  let m;
  while ((m = entryRe.exec(xml)) !== null && items.length < 50) {
    const body = m[1];
    const linkMatch = body.match(/<link\b[^>]*href="([^"]+)"/i);
    const link = linkMatch ? linkMatch[1] : strip(extractTag(body, 'id'));
    let article;
    try {
      article = buildArticle(body, source, {
        titleTag: 'title',
        linkTag: null,
        linkOverride: link,
        descTag: 'summary',
        pubDateTag: 'published',
        authorTag: 'name',
        fullContentTag: 'content',
      });
    } catch (e) {
      console.warn('item_build_failed', { source: source.id, index: items.length, error: String(e) });
      continue;
    }
    if (article) items.push(article);
  }
  return items;
}

function buildArticle(body, source, opts) {
  const title = strip(extractTag(body, opts.titleTag));
  const link = opts.linkOverride ?? strip(extractTag(body, opts.linkTag));
  if (!title || !link) return null;

  const description = strip(
    extractTag(body, opts.descTag) || extractTag(body, opts.fullContentTag)
  );
  const pubDateRaw = strip(extractTag(body, opts.pubDateTag));
  let pubDate = parseDate(pubDateRaw) ?? 0;
  // Drop future-dated items: they pin every client's delta-fetch watermark
  // (the client requests only items newer than its newest cached article),
  // silently freezing those feeds until the future date passes. Clock skew
  // of a few minutes is fine to keep; anything further out is a broken feed.
  const MAX_FUTURE_SKEW_MS = 24 * 60 * 60 * 1000;
  if (pubDate > Date.now() + MAX_FUTURE_SKEW_MS) {
    console.warn('future_dated_item_dropped', { source: source.id, pubDate });
    return null;
  }
  const author = strip(extractTag(body, opts.authorTag)) || null;

  const imageUrl = extractImage(body);

  return {
    id: stableId(source.id, link),
    title,
    description,
    // `fullContent` is attached later, only for teaser items whose page
    // fetch yields materially more text (see extractFullContentFor). It is
    // NOT a copy of `description` — the P-1 finding was about waste, and
    // this field only ever carries genuinely extracted bodies. Clients
    // treat the field as optional (Article.fromJson defaults it to '') and
    // prefer it in the reader when present.
    fullContent: null,
    link,
    sourceId: source.id,
    sourceName: source.name,
    pubDate,
    author,
    imageUrl,
    sourceCategory: source.category,
    sourceColor: source.color,
    sourceIcon: source.icon,
    isRead: false,
    isSaved: false,
    fetchedFullContent: null,
  };
}

// Image extraction order (empirically matched to our sources):
//   1. media:content / media:thumbnail (BBC → media:thumbnail, many
//      WordPress feeds → media:content)
//   2. <enclosure url=…> — any URL containing an image extension, not just
//      ending with one (Sky Sports appends cache-buster query strings)
//   3. first <img src=…> in the item body (NASA embeds images in
//      content:encoded; ampersands arrive XML-escaped — decode them)
function extractImage(body) {
  const mediaMatch =
    body.match(/<media:content\b[^>]*url="([^"]+)"/i) ||
    body.match(/<media:thumbnail\b[^>]*url="([^"]+)"/i);
  if (mediaMatch && mediaMatch[1]) return xmlDecodeUrl(mediaMatch[1]);

  const enclosureMatch = body.match(
    /<enclosure\b[^>]*url="([^"]+\.(?:jpg|jpeg|png|webp|gif)[^"]*)"/i,
  );
  if (enclosureMatch && enclosureMatch[1]) return xmlDecodeUrl(enclosureMatch[1]);

  const imgMatch = body.match(/<img\b[^>]*src="([^"]+)"/i);
  if (imgMatch && imgMatch[1]) return xmlDecodeUrl(imgMatch[1]);

  return null;
}

// URLs scraped out of XML bodies arrive entity-escaped (&amp; in query
// strings, &#038; inside CDATA HTML). Decode just enough to produce a
// fetchable URL.
function xmlDecodeUrl(url) {
  return url
    .replace(/&#0?38;|&amp;/g, '&')
    .replace(/&quot;/g, '"')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>');
}

// ---------------------------------------------------------------------------
// Pro AI summaries (market roadmap Tier 1, feature 4).
//
// POST /summarize { articleId, text } → { summary }.
//
// Auth model: the shared API_SECRET ships in the APK (M-2 called the
// app-level routes "effectively public"), so budget keying must not trust
// client-supplied identity. Callers present a Firebase ID token; it is
// verified against Google's Identity Toolkit lookup (the Web API key is
// public by design) and the REAL uid keys the monthly budget. Fail closed
// when FIREBASE_API_KEY is not configured. Verified tokens are cached in
// KV for 55 minutes (same pattern as the FCM access token).
//
// Budget: one counter per uid per calendar month in KV. The client gates
// the UI on Pro (free users see a 5/month trial in the UI); the server
// budget is the abuse backstop for scripted callers, so it is a single
// per-uid number, not a per-tier one. The get-then-put increment is
// advisory under concurrency (KV has no compare-and-swap — same caveat as
// the rate limiter, L-1).
// ---------------------------------------------------------------------------

const SUMMARIZE_MODEL = '@cf/meta/llama-3.1-8b-instruct';
const SUMMARIZE_MAX_TEXT_CHARS = 8000;
const SUMMARIZE_MAX_ARTICLE_ID_CHARS = 200;
const SUMMARIZE_MONTHLY_LIMIT_DEFAULT = 50;
const SUMMARIZE_IP_RATE = { limit: 10, windowSec: 60 };
const SUMMARIZE_UID_RATE = { limit: 6, windowSec: 60 };
const ID_TOKEN_CACHE_TTL_SECONDS = 55 * 60;

/// Resolve the caller's Firebase uid from the Authorization: Bearer ID
/// token, via KV cache or a live Identity Toolkit lookup. null when the
/// token is missing/invalid or the lookup is not configured.
async function resolveUid(request, env) {
  if (!env.FIREBASE_API_KEY) {
    console.error('firebase_api_key_not_configured');
    return null;
  }
  const header = request.headers.get('authorization') ?? '';
  const token = header.startsWith('Bearer ') ? header.slice(7).trim() : '';
  if (token.length < 20 || token.length > 4096) return null;

  const cacheKey = 'idtoken:' + (await sha1Hex(token));
  const cached = await env.ARTICLES_KV.get(cacheKey);
  if (cached) return cached;

  try {
    const response = await fetch(
      `https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=${env.FIREBASE_API_KEY}`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ idToken: token }),
      },
    );
    if (!response.ok) {
      console.warn('idtoken_lookup_failed', { status: response.status });
      return null;
    }
    const data = await response.json();
    const uid = data?.users?.[0]?.localId;
    if (typeof uid !== 'string' || uid.length === 0 || uid.length > 128) {
      return null;
    }
    await env.ARTICLES_KV.put(cacheKey, uid, {
      expirationTtl: ID_TOKEN_CACHE_TTL_SECONDS,
    });
    return uid;
  } catch (e) {
    console.warn('idtoken_lookup_error', { error: String(e) });
    return null;
  }
}

/// The monthly budget counter key for [uid].
function summarizeBudgetKey(uid) {
  const now = new Date();
  const ym = `${now.getUTCFullYear()}-${String(now.getUTCMonth() + 1).padStart(2, '0')}`;
  return `summarize:${uid}:${ym}`;
}

/// Consume one unit of the caller's monthly budget. Returns the remaining
/// allowance, or null when the budget is exhausted.
async function consumeSummaryBudget(env, uid) {
  const key = summarizeBudgetKey(uid);
  const limit =
    typeof env.SUMMARIZE_MONTHLY_LIMIT === 'number' &&
    env.SUMMARIZE_MONTHLY_LIMIT > 0
      ? env.SUMMARIZE_MONTHLY_LIMIT
      : SUMMARIZE_MONTHLY_LIMIT_DEFAULT;
  const current = await env.ARTICLES_KV.get(key, 'json');
  const used = typeof current?.n === 'number' ? current.n : 0;
  if (used >= limit) return null;
  // ~40 days TTL: always outlives the current calendar month.
  await env.ARTICLES_KV.put(key, JSON.stringify({ n: used + 1 }), {
    expirationTtl: 40 * 24 * 3600,
  });
  return limit - used - 1;
}

/// Build the summarization prompt. Kept pure for tests.
function summarizePrompt(text) {
  return (
    'Summarize the following article in at most 3 short bullet points, ' +
    '60 words total maximum. Reply in the same language as the article. ' +
    'Do not add commentary.\n\n' +
    text
  );
}

async function handleSummarize(request, env) {
  const ip = request.headers.get('CF-Connecting-IP') ?? 'local';
  if (!(await consumeRate(env, 'summarize:' + ip, SUMMARIZE_IP_RATE.limit, SUMMARIZE_IP_RATE.windowSec))) {
    return json({ error: 'rate_limited' }, 429);
  }

  const uid = await resolveUid(request, env);
  if (uid === null) return json({ error: 'unauthorized' }, 401);
  if (!(await consumeRate(env, 'summarize-uid:' + uid, SUMMARIZE_UID_RATE.limit, SUMMARIZE_UID_RATE.windowSec))) {
    return json({ error: 'rate_limited' }, 429);
  }

  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: 'invalid_json' }, 400);
  }
  const articleId = typeof body?.articleId === 'string' ? body.articleId.trim().slice(0, SUMMARIZE_MAX_ARTICLE_ID_CHARS) : '';
  const text = typeof body?.text === 'string' ? body.text.trim().slice(0, SUMMARIZE_MAX_TEXT_CHARS) : '';
  if (!articleId || text.length < 200) {
    return json({ error: 'invalid_body' }, 400);
  }

  const remaining = await consumeSummaryBudget(env, uid);
  if (remaining === null) {
    return json({ error: 'budget_exhausted' }, 429);
  }

  if (!env.AI || typeof env.AI.run !== 'function') {
    console.error('ai_binding_not_configured');
    return json({ error: 'summarize_unavailable' }, 503);
  }

  try {
    const result = await env.AI.run(SUMMARIZE_MODEL, {
      messages: [
        { role: 'user', content: summarizePrompt(text) },
      ],
      max_tokens: 256,
    });
    const summary = typeof result?.response === 'string' ? result.response.trim() : '';
    if (!summary) {
      console.warn('summarize_empty_response', { uid });
      return json({ error: 'summarize_failed' }, 502);
    }
    return json({ summary, remaining }, 200, { cache: NO_STORE_CACHE });
  } catch (e) {
    console.error('summarize_model_failed', { error: String(e) });
    return json({ error: 'summarize_failed' }, 502);
  }
}

// ---------------------------------------------------------------------------
// Teaser-feed full-text extraction
// ---------------------------------------------------------------------------

/// A teaser is an item whose feed body is too short to be the article.
function isTeaser(article) {
  return (article.description || '').length < EXTRACT_MIN_DESCRIPTION_CHARS;
}

/// Fetch [url] and return the extracted main text, or null on any failure
/// (timeout, oversize, non-200, unparseable). Failures are silent by
/// design: the client falls back to the teaser body it already has.
async function fetchArticleText(url) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), EXTRACT_FETCH_TIMEOUT_MS);
  try {
    const response = await fetch(url, {
      signal: controller.signal,
      redirect: 'follow',
      // Browser-like UA: some publishers 403 obvious bot agents. A 403/429
      // response is still handled below as a silent skip — never hammer a
      // rate-limiting host.
      headers: {
        'User-Agent':
          'Mozilla/5.0 (compatible; CuratedFeeds/1.0; +https://curatedfeeds.app)',
        Accept: 'text/html,application/xhtml+xml',
      },
    });
    if (!response.ok) return null;
    const html = await readTextCapped(response, EXTRACT_MAX_HTML_BYTES);
    if (html === null) return null;
    return extractMainText(html);
  } catch {
    return null;
  } finally {
    clearTimeout(timeout);
  }
}

/// Heuristic main-content extraction without a DOM: drop the known noise
/// containers, prefer the longest <article> block, fall back to <main>,
/// then to the stripped page. Returns collapsed plain text.
function extractMainText(html) {
  const work = String(html)
    .replace(/<!--[\s\S]*?-->/g, ' ')
    .replace(
      /<(script|style|noscript|svg|nav|header|footer|aside|form)\b[^>]*>[\s\S]*?<\/\1>/gi,
      ' ',
    );

  let best = '';
  const articleRe = /<article\b[^>]*>([\s\S]*?)<\/article>/gi;
  let match;
  while ((match = articleRe.exec(work)) !== null) {
    const text = collapseWhitespace(strip(match[1]));
    if (text.length > best.length) best = text;
  }

  if (best.length < 200) {
    const mainMatch = work.match(/<main\b[^>]*>([\s\S]*?)<\/main>/i);
    if (mainMatch) best = collapseWhitespace(strip(mainMatch[1]));
  }
  if (best.length < 200) {
    best = collapseWhitespace(strip(work));
  }

  if (best.length > EXTRACT_MAX_TEXT_CHARS) {
    best = best.slice(0, EXTRACT_MAX_TEXT_CHARS);
  }
  return best;
}

function collapseWhitespace(s) {
  return s.replace(/\s+/g, ' ').trim();
}

/// Attach [text] to [article] when it is a genuine article body: non-empty
/// and materially longer than the teaser. Pure predicate + mutation so the
/// rule is unit-testable. Returns true when attached.
function attachExtractedFullContent(article, text) {
  if (!text || text.length < 200) return false;
  const descriptionLength = (article.description || '').length;
  if (text.length <= descriptionLength * EXTRACT_MATERIAL_RATIO) return false;
  article.fullContent = text;
  return true;
}

/// Fetch + attach full text for the given teaser articles, in small
/// parallel batches so a cycle stays well inside its wall-clock budget
/// (25 items × 8 s worst case would be too slow sequentially).
async function extractFullContentFor(articles) {
  const BATCH = 5;
  for (let i = 0; i < articles.length; i += BATCH) {
    const batch = articles.slice(i, i + BATCH);
    const texts = await Promise.all(batch.map((a) => fetchArticleText(a.link)));
    for (let j = 0; j < batch.length; j++) {
      attachExtractedFullContent(batch[j], texts[j]);
    }
  }
}

/// Shed extracted bodies (oldest first) until the serialized cache fits
/// [limitBytes]. Pure with respect to the returned JSON string; mutates
/// the articles. The estimate avoids re-serializing per shed item.
function shedFullContentForLimit(articles, limitBytes) {
  let serialized = JSON.stringify(articles);
  if (serialized.length <= limitBytes) return serialized;
  let excess = serialized.length - limitBytes;
  for (let i = articles.length - 1; i >= 0 && excess > 0; i--) {
    const body = articles[i].fullContent;
    if (body) {
      // ~20 bytes of JSON framing per field, empirically generous.
      excess -= body.length + 20;
      delete articles[i].fullContent;
    }
  }
  return JSON.stringify(articles);
}

// ---------------------------------------------------------------------------
// FCM HTTP v1 — OAuth2 via service account JWT → fcm.googleapis.com/v1
// Access tokens cached in KV for 55 min under key `fcm:access-token`.
// ---------------------------------------------------------------------------

async function announceNewArticles(articles, env) {
  if (articles.length === 0) return;

  // P-5: parallelise the dedupe reads; keep the writes serial so the
  // first-writer-wins semantics of the marker key are preserved — KV has
  // no compare-and-swap, so two concurrent refreshes can both reach this
  // step, and serialising the put is what makes only one of them win.
  const probes = await Promise.all(
    articles.map((a) => env.ARTICLES_KV.get('announced:' + a.id)),
  );
  const fresh = [];
  for (let i = 0; i < articles.length; i++) {
    if (probes[i] !== null) continue;
    await env.ARTICLES_KV.put('announced:' + articles[i].id, '1', {
      expirationTtl: 24 * 60 * 60,
    });
    fresh.push(articles[i]);
  }
  if (fresh.length === 0) return;

  const accessToken = await getFcmAccessToken(env);
  if (!accessToken) return;

  // Per-token delivery instead of a topic multicast: read every subscription
  // row and send only to tokens whose owner hasn't opted out of "new
  // articles" and whose category filter (if any) overlaps the fresh
  // articles' categories. The app re-POSTs /subscribe with the updated
  // preferences object when any toggle changes, so the stored row is the
  // source of truth.
  const projectId = env.FCM_PROJECT_ID;
  const categories = [...new Set(
    fresh.map(a => a.sourceCategory).filter(Boolean),
  )];
  const optedIn = await matchingTokens(env, categories, fresh);
  if (optedIn.length === 0) return;

  const latestTitle = fresh[0]?.title || 'Fresh feed is ready';
  const message = {
    message: {
      // ponytail: capped at 500 tokens per multicast; chunk if the list ever
      // outgrows it.
      registration_tokens: optedIn.slice(0, 500),
      notification: {
        title: 'New articles just dropped',
        body: latestTitle,
      },
      data: {
        type: 'new_articles',
        count: String(fresh.length),
      },
      android: {
        priority: 'HIGH',
      },
    },
  };

  try {
    const resp = await fetch(
      `https://fcm.googleapis.com/v1/projects/${projectId}/messages:send`,
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${accessToken}`,
        },
        body: JSON.stringify(message),
      },
    );
    if (resp.status !== 200) {
      console.error('fcm_send_bad_status', { status: resp.status, body: await resp.text() });
    }
  } catch (e) {
    console.error('fcm_send_failed', { error: String(e) });
  }
}

// All subscription tokens that should receive an announcement about
// articles in [categories]:
//   - rows with preferences.newArticles === false never match;
//   - rows with a non-empty preferences.categories array only match when it
//     intersects the announced categories (per-category alerts);
//   - rows with no/empty category list match everything.
async function matchingTokens(env, categories, freshArticles = []) {
  const catSet = new Set(categories || []);
  const tokens = [];
  // P-4: cap the scan. Beyond this the cron is doing more work than the
  // push feature is worth (one KV get per row; announceNewArticles
  // already slices to 500 tokens, so subscribers past the cap get nothing
  // in a given cycle anyway — no new user-visible loss). M-2's fix stops
  // the key-space being attacker-inflatable; this stops the read cost
  // from scaling with it.
  const MAX_SCAN = 2000;
  let cursor;
  do {
    const page = await env.ARTICLES_KV.list({ prefix: 'sub:', cursor });
    for (const { name } of page.keys) {
      if (tokens.length >= MAX_SCAN) return tokens;
      // Read as text and skip oversized rows BEFORE parsing: a legacy or
      // hostile row can be megabytes, and the fan-out only needs the small
      // clamped fields. Skipping bounds the worst-case read per row.
      const raw = await env.ARTICLES_KV.get(name);
      if (raw === null || raw.length > SUB_ROW_MAX_BYTES) continue;
      let row;
      try {
        row = JSON.parse(raw);
      } catch {
        continue;
      }
      if (!row || typeof row.token !== 'string') continue;
      if (!rowMatchesCategories(row, catSet)) continue;
      if (!rowClearsMutes(row, freshArticles)) continue;
      tokens.push(row.token);
    }
    cursor = page.cursor;
  } while (cursor);
  return tokens;
}

// Pure predicate so the per-category contract is unit-testable.
// Categories are compared lowercased on both sides: buildSubRow stores them
// normalized, and announced source categories arrive in their canonical case.
function rowMatchesCategories(row, catSet) {
  const prefs = row.preferences || {};
  if (prefs.newArticles === false) return false;
  if (Array.isArray(prefs.categories) && prefs.categories.length > 0) {
    if (catSet.size === 0) return true; // nothing to narrow by → announce
    // Both sides lowercase: buildSubRow stores categories normalized, and
    // announced source categories arrive in their canonical case.
    const lowered = new Set([...catSet].map((c) => String(c).toLowerCase()));
    return prefs.categories.some(c => lowered.has(String(c).toLowerCase()));
  }
  return true;
}

// Pure predicate: true when the token should still receive the
// announcement given its muted terms. A row with no/empty mutedTerms
// clears trivially. Mirrors the client's mute filter (title +
// description, lowercase substring) — keep the two in lockstep.
function rowClearsMutes(row, articles) {
  const prefs = row.preferences || {};
  const mutes = prefs.mutedTerms;
  if (!Array.isArray(mutes) || mutes.length === 0) return true;
  const terms = mutes.map((t) => String(t).trim().toLowerCase()).filter(Boolean);
  if (terms.length === 0) return true;
  return !(articles || []).some(a =>
    terms.some(t =>
      (a.title || '').toLowerCase().includes(t) ||
      (a.description || '').toLowerCase().includes(t)
    )
  );
}

const FCM_TOKEN_CACHE_KEY = 'fcm:access-token';
const FCM_TOKEN_TTL_SECONDS = 55 * 60; // refresh 5 min before expiry

async function getFcmAccessToken(env) {
  const cached = await env.ARTICLES_KV.get(FCM_TOKEN_CACHE_KEY, 'json');
  if (cached?.accessToken && cached?.expiresAt > Date.now() + 60_000) {
    return cached.accessToken;
  }

  let sa;
  try {
    sa = JSON.parse(env.FCM_SERVICE_ACCOUNT);
  } catch {
    console.error('fcm_sa_invalid_json');
    return null;
  }

  const nowSeconds = Math.floor(Date.now() / 1000);
  const header = base64UrlEncode(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const payload = base64UrlEncode(JSON.stringify({
    iss: sa.client_email,
    sub: sa.client_email,
    aud: 'https://oauth2.googleapis.com/token',
    scope: 'https://www.googleapis.com/auth/firebase.messaging',
    iat: nowSeconds,
    exp: nowSeconds + 3600,
  }));

  let signature;
  try {
    signature = await signRs256(`${header}.${payload}`, sa.private_key);
  } catch (e) {
    // Malformed service-account key — degrade to "no push" rather than
    // letting a hard throw break a refresh that already succeeded.
    console.error('fcm_sa_key_invalid', { error: String(e) });
    return null;
  }
  const jwt = `${header}.${payload}.${signature}`;

  const resp = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: jwt,
    }),
  });
  if (resp.status !== 200) {
    console.error('fcm_token_exchange_failed', { status: resp.status, body: await resp.text() });
    return null;
  }
  const data = await resp.json();
  const expiresAt = Date.now() + (data.expires_in ?? 3600) * 1000;

  await env.ARTICLES_KV.put(FCM_TOKEN_CACHE_KEY, JSON.stringify({
    accessToken: data.access_token,
    expiresAt,
  }), { expirationTtl: FCM_TOKEN_TTL_SECONDS });

  return data.access_token;
}

// RS256 sign via WebCrypto. Service account `private_key` is a PKCS#8 PEM.
async function signRs256(input, pemText) {
  const pem = pemText
    .replace('-----BEGIN PRIVATE KEY-----', '')
    .replace('-----END PRIVATE KEY-----', '')
    .replace(/\s+/g, '');
  const binaryDer = Uint8Array.from(atob(pem), c => c.charCodeAt(0));

  const key = await crypto.subtle.importKey(
    'pkcs8',
    binaryDer,
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign(
    'RSASSA-PKCS1-v1_5',
    key,
    new TextEncoder().encode(input),
  );
  return base64UrlEncodeBytes(new Uint8Array(sig));
}

function base64UrlEncode(text) {
  return base64UrlEncodeBytes(new TextEncoder().encode(text));
}

function base64UrlEncodeBytes(bytes) {
  let binary = '';
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

// P-6: ETag material for /sources. WebCrypto SHA-1 hex — fast, and the
// value is a revalidation token, not a security primitive.
async function sha1Hex(s) {
  const buf = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(s));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

async function readTextCapped(response, maxBytes) {
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let text = '', total = 0, truncated = false;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      // Oversized feeds (NASA ships full HTML in content:encoded) are
      // parsed anyway: the item regexes simply stop at the truncation
      // point, so we keep the complete leading items instead of dropping
      // the entire source.
      await reader.cancel();
      truncated = true;
      break;
    }
    text += decoder.decode(value, { stream: true });
  }
  if (truncated) {
    console.warn('source_truncated', { maxBytes });
  }
  return text + decoder.decode();
}

function extractTag(body, tag) {
  if (!tag) return null;
  const re = new RegExp(`<${tag}\\b[^>]*>([\\s\\S]*?)<\\/${tag}>`, 'i');
  const m = body.match(re);
  return m ? m[1] : null;
}

function strip(s) {
  if (!s) return '';
  return s
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    // Numeric entities (&#8217; curly quotes etc.) — feeds love them.
    .replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(Number(n)))
    .replace(/&#x([0-9a-fA-F]+);/g, (_, n) => String.fromCodePoint(parseInt(n, 16)))
    .replace(/&apos;/g, "'")
    .replace(/\s+/g, ' ')
    .trim();
}

function parseDate(s) {
  if (!s) return null;
  // Sky Sports publishes dates like "Tue, 28 Jul 2026 18:11:00 BST" —
  // JS Date.parse rejects the BST suffix. Normalise non-RFC-2822 timezones.
  const normalized = s
    .replace(/\bBST\b/gi, '+0100')
    .replace(/\bIST\b/gi, '+0530')
    .replace(/\bEST\b/gi, '-0500')
    .replace(/\bEDT\b/gi, '-0400')
    .replace(/\bPST\b/gi, '-0800')
    .replace(/\bPDT\b/gi, '-0700');
  const t = Date.parse(normalized);
  return Number.isNaN(t) ? null : t;
}

function stableId(sourceId, link) {
  let h = 0;
  const s = sourceId + '|' + link;
  for (let i = 0; i < s.length; i++) {
    h = ((h << 5) - h + s.charCodeAt(i)) | 0;
  }
  return `${sourceId}-${(h >>> 0).toString(36)}`;
}

function json(body, status = 200, { etag, cache } = {}) {
  const r = cors(new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  }), { etag });
  // Cache policy lives at the call site, where the route class is known:
  // only PUBLIC READ responses may carry a public directive. Mutating
  // routes' bodies must never land in a shared cache.
  if (cache) r.headers.set('Cache-Control', cache);
  return r;
}

function cors(response, { etag } = {}) {
  // ponytail: single-origin; read env.CORS_ORIGINS (comma-separated) + echo matching origins if browser tooling from other origins is ever needed
  const r = new Response(response.body, response);
  r.headers.set('Access-Control-Allow-Origin', CORS_ALLOWED_ORIGIN);
  r.headers.set('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS');
  r.headers.set('Access-Control-Allow-Headers', 'Content-Type, Authorization, x-api-secret');
  // L-2 hardening: this worker only ever returns application/json over
  // TLS, so nosniff + HSTS + no-referrer are the applicable subset.
  // (X-Frame-Options / CSP would be inert on JSON API responses.)
  r.headers.set('X-Content-Type-Options', 'nosniff');
  r.headers.set('Referrer-Policy', 'no-referrer');
  r.headers.set('Strict-Transport-Security', 'max-age=31536000; includeSubDomains');
  // P-6: let clients and the edge revalidate instead of re-downloading.
  // The Dart client does no HTTP caching, so this is inert for the app
  // today and a free win for any future HTTP-cache-aware consumer.
  // NOTE: cache policy is applied by the json() caller, not here — only
  // public GET routes carry a public directive (a shared cache replaying a
  // mutating route's response would be a real bug).
  if (etag) r.headers.set('ETag', etag);
  return r;
}

// Test seam: the per-isolate counter is module state, so a test that builds a
// fresh env but runs inside the same rate window must be able to start clean.
function resetRateMemory() { RATE_MEMORY.clear(); }

export { SOURCES, parseRss, extractRssItems, extractAtomEntries, buildArticle, stableId, parseDate, extractTag, strip, signRs256, base64UrlEncode, ARTICLES_CACHE_KEY, SOURCES_OVERRIDE_KEY, getSourceList, parseArticleParams, applyFilters, consumeRate, matchingTokens, rowMatchesCategories, rowClearsMutes, isTeaser, fetchArticleText, extractMainText, attachExtractedFullContent, shedFullContentForLimit, resolveUid, consumeSummaryBudget, summarizePrompt, handleSummarize, isAuthorized, secretsMatch, timingSafeEqual, sha1Hex, resetRateMemory };
