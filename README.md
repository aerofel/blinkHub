# blinkHub

The data feed of the starLOG iOS app: aviation weather (METAR, TAF), SIGMETs, international NOTAMs and volcanic ash /
tropical cyclone advisories. blinkHub mirrors its sources into MariaDB and serves them over a small, compressed JSON
API to app devices registered with Apple App Attest. It is built for aircraft on low-bandwidth satellite links
(SwiftBroadband): small answers, cursor deltas, conditional requests and an integrity digest on every answer.

- Design and phased plan: [`docs/upgrade-plan.md`](docs/upgrade-plan.md)
- Client contract: [`docs/starlog-contract.md`](docs/starlog-contract.md)
- API description: [`docs/openapi.yaml`](docs/openapi.yaml) (examples in `docs/examples/`; lint with
  `npx @redocly/cli@2 lint docs/openapi.yaml`)
- Deployment: [`deploy/README.md`](deploy/README.md)
- Lessons learnt: [`LEARNING.md`](LEARNING.md)

## Status

| Phase | Content | State |
|---|---|---|
| 1 | NOAA METAR, TAF, SIGMET; App Attest device tokens; read API; deployment | done, in production |
| 3 | NOTAMs from the FAA NOTAM Management Service (international classification) | done, in production |
| 2 | VAA and TCA advisories; METAR and TAF decoders; Telegram (Bot API 10.4) | done, in production (Telegram off until a bot token is set) |
| 4 | Flight subscriptions, `/changes`, snapshot, NOTAM corridor filter | done, in production |
| 5 | WebSocket stream, APNs for several apps | done, on the test instance (APNs off until a key is installed) |
| 6 | Production hardening: backups, CI, data-source notices | done on the server (notices and data age in `/meta` and the answers, on the test instance); the app still has to show them |
| 7 | Resumable snapshot bundles, SIGMET gap filler from the gateway (§21; the other candidates skipped with reasons) | on the test instance |

## Data sources

| Data | Source | Refresh |
|---|---|---|
| METAR, TAF, SIGMET, stations | NOAA Aviation Weather Center cache files (public) | every 1–5 min, ETag-conditional |
| VAA, TCA; SIGMETs missing from the AWC feed | NOAA/NWS telecommunication gateway (public) | every 5 min |
| NOTAMs | FAA NOTAM Management Service API (account required) | full load once per 24 h, delta every 3.5 min |

**NOTAM notice.** NOTAMs are obtained through the FAA NOTAM Management Service (NMS). They are not FAA data and not an
FAA product. NMS is not the authoritative source for non-US NOTAMs and may be incomplete. No warranty of accuracy,
completeness or timeliness.

blinkHub is supplementary information, not an approved briefing source.

## Stack

Swift 6 (language mode 6, toolchain in `.swift-version`), Vapor 4, Fluent with the MySQL driver on MariaDB 11,
swift-crypto and swift-certificates for App Attest, async-http-client, Swift Testing. Linux and macOS.

```
Sources/BlinkHubCore   contract types, geometry, parsers (NOAA, advisories, NOTAMs), METAR/TAF decoders, CBOR
                       (Foundation only, no Vapor)
Sources/CZlib          system zlib, for gzip files
Sources/blinkhub       the executable: configuration, database, ingestion, App Attest, API, Telegram, commands
Tests/                 Swift Testing suites and recorded, scrubbed fixtures (Tests/Fixtures)
deploy/                systemd units, Apache sites, deploy and admin scripts
```

Compression is Apache's job (Brotli preferred, gzip otherwise); the application sends plain JSON with a weak ETag and
a `Blinkhub-Digest` (SHA-256 of the body).

## Local development

1. A local MariaDB with an empty database and an account for it.
2. Copy `.env.example` to `.env.development` (for `swift run`) and `.env.testing` (for `swift test`) and fill in the
   database values. Both files are ignored by git; never commit credentials.
3. Create the schema and run:

   ```sh
   swift run blinkhub migrate --yes
   swift run blinkhub serve            # INGEST_ENABLED=true starts the feeds
   ```

4. Tests: `swift test`. Tests that need the database run only when `DATABASE_HOST` is set (in the environment or in
   `.env.testing`); they empty the tables of that database.

Install the secret-scanning pre-commit hook once per clone (needs `gitleaks`):

```sh
ln -sf ../../scripts/hooks/pre-commit .git/hooks/pre-commit
```

## Commands

```sh
blinkhub migrate --yes                                   # create or update the schema (repeatable)
blinkhub app add --slug <slug> --team-id <TEAMID> --bundle-id <bundle id> [--allow-development]
blinkhub app list | blinkhub app disable <slug>
blinkhub device create --app <slug> --label "<note>"     # prints a token once (Simulator, Mac, curl)
blinkhub device list [--app <slug>] | blinkhub device revoke <deviceID>
blinkhub watch add <ICAO> [--fir] [--note <text>]        # aerodromes and FIRs reported on (Telegram)
blinkhub watch remove <ICAO> [--fir] | blinkhub watch list
blinkhub notam import <file>                             # import a downloaded full-load file
blinkhub apns add-key --team-id <TEAMID> --key-id <KEYID> # an APNs key (the .p8 comes from systemd credentials)
blinkhub apns app <slug> --key <KEYID> [--topic <topic>]  # the key and topic an app pushes with
blinkhub apns list | blinkhub apns disable <KEYID>
blinkhub ops-token create --name <consumer> [--scopes read,watch] [--expires-days N] [--note <text>]  # printed once
blinkhub ops-token list | blinkhub ops-token revoke <tokenID>
blinkhub routes
```

On the server, run them against one instance with its environment: `deploy/cli.sh <test|prod> <command> …`.

## API (v1)

| Method and path | Auth | Purpose |
|---|---|---|
| `GET /v1/meta` | none | version, features, limits, accepted apps, data-source notices, each feed's last update |
| `POST /v1/attest/challenge` | none | one-time challenge |
| `POST /v1/attest/register` | none | App Attest registration, returns a device token (30 days) |
| `POST /v1/auth/token` | none | token renewal with an assertion |
| `GET /v1/weather?ids=…` | bearer | latest METAR, latest and previous TAF, coverage |
| `GET /v1/sigmets[?corridor=…&halfWidthNM=…]` | bearer | active SIGMETs, worldwide or along a route |
| `GET /v1/notams?locations=…&firs=…[&corridor=…&cursor=…]` | bearer | NOTAMs in effect for aerodromes and FIRs, or the changes since a cursor |
| `GET /v1/advisories[?types=vaa,tca&corridor=…&cursor=…]` | bearer | volcanic ash and tropical cyclone advisories in effect, or the changes since a cursor |
| `PUT`, `DELETE /v1/subscriptions/{flightKey}` | bearer | a flight's watch list (airports, FIRs, corridor) |
| `GET /v1/subscriptions/{id}/snapshot` | bearer | everything a subscription holds, and its `lastSeq` |
| `POST /v1/subscriptions/{id}/bundle`, `GET /v1/bundles/{bundleID}` | bearer | the snapshot as a Brotli-11 bundle, resumable download, kept 1 h |
| `GET /v1/changes?subscription=…&after=…[&inline=1]` | bearer | the subscription's events since a sequence number |
| `GET /v1/stream?subscription=…&after=…` (WebSocket) | bearer | the same events, live, with resume |
| `PUT /v1/devices/{deviceID}` | bearer | the device's APNs token and environment |
| `POST /v1/devices/{deviceID}/push-test` | bearer | one test alert |
| `GET /health` | loopback only | process and database up |

Every JSON answer carries a weak `ETag` (a matching `If-None-Match` gets `304`), `Cache-Control: private, no-cache`
and `Blinkhub-Digest: sha-256=:<base64>:`.

## Operator API (`/ops/v1`)

Read-only views and named watches for trusted tools on the same machine: [`docs/ops-openapi.yaml`](docs/ops-openapi.yaml)
(examples in `docs/examples-ops/`). Not part of the app contract.

- Off unless `OPS_API_ENABLED=true`. Served on the instance's loopback port only and never proxied; a peer that is
  not a loopback address, or a request with a forwarding header, gets `403`.
- Service tokens (`blinkhub ops-token create`), separate from device tokens: shown once, stored as a SHA-256, scopes
  `read` and `watch`. Device tokens are refused here and service tokens on `/v1`. Per token: `OPS_REQUESTS_PER_MINUTE`
  (default 120) and 4 requests in flight. A rotation keeps the consumer name: create the new token, switch, revoke the
  old one; the watches belong to the name.
- No endpoint makes blinkHub call a data provider; no answer holds device, app, chat or account data.

| Method and path | Scope | Purpose |
|---|---|---|
| `GET /ops/v1/status` | read | feeds (last success, failures, last full NOTAM load), active products per kind, change number |
| `GET /ops/v1/weather`, `/notams`, `/sigmets`, `/advisories` | read | the `/v1` read handlers, unchanged |
| `GET /ops/v1/notams/search` | read | NOTAMs in force by text, Q-code, location, FIR, series, publication time; pages; 3 s statement timeout |
| `GET /ops/v1/watches`, `GET /ops/v1/watches/{name}` | watch | the consumer's named watches |
| `PUT`, `DELETE /ops/v1/watches/{name}` | watch | create or replace (scope changes give events), delete |

A watch is a subscription owned by the operator (`owner_kind = 'operator'`), matched by the same engine as the app's
flight subscriptions; its `lastSeq` is the stored "what changed since" position. Push and the device API ignore it.

## Configuration

Environment variables, listed in `.env.example`. Required: `DATABASE_HOST` (loopback only: the database connection
runs without TLS), `DATABASE_PORT`, `DATABASE_NAME`, `DATABASE_USERNAME`, `DATABASE_PASSWORD`, `BLINKHUB_PORT`,
`BLINKHUB_PUBLIC_BASE_URL`, `HTTP_USER_AGENT`. Optional groups: `NMS_*` (NOTAM provider, off unless
`NMS_ENABLED=true`), `TELEGRAM_*` (off while the token is empty), `ATTEST_ALLOW_DEVELOPMENT`, `APNS_ENABLED` (push;
off by default; keys come from `$CREDENTIALS_DIRECTORY`, see `deploy/README.md`), `OPS_API_ENABLED` and
`OPS_REQUESTS_PER_MINUTE` (operator API; off by default). A missing or malformed
value stops the process with a message that names the variable, never its value. On the server the values live in
root-only environment files outside the repository.

This repository is public: no credentials, account identifiers or server details are ever committed (gitleaks runs
in the pre-commit hook and before every push).
