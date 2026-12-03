# Changelog

## Unreleased — Phase 4 (subscriptions and delta sync)

- Flight subscriptions: `PUT`/`DELETE /v1/subscriptions/{flightKey}` (airports, FIRs, corridor as polyline or
  encoded polyline, limits, package time, products, validity); a changed scope sends `new`/`remove` events for the
  difference; migration M009 (`subscription`, `subscription_event`).
- Event matcher under a subscription writer lock, every 15 s and before every subscription answer: METAR/TAF with
  limit significance, NOTAMs with closure significance and `lastMinute`, NOTAMR `replace`, NOTAMC and withdrawals
  `cancel`, SIGMETs and advisories in the corridor; `subscription.expired`; events kept 48 h, subscriptions 6 h after
  `validUntil`.
- `GET /v1/subscriptions/{id}/snapshot` and `GET /v1/changes` (`inline`, coalescing, 300 events per answer, `409`,
  `410`, optional inventory digest).
- NOTAM corridor filter for FIR-selected NOTAMs, in subscriptions and on `GET /v1/notams` (`corridor`,
  `halfWidthNM`; the cursor carries the corridor).
- `/v1/meta` lists `subscriptions`; OpenAPI, examples and contract updated.

## Unreleased — Phase 2 (advisories, decoders, Telegram)

- Volcanic ash and tropical cyclone advisories of all VAACs and TCACs from the NOAA/NWS gateway: `advisory` feed
  every 5 min (listing times compared, latest file per header, 48 h window), text parser for every layout seen,
  test/exercise flag, supersession per series, retention 48 h after the end; migration M007 (`advisory`).
- `GET /v1/advisories` with `types`, `corridor`/`halfWidthNM`, `includeTest`, cursor deltas (`removed`) and
  `complete`; OpenAPI, examples and contract; `/v1/meta` lists `advisories`.
- NOAA fetches retry once on a transport error (HTTP/2 stream closed mid-download).
- Telegram module on Bot API 10.4, off without `TELEGRAM_BOT_TOKEN`: thin client behind `TelegramAPI`, long polling,
  `/watch`, `/unwatch`, `/list`, `/wx`, `/help`, allow-list, notifier of new METAR/TAF per watching chat (rate
  limits, 429/403/migration handling), operations alerts (start, third consecutive feed failure, recovery);
  migration M008 (`telegram_chat`, `telegram_watch`).
- METAR and TAF decoders in `BlinkHubCore` (seeded from starLOG; layers, temperature, QNH, RVR, trend; TAF groups and
  worst values) and one-line summaries.

## Unreleased — Phase 3 (NOTAMs)

- NOTAM provider client: OAuth token cached in memory (renewed after 25 min, once on 401), full load through the
  content path, deltas by last-update time; 408/429 are their own errors; tokens and paths never logged.
- One `notam` feed on a 210 s slot: a full load every 24 h, deltas in between; pull times stored before each request
  so the 180 s and 24 h limits hold across restarts; runs recorded as `notam-full` / `notam-delta`.
- NOTAMR/NOTAMC end their reference (by number and location); provider cancellations end NOTAMs; a full load ends
  what it no longer holds; ended NOTAMs purged after 7 days.
- Migration M006 (`notam`); provider features kept in `product_payload`.
- `GET /v1/notams` with `locations`, `firs`, cursor deltas (`removed`), coverage; OpenAPI and examples.
- `blinkhub watch add|remove|list`, `blinkhub notam import`.

## Unreleased — Phase 1 (restart)

- Removed the 2020 code (Vapor 4.10 starter, `j_*` table mapping, Telegrammer, Docker files).
- New package on Swift 6 language mode, Vapor 4.122, Fluent + MariaDB, Swift Testing.
- Configuration from the environment with named errors and a loopback-only database host.
- Schema migrations M001–M005 as reviewed SQL; single product writer with a gap-free change sequence.
- `BlinkHubCore`: contract wire types, spherical geometry (antimeridian and poles), NOAA METAR CSV / TAF XML /
  SIGMET JSON / stations JSON parsers, CBOR reader.
- Ingestion of METAR, TAF, SIGMET and stations from the AWC cache files with conditional requests, backoff and
  per-run bookkeeping; expiry and purge.
- Apple App Attest registration for several apps, device tokens, token renewal with assertions, rate limits,
  `app` and `device` administration commands.
- Read API: `/v1/meta`, `/v1/weather`, `/v1/sigmets` (corridor filter), contract error shape, ETag and digest.
- `docs/openapi.yaml` with examples checked by the test suite.
