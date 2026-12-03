# Changelog

## Unreleased — Phase 7 (SIGMET gap filler)

- Feed `sigmet-gateway` (source `noaa-tg`, every 5 min): SIGMET bulletins from the gateway (`ws`, `wv`, `wc`) parsed
  from their text; stored only when the AWC feed has no SIGMET of the same FIR, series and start of validity; ids end
  in `-ga`…; ended (`superseded`) when the AWC feed catches up. `/sigmets` and SIGMET subscriptions name the
  `noaa-tg` notice; notices version `2026-12-03.2`; feed times include `sigmet-gateway`.

## Unreleased — Phase 7 (resumable snapshot bundles)

- `POST /v1/subscriptions/{id}/bundle` → `{ bundleID, path, size, plainSize, digest, lastSeq, asOf, expiresAt }`:
  the snapshot of the minute compressed once with Brotli 11 (−18 % against the proxy's Brotli 5), stored in
  `bundle` (migration `M012_Bundle`), reused within the minute, deleted with its subscription, kept 1 h.
- `GET /v1/bundles/{bundleID}`: `application/octet-stream` without `Content-Encoding`, strong `ETag`, single-range
  `206`, `If-Range`, `If-None-Match`, `410 bundle_expired`, `416`. `/v1/meta` feature `bundles`.
- Builds against the system Brotli (`libbrotli-dev` on Linux, Homebrew `brotli` on macOS); CI installs it.

## Unreleased — Phase 6 (data-source notices)

- `GET /v1/meta` gains `notices` (`version`, items `supplementary`, `noaa`, `noaa-tg`, `faa-nms` with title and text,
  plan §12.5) and `feeds` (each served feed's provider and last successful check, to the minute, from
  `feed_state.last_ok_at`).
- `/weather`, `/sigmets`, `/notams`, `/advisories` and the snapshot name the notices that apply (`notices`, ids); the
  snapshot and `/changes` carry `feeds` (last check per feed of the subscription's products) for the data age.
  Pull answers carry no times so that their `ETag` stays valid. Additive; no migration.

## Unreleased — Operator API

- `/ops/v1` for trusted tools on the same machine, off unless `OPS_API_ENABLED=true`: loopback peers only, any
  forwarding header refused (`403`), never proxied. Service tokens (migration `M020_ServiceToken`, table
  `service_token`: SHA-256 only, scopes `read`/`watch`, optional expiry, revocation), separate from device tokens in
  both directions; per-token rate (`OPS_REQUESTS_PER_MINUTE`, default 120) and 4 requests in flight.
- `GET /ops/v1/status` (feeds, last full NOTAM load, active products per kind, change number, purge horizons);
  `/weather`, `/notams`, `/sigmets`, `/advisories` (the `/v1` handlers); `GET /ops/v1/notams/search` (text, Q-code,
  locations, FIRs, series, publication time, `validAt`; keyset pages; summary texts; 3 s statement timeout).
- Named watches: `GET`, `PUT`, `DELETE /ops/v1/watches[/{name}]` on operator-owned subscriptions (`owner_kind =
  'operator'`, `owner_ref` = the consumer), matched by the subscription engine; a scope change appends `new`/`remove`
  events; no expiry unless `validUntil`; at most 20 per consumer.
- `blinkhub ops-token create | list | revoke`. `docs/ops-openapi.yaml` with examples in `docs/examples-ops/` (decoded by
  the tests). `SubscriptionController.validate` takes an optional maximum validity (unchanged for devices).

## Unreleased — Phase 5 (stream and push)

- `GET /v1/stream` (WebSocket, Bearer on the upgrade): catch-up after `after` coalesced as on `/changes` with items
  inline (`inline=0` for hints), then live events; `prevSeq` on every frame; pings every 30 s (`ping=` 30–300) with
  the last frame's `seq` as payload, so a pong confirms delivery; idle and write timeouts; one socket per
  subscription (a newer one replaces the older, `4001`), 4 per device, 1,000 per instance; close codes `1001`,
  `4001`, `4401` (token re-checked every 5 min), `4404`, `4408`, `4410`; refusals before the upgrade as HTTP
  `400`/`401`/`404`/`409`/`410`/`429`/`503`.
- APNs for several apps (off unless `APNS_ENABLED=true`): ES256 provider tokens per key renewed after 45 min, keys
  from `apns_key` rows and `$CREDENTIALS_DIRECTORY` (systemd `LoadCredential=`), per-app topic, per-device
  environment; alert for last-minute or critical NOTAMs (folded, 12 per device and hour), background push for other
  significant events (one per subscription every 15 min, owed in between), nothing for `info` or stale (10 min)
  events, nothing for events a socket confirmed; `410`/`BadDeviceToken`/`DeviceTokenNotForTopic` mark the token
  invalid, `429` and `5xx` back off, a refused provider token is renewed once then the key rests an hour.
- `PUT /v1/devices/{deviceID}` (APNs token and environment, token moved from an older install) and
  `POST /v1/devices/{deviceID}/push-test`; `blinkhub apns add-key | list | disable | app`.
- Migration M011 (`device.apns_token_at`, `subscription.push_seq`, `push_background_at`, `push_owed`); invalid
  tokens cleared after 30 days and on revocation; `/v1/meta` lists `stream` (and `push` when on); OpenAPI, examples,
  contract §5 and §7.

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
