# The worker contract: curl

The Android app is a client of the Cloudflare worker in
[`workers/feed-worker.js`](../../workers/feed-worker.js). The contract is
verified on this machine with no emulator, no Cloudflare account and no
network:

[`workers/dev-server.mjs`](../../workers/dev-server.mjs) serves the *real*
worker over local HTTP with an in-memory KV and a seeded feed, and
[`tool/api-contract.sh`](../../tool/api-contract.sh) curls every route,
method and error path against it:

```bash
tool/api-contract.sh            # 27 checks: routes, filters, auth, overrides
tool/api-contract.sh --quick    # public reads and routing only
```

The contract pins the parts the app depends on: `503 busy` is transient and
retried, a 503 that is *not* busy is a server fault, the app secret cannot
rewrite the canonical source list, and an empty source list is refused with
`400`.

## Measuring and improving API latency

Two harnesses ship with the repo. Both run locally with no Cloudflare account:

```bash
# KV round-trips the worker performs per request (each get/put is one edge
# round trip a real deployment pays).
node tool/api-kv-ops.mjs

# A/B: the committed worker against the working tree, each KV op delayed by
# --kv-latency so the difference is measured rather than asserted. Reads the
# baseline from git HEAD, so it is reproducible on any checkout.
node tool/api-ab.mjs --kv-latency 5 --seed 269 --requests 40
```

### What the measurement found

Local CPU latency is dominated by Node's own HTTP round trip, and it is flat
regardless of the cache size (a cold first request costs ~65 ms at 1 article
and ~68 ms at 2000 — that is V8 compiling the worker's code path, not JSON
parsing, so there is no algorithmic win left in the read path).

The cost that mattered was **Cloudflare KV round-trips**, which local latency
cannot see: every read request did **two gets and one write**. The write was
the rate limiter's read-modify-write counter, maintained on every single
request.

### The change

`consumeRate` now counts per isolate in memory and flushes to KV once per
window per caller, so a repeated caller — exactly what the app does — costs
**one KV round trip instead of three**.

Measured with `tool/api-ab.mjs --kv-latency 5` (5 ms per KV op), 269 seeded
articles, 8 rotating clients:

| route | before p50 | after p50 | KV ops |
| --- | --- | --- | --- |
| `GET /articles` | 19.5 ms | 9.2 ms | 3 → 1 |
| `GET /articles?source=verge` | 18.8 ms | 7.0 ms | 3 → 1 |
| `GET /articles?q=…` | 19.6 ms | 8.0 ms | 3 → 1 |
| `GET /articles?sort=date_asc` | 19.1 ms | 8.4 ms | 3 → 1 |
| `GET /sources` | 18.4 ms | 7.1 ms | 3 → 1 |

**The trade-off, stated plainly.** The KV counter was already advisory — the
code recorded ~10 % burst overshoot because KV has no compare-and-swap — so
counting per isolate widens the ceiling rather than opening a hole:
Cloudflare keeps one isolate hot per colo, so an ordinary client still lands
in one bucket. A caller who deliberately spread requests across isolates
would see a higher effective limit. The limits are generous (120 reads/min,
5 refreshes/min) and absorb it. If that stops being true, switch to a Rate
Limiting binding and delete `RATE_MEMORY`. A test pins the guarantee — ten
calls from one caller must not write to KV ten times.

**What was rejected.** Memoising the parsed article array and the source-list
ETag were both measured and dropped: each would have removed one KV read per
request, but only by accepting cross-isolate staleness on a cache that
refreshes hourly, and the CPU they saved is under a millisecond.
