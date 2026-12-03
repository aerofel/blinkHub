# blinkHub restart plan

Status: revised proposal, 2026-12-01 (second revision, after the owner's decisions; see §13). Nothing in this document has been implemented. It plans the restart of blinkHub as the data feed of the starLOG iOS app (aviation weather, NOTAMs, SIGMETs, volcanic ash and tropical cyclone advisories), as described in [`starlog-contract.md`](starlog-contract.md).

This repository will become public. This document contains no credentials, account identifiers, contact details or server internals. Provider-specific NOTAM details are kept in a private note outside the repository.

Verification legend: **[verified]** = checked on 2026-12-01 against the primary source (release feed, official documentation, the live service, or the server itself); **[estimate]** = reasoned figure, not measured; **[unverified]** = could not be confirmed.

Xcode skills used for the Swift review: `modernize-tests`.

---

## 1. Current state and decision

### 1.1 What the code does today

A 2020 Vapor 4 starter (three commits, about 950 lines of Swift, a third commented out), SwiftPM package `blinkServe`.

| Area | What exists |
|---|---|
| Endpoints | Template routes; unauthenticated CRUD on `/wx/:icao/:ct` (weather text keyed by ICAO code and a category); whole-table dumps (`/aircraft`, `/testac`, `/weather/:icao`). |
| Data sources | None. Weather text is pushed in by an external collector through `PATCH /wx/:icao/:ct`. No NOAA client, no NOTAM, no SIGMET, no jobs. |
| Database | MySQL/MariaDB through Fluent, mapped onto another application's tables (`j_*`). One migration that does not match its model. |
| Telegram | Telegrammer library, send-only: a formatted copy of a new weather report goes to every chat that registered a filter of type `WN` for that ICAO code; plus debug messages. |
| Tests | One XCTVapor test that cannot run without a database and a bot token. |
| Packaging | Dockerfile on `swift:5.2-bionic`; no `.gitignore`. |

Versions: swift-tools 5.2, Vapor 4.10.0, Fluent 4.0.0, fluent-mysql-driver 4.0.0-rc.2, swift-nio 2.18, async-http-client 1.1.1, Telegrammer on a branch pin.

Defects: no authentication; an SQL-injection function (not routed); database writes and Telegram sends started without waiting for them; database TLS verification switched off; side effects on `GET`; a hard-coded Telegram chat id; force-unwraps and a `try!` global; `EventLoopFuture` style throughout; `print` logging.

### 1.2 Decision

Nothing uses the old code. **The restart deletes all of it**: sources, tests, Dockerfile, compose file, the `j_*` table mapping. Git history keeps it. One idea is carried over and rebuilt properly as a module: weather notifications to Telegram chats subscribed per ICAO code (§9).

### 1.3 Tests

Following the `modernize-tests` guidance, the new suite is Swift Testing from the first commit:

- `import Testing` and `import VaporTesting` (a product of Vapor 4.122) **[verified]**; no `XCTestCase`.
- Suites are `struct`s; setup in `init()`; no implicitly unwrapped properties.
- `@Test` with sentence-style raw identifiers for multi-word names, for example `` @Test func `Weather route answers 304 for a matching ETag`() async throws ``.
- `#expect(...)`; `try #require(...)` where a test cannot continue; `#expect(throws:)` for errors.
- `@Test(arguments:)` for the table-driven parsers and mappers.
- Suites sharing the database are `@Suite(.serialized)`; pure suites run in parallel.
- Upstream payloads come from recorded fixtures, never from live services.

---

## 2. Target versions

Checked on 2026-12-01 against release feeds, swift.org and package manifests.

| Component | Recommended | Notes |
|---|---|---|
| Swift toolchain (Linux) | **6.4.3** (2026-11-20) | Latest stable; 6.4.0 shipped 2026-09-15. [swift.org/install/linux](https://www.swift.org/install/linux/) **[verified]** |
| swift-tools-version | 6.2, Swift 6 language mode | required by async-http-client 1.37 **[verified]** |
| Vapor | **4.122.x** (4.122.4, 2026-11-17) | latest stable **[verified]** |
| Fluent | 4.13.0 (FluentKit 1.57.0) | **[verified]** |
| **fluent-mysql-driver** | **4.8.0** (2025-08-26) | with mysql-kit 4.10.2 (2026-10-22) and mysql-nio 1.9.3 (2026-11-05) **[verified]**. The driver itself is quiet but its two lower layers are maintained. |
| MariaDB | **11.4 LTS** (already on the server) | long-term support series |
| swift-nio | 2.105.x | transitive **[verified]** |
| async-http-client | 1.37.1 | all outbound HTTP **[verified]** |
| swift-crypto, swift-certificates, swift-asn1 | current (swift-crypto 5.2.0) | App Attest verification; all already in Vapor's dependency graph **[verified]** |
| APNs | `vapor/apns` 5.1.0 | **[verified]** |
| Telegram | no library; Bot API 10.4 called directly | §9 |
| Tests | Swift Testing + `VaporTesting` | §1.3 |
| Secret scanner | gitleaks 8.30.x | §11 |

Release feeds: [vapor](https://github.com/vapor/vapor/releases), [fluent-mysql-driver](https://github.com/vapor/fluent-mysql-driver/releases), [mysql-kit](https://github.com/vapor/mysql-kit/releases), [mysql-nio](https://github.com/vapor/mysql-nio/releases), [swift-nio](https://github.com/apple/swift-nio/releases), [async-http-client](https://github.com/swift-server/async-http-client/releases), [apns](https://github.com/vapor/apns/releases), [swift](https://github.com/swiftlang/swift/releases).

**Vapor 5 is not stable.** First beta 2026-09-15, latest 5.0.0-beta.4 (2026-10-13). The Vapor team does not recommend it for production yet, gives no timeline, and the Fluent integration is unfinished. Vapor 4 keeps receiving fixes. Sources: [Vapor 5 Beta](https://blog.vapor.codes/posts/vapor-5-beta/), [What's New in Vapor 5 Beta](https://blog.vapor.codes/posts/whats-new-in-vapor-5-beta/). **[verified]**

**Build on Vapor 4.122 with Swift 6.4.3**, written so that a later move to Vapor 5 is mechanical: async/await only, `Sendable` throughout under Swift 6 language mode, plain async route handlers, services passed explicitly, no global state, no `wait()`.

Not used: PostgreSQL, Redis, Vapor Queues, Docker, any Telegram library.

---

## 3. Data sources

### 3.1 NOAA Aviation Weather Center — METAR, TAF, SIGMET

Source: [Data API documentation](https://aviationweather.gov/data/api/) and its [OpenAPI document](https://aviationweather.gov/data/schema/openapi.yaml) (v4.0). **[verified]**, with live requests on 2026-12-01.

Rules of use:

- No account, no key. **100 requests per minute**; exceeding it gets the client blocked. Most endpoints return at most **400 entries**.
- A custom `User-Agent` is asked for. blinkHub sends `blinkHub/<version> (+<contact URL>)`.
- Host `aviationweather.gov` without `www`. `204` = valid request, no data.
- For bulk data, consumers are asked to use the **cache files**.

Cache files (`/data/cache/…`; gzip files served as `application/octet-stream` with `ETag` and `Last-Modified`; sizes measured 2026-12-01):

| File | Content | Refresh | Size |
|---|---|---|---|
| `metars.cache.csv.gz` | all current METARs (about 4,900 stations) | each minute | 253 KB |
| `tafs.cache.xml.gz` | all current TAFs (about 2,900) | each minute | 331 KB |
| `sigmets.cache.json.gz` | all current SIGMETs, international and US domestic (140 that day, 69 FIRs) | each minute | 28 KB |
| `stations.cache.json.gz` | station list | daily | 359 KB |
| `gairmets.cache.xml.gz`, `aircraftreports.cache.*.gz` | G-AIRMET, PIREP | each minute | later |

API endpoints (`/api/data/…`): `metar`, `taf`, **`sigmet`** (all SIGMETs), `gairmet`, `airmet` (Alaska only), `pirep`, `stationinfo`, `airport` and several US-only products. **`isigmet` and `airsigmet` are marked `deprecated` in the v4.0 schema** **[verified]**: the request for an "isigmet" job is met by the unified SIGMET feed, which contains the international SIGMETs.

**Ingestion.** blinkHub mirrors the world from the cache files with conditional requests and answers every client from its own database:

| Feed | File | Interval | Parser |
|---|---|---|---|
| METAR | `metars.cache.csv.gz` | 2 min | CSV |
| TAF | `tafs.cache.xml.gz` | 5 min | XML (SAX) |
| SIGMET | `sigmets.cache.json.gz` | 2 min | JSON |
| Stations | `stations.cache.json.gz` | daily | JSON |

About one request per minute against a limit of 100. An unchanged file answers `304`.

Mapping to the contract:

- **METAR**: `station` ← `station_id`; `raw` ← `raw_text`; `observedAt` ← `observation_time`; `isCorrected` ← `corrected`, cross-checked against the raw text.
- **TAF**: `issuedAt`, `validFrom`, `validTo` from the feed; `isAmended` / `isCorrected` / `isCancelled` from the raw text. "Previous TAF" comes from blinkHub's own history and is missing until two issues have been seen.
- **SIGMET**: `id` = `<firId>-<seriesId>-<validTimeFrom epoch>-<area letter>` (the shape of the contract's example); `phenomenon` = qualifier + hazard; `baseFL` / `topFL` = feet ÷ 100; `movement` from `dir` / `spd` / `chng`; polygon from `coords` with the closing point removed and the order changed to the contract's `[lat, lon]`; one object per area; `undrawn` when there are no usable coordinates.

### 3.2 SIGMET coverage and handling

- The feed holds the SIGMETs of every FIR that NOAA receives through the international exchange, including volcanic-ash (`VA`) and tropical-cyclone (`TC`) SIGMETs. On 2026-12-01 all 140 had decoded coordinates (median 7 points, maximum 161). **[verified for that day]**
- It is a relay without a completeness guarantee. `complete: true` can only mean "everything NOAA currently publishes".
- AIRMETs exist only for the US.
- **Cancellation**: a `CNL SIGMET <n>` bulletin marks the referenced SIGMET cancelled and produces a `cancel` event. A SIGMET that only disappears from the file before its end time is kept until `validTo` (it may be an upstream gap). How cancellations appear in the JSON feed must be confirmed on recorded data. **[unverified]**
- **Geometry**: see §5.2. The corridor test is done in Swift on the sphere, not in SQL.
- A second, independent copy of the world's SIGMET bulletins as plain text exists on the NOAA gateway described in §3.4 (directories `ws`, `wc`, `wv`). It can later serve as a cross-check for SIGMETs that the decoded feed drops. **[verified that the directories exist and are current]**

### 3.3 NOTAMs — FAA NOTAM Management Service API

The technical details (hosts, authentication, endpoints, limits, mapping, onboarding steps) are in a **private note kept outside this repository**. Summary of what shapes the design:

- Access is granted for a **test environment** first; production access is a separate request once testing is complete. Credentials are an OAuth 2.0 client id and secret; the access token is short-lived.
- The interface is **request/response only**: a query by filters, a "changed since" delta, and a full load. There is no push.
- NOTAMs come as GeoJSON features (or AIXM 5.1) and include the ICAO-format text.
- **Pull rates are strictly limited** (a delta every few minutes, a full load once a day). Per-airport polling is therefore impossible.
- Expired NOTAMs do not appear in deltas; blinkHub ends them itself from their validity and reconciles against the daily full load.
- The provider states that it is **not the authoritative source for non-US NOTAMs** and that some foreign series never reach it.
- Redistribution is permitted, but the data must not be presented as FAA data.

Decisions (2026-12-01):

- **NMS is the only NOTAM source.**
- **Scope: the `INTERNATIONAL` classification** (ICAO-format NOTAMs). US domestic, FDC and military NOTAMs are out of scope; the schema keeps a `classification` column and a setting (`NMS_CLASSIFICATIONS`) as the only provision.
- **What is served: all NOTAMs for the monitored airports and FIRs**, where "monitored" is the union of client subscriptions and a configurable watch list (`watch_location` table, managed with `blinkhub watch add|remove|list`).
- Because of the pull limits, blinkHub **mirrors the whole classification** (one delta request covers every location) and filters when serving. The watch list decides what is pushed, reported in status and sent to Telegram; it does not limit what is stored. A newly subscribed airport is therefore served at once.
- The test instance uses the provider's test environment, the production instance the production environment. They never share credentials, so they never share a rate limit.

Open mapping points (format of the NOTAM number, the reference of a NOTAMR/NOTAMC, whether the ICAO text is the originator's text) are listed in the private note and are settled on real data in Phase 3.

### 3.4 Volcanic ash and tropical cyclone advisories (VAA, TCA)

Requirement: all advisories of all nine VAACs and all seven TCACs, with the Pacific as the main area of operation (VAAC Wellington, Darwin, Tokyo; TCAC Nadi, Darwin, Honolulu).

**Recommended source: the NOAA/NWS Telecommunication Gateway file server**, which publishes the bulletins exchanged on the WMO network as plain text, one file per bulletin header, over HTTPS, without an account:

- VAA: `https://tgftp.nws.noaa.gov/data/raw/fv/`
- TCA: `https://tgftp.nws.noaa.gov/data/raw/fk/`

Checked live on 2026-12-01 **[verified]**:

| Centre | Header (issuer) | State on 2026-12-01 |
|---|---|---|
| VAAC Darwin | `FVAU` (ADRM) | current, issued that day |
| VAAC Wellington | `FVPS` (NZKL) | present (latest a routine test message, 18 Nov) |
| VAAC Tokyo | `FVFE` (RJTD) | current, issued the day before |
| VAAC Washington | `FVXX` (KNES) | current |
| VAAC Anchorage | `FVAK` (PAWU) | present |
| VAAC Montréal | `FVCN` (CWAO) | present |
| VAAC London | `FVXX` (EGRR) | present |
| VAAC Toulouse | `FVXX` (LFPW) | present |
| VAAC Buenos Aires | `FVAG` (SABM) | current |
| TCAC Nadi | `FKPS` (NFFN) | current |
| TCAC Darwin | `FKAU` (ADRM) | present |
| TCAC Honolulu | `FKPA` (PHFO) | present |
| TCAC Tokyo | `FKPQ` (RJTD) | present |
| TCAC Miami | `FKNT`, `FKPZ` (KNHC) | present |
| TCAC New Delhi | `FKIN` (VIDP) | present |
| TCAC La Réunion | `FKIO` (FMEE) | present |

The files are the ICAO Annex 3 advisory text itself, for example:

```
FVAU04 ADRM 010203
VA ADVISORY
DTG: 20261201/0203Z
VAAC: DARWIN
VOLCANO: KARANGETANG 267020
PSN: N0247 E12524
ADVISORY NR: 2026/68
EST VA CLD: SFC/FL080 N0248 E12524 - N0248 E12526 - N0240 E12524 - N0243 E12519 MOV SW 10KT
FCST VA CLD +6 HR: 01/0740Z SFC/FL080 N0248 E12527 - N0219 E12520 - …
NXT ADVISORY: NO LATER THAN 20261201/0803Z=
```

Other sources considered:

| Source | Verdict |
|---|---|
| NOAA Data API (`aviationweather.gov/api/data`) | No VAA or TCA product. **[verified]** |
| NWS API (`api.weather.gov/products/types/VAA`, `…/TCA`) | Product types exist, but only for US-issued advisories; not worldwide. **[verified]** |
| Same gateway, directories `lu` and `lk` | The IWXXM (XML) form of VAA and TCA. Present **[verified]**. A later option if the text form proves hard to parse. |
| WIFS (WAFS Internet File Service) | The official channel (TAC and IWXXM collections, API key). Accounts are limited to defined aeronautical user categories. Worth requesting if the operator qualifies; not required for the first version. |
| Each centre's own website | Sixteen different sites, formats and terms. Not needed, since the gateway carries all of them. |

**Ingestion plan** (feed `advisory`, every 5 minutes):

1. Fetch the two directory listings (two requests) and compare each file's modification time with the stored one.
2. Fetch changed files. A file holds only the **latest** bulletin for its header, so an advisory replaced within one polling interval would be missed; at 5 minutes this is acceptable, and it is the reason the interval is not longer.
3. Classify by the first line after the header: `VA ADVISORY` and `TC ADVISORY` are parsed; anything else under these headers (for example a regional cyclone outlook) is ignored and counted.
4. Parse the fixed labels: issue time (`DTG`), centre, subject (volcano name and number, or cyclone name), position, advisory number, observed and forecast areas with their flight levels and times, next advisory time. Unknown lines are kept in the raw text and never cause a rejection.
5. `STATUS: TEST` and `STATUS: EXER` advisories are stored and flagged, and are not served unless a client asks for them.
6. A new advisory number for the same subject and centre supersedes the previous one. Without a successor, an advisory ends at its last forecast time (issue time + 18 h for VAA, + 24 h for TCA); "NO FURTHER ADVISORIES" ends the series at that time too.
7. Files whose bulletin time is older than 48 hours are ignored (the directory keeps years-old files).

The raw text is always served; decoded areas are extras, in line with the contract's principle.

**Legal position.** The gateway is a public US government server and the bulletins are operational meteorological information exchanged for the safety of international air navigation. Each advisory originates from a national service (for example the Australian, New Zealand, Japanese or Fijian one). blinkHub therefore always shows the issuing centre, does not present the data as its own or as NOAA's, and uses it for flight safety information only. If starLOG is ever sold commercially, the originators' terms should be reviewed. There is no service level on the gateway.

**Contract addition** (to agree with the starLOG side): a new wire object and event kind.

```jsonc
// Advisory (kind "vaa" | "tca")
{ "id": "ADRM-FVAU04-20261201T0203Z", "type": "vaa",
  "centre": "DARWIN", "issuer": "ADRM", "subject": "KARANGETANG 267020",
  "advisoryNumber": "2026/68", "issuedAt": "2026-12-01T02:03:00Z",
  "position": [2.78, 125.40],
  "areas": [ { "step": "obs", "validAt": "2026-12-01T01:40:00Z", "baseFL": 0, "topFL": 80,
               "polygon": [[2.80, 125.40], …] },
             { "step": "+6",  "validAt": "2026-12-01T07:40:00Z", "baseFL": 0, "topFL": 80, "polygon": […] } ],
  "nextAt": "2026-12-01T08:03:00Z", "isTest": false, "isFinal": false,
  "raw": "FVAU04 ADRM 010203\nVA ADVISORY\n…", "source": { "provider": "noaa-tg", "fetchedAt": "…" } }
```

`GET /v1/advisories?corridor=…&halfWidthNM=…&types=vaa,tca`; advisories are also part of the snapshot and of `/changes` (event kind `advisory`), and `"vaa"` / `"tca"` become valid entries of a subscription's `products`.

---

## 4. Deployment target (read-only inspection, 2026-12-01)

| Item | Finding |
|---|---|
| OS / architecture | Ubuntu 22.04 LTS, x86_64 (standard support ends April 2027). |
| Capacity | Ample CPU and memory. `/opt` has plenty of free space; the system volume has little. |
| systemd | 249: template units, `LoadCredential` and the sandbox options used below are available. |
| Swift | A per-user `swiftly` installation exists. The plan installs a system-wide toolchain under `/opt/swift` instead (§10.2). |
| Build libraries | `zlib1g-dev`, `libxml2-dev`, `libssl-dev` are installed. |
| Docker | Not installed. |
| Apache | 2.4, a release older than 2.4.58 (matters in §6.7), event MPM. Enabled: `proxy`, `proxy_http`, `headers`, `http2`, `ssl`, `deflate`, `rewrite`, `reqtimeout`. **Available but not enabled: `brotli`, `proxy_wstunnel`.** |
| TLS | certbot 1.21 (defaults to RSA keys). |
| MariaDB | **11.4 LTS**, listening on `127.0.0.1:3306`, server character set `utf8mb4`. |
| `/opt/blinkHub` | Does not exist yet. |
| Ports | Loopback ports 8280 and 8281 are free. |
| DNS | The record for the production host name does not resolve to the server yet. It must be corrected before a certificate can be issued (§10.5). |

---

## 5. Database design (MariaDB)

### 5.1 Setup that already exists

The databases and accounts are created by the owner with a script, outside this plan:

| | Production | Test |
|---|---|---|
| Database | `blinkhub` | `blinkhub_test` |
| Account | `blinkhub` | `blinkhub_test` |

Each account exists for `localhost` and `127.0.0.1` and has all privileges on its own database only. Collation `utf8mb4_unicode_ci`. The server listens on `127.0.0.1:3306`.

The application reads exactly these variables (from `/etc/blinkhub/prod.env` and `/etc/blinkhub/test.env`, `root:root`, mode `0600`):

```
DATABASE_HOST   DATABASE_PORT   DATABASE_NAME   DATABASE_USERNAME   DATABASE_PASSWORD
```

Connection notes:

- TCP to `127.0.0.1`, so the connection never leaves the machine. The driver's default is to negotiate TLS and verify the certificate; on loopback this is switched off **explicitly** (`tlsConfiguration: nil`) with a comment saying why, and the configuration loader refuses to start with TLS off when `DATABASE_HOST` is not a loopback address.
- Pool: two connections per event loop.
- Every session runs in UTC; all times are stored as UTC `DATETIME(6)`.

### 5.2 Geometry: plain bounding-box columns plus GeoJSON, not spatial types

Options were MariaDB spatial columns (`POLYGON` / `GEOMETRY` with SRID 4326 and a `SPATIAL` index) or bounding-box columns with the geometry kept as GeoJSON in a JSON column.

**Recommendation: bounding-box columns + GeoJSON, with the exact test in Swift.** Reasons:

1. **The question to answer cannot be asked in MariaDB SQL anyway.** "Is this SIGMET within 300 NM of this route?" needs great-circle distances. MariaDB's spatial functions work on a flat plane in degrees; the SRID is stored but does not change the arithmetic **[from product knowledge; not re-checked in the documentation today]**. The precise test would be Swift code even with spatial columns.
2. **The antimeridian.** Pacific operations cross 180° routinely. Planar polygons and R-tree indexes break there; code that handles longitude wrap explicitly does not.
3. **Fluent has no spatial types.** Spatial columns would mean raw SQL for every read and write and binary geometry decoding by hand. `DOUBLE` and `JSON` columns work with ordinary Fluent models.
4. **Size.** A few hundred active SIGMETs and a few dozen advisories. They are read into memory once per ingestion and filtered in microseconds; a spatial index would never be used.
5. **Constraints.** A `SPATIAL` index requires a `NOT NULL` column, but SIGMETs without a drawable area exist.
6. **Portability.** MariaDB and MySQL 8 disagree on axis order for SRID 4326. GeoJSON (RFC 7946, `[lon, lat]`) has one meaning everywhere.

So every product may carry:

- `geometry` — a GeoJSON geometry (`Polygon`, `MultiPolygon`, `Point`, or `GeometryCollection`) in a `JSON` column, in RFC 7946 order;
- `bbox_min_lat`, `bbox_max_lat`, `bbox_min_lon`, `bbox_max_lon` — `DOUBLE`, for coarse filtering in SQL and for debugging;
- `bbox_wraps` — set when the shape crosses the antimeridian (then `bbox_min_lon > bbox_max_lon`).

The Swift side is one small, pure module (`Geo`): bounding box with wrap, point in polygon on the sphere, cross-track distance from a point to a great-circle segment, and "polygon within N nautical miles of a polyline". It is covered by parameterised tests, including antimeridian and polar cases, and is a candidate for the package shared with starLOG (§8).

### 5.3 Conventions

- `ENGINE=InnoDB`, `DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci` on every table.
- Codes and keys (ICAO indicators, kinds, natural keys) are `CHARACTER SET ascii COLLATE ascii_bin`: exact comparison and small indexes. Report text is `utf8mb4`.
- Times are `DATETIME(6)` in UTC. `TIMESTAMP` is avoided (range limit, implicit time-zone conversion).
- `JSON` columns for flexible parts (in MariaDB this is `LONGTEXT` with a validity check).
- UUIDs are `BINARY(16)`. Booleans are `TINYINT(1)`. Enumerations are short `VARCHAR` columns with a `CHECK` constraint.
- MariaDB has no array type and no partial index: lists become child tables, and "active only" lookups use composite indexes that start with `status`.
- Schema statements are not transactional in MariaDB. Each migration is small and written to be repeatable (`IF NOT EXISTS`).
- Migrations are Fluent `AsyncMigration`s that execute the SQL below through SQLKit, so the schema in production is exactly the schema reviewed here. Ordinary reads and writes use Fluent models; bulk upserts use SQLKit (`INSERT … ON DUPLICATE KEY UPDATE`).

### 5.4 Envelope pattern

Every item blinkHub serves is one row in `product` (identity, raw text, validity, lifecycle, change sequence, provenance, optional geometry). Typed tables (`metar`, `taf`, `sigmet`, `advisory`, `notam`) extend it one-to-one with the columns worth querying. Delta sync, events, retention and bookkeeping work on `product` alone, so **a new product type needs no schema change to be stored and served**: it is a new `kind` with its decoded fields in `attrs`. A typed table is added only when a field needs an index.

### 5.5 DDL

```sql
-- ---------- provenance ----------
CREATE TABLE IF NOT EXISTS source (
  id       SMALLINT UNSIGNED NOT NULL PRIMARY KEY,
  code     VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,  -- 'noaa-awc' | 'noaa-tg' | 'faa-nms' | 'blinkhub'
  name     VARCHAR(100) NOT NULL,
  enabled  TINYINT(1) NOT NULL DEFAULT 1
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS ingestion_run (
  id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  source_id      SMALLINT UNSIGNED NOT NULL,
  feed           VARCHAR(48) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,   -- 'metar' | 'taf' | 'sigmet' | 'stations' | 'advisory' | 'notam-delta' | 'notam-full'
  started_at     DATETIME(6) NOT NULL,
  finished_at    DATETIME(6) NULL,
  status         VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'running',
  http_status    SMALLINT NULL,
  bytes_in       BIGINT NULL,
  items_seen     INT NULL,
  items_new      INT NULL,
  items_changed  INT NULL,
  items_ended    INT NULL,
  window_from    DATETIME(6) NULL,
  window_to      DATETIME(6) NULL,
  error          TEXT NULL,
  CONSTRAINT ck_run_status CHECK (status IN ('running','ok','not-modified','partial','failed')),
  CONSTRAINT fk_run_source FOREIGN KEY (source_id) REFERENCES source (id),
  KEY ix_run_feed (source_id, feed, started_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS feed_state (
  source_id             SMALLINT UNSIGNED NOT NULL,
  feed                  VARCHAR(48) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  watermark             DATETIME(6) NULL,        -- "changed since" position for delta feeds
  etag                  VARCHAR(255) NULL,       -- conditional requests
  last_modified         DATETIME(6) NULL,
  detail                JSON NULL,               -- per-file modification times for directory feeds
  last_ok_at            DATETIME(6) NULL,
  consecutive_failures  INT NOT NULL DEFAULT 0,
  PRIMARY KEY (source_id, feed),
  CONSTRAINT fk_feed_source FOREIGN KEY (source_id) REFERENCES source (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- One row. Locked FOR UPDATE by every writing transaction: it is both the single-writer lock
-- and the change-sequence counter (§5.6).
CREATE TABLE IF NOT EXISTS writer_state (
  name        VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL PRIMARY KEY,   -- 'products'
  change_seq  BIGINT UNSIGNED NOT NULL DEFAULT 0,
  updated_at  DATETIME(6) NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS worker_state (        -- how far each internal consumer has read
  name        VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL PRIMARY KEY,   -- 'event-matcher' | 'telegram-notifier'
  change_seq  BIGINT UNSIGNED NOT NULL DEFAULT 0,
  updated_at  DATETIME(6) NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ---------- reference ----------
CREATE TABLE IF NOT EXISTS location (
  id           INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  kind         VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,   -- 'aerodrome' | 'fir' | 'station'
  icao         VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  iata         VARCHAR(3)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  name         VARCHAR(120) NULL,
  country      VARCHAR(2)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  lat          DOUBLE NULL,
  lon          DOUBLE NULL,
  elevation_m  INT NULL,
  has_metar    TINYINT(1) NOT NULL DEFAULT 0,
  has_taf      TINYINT(1) NOT NULL DEFAULT 0,
  source_id    SMALLINT UNSIGNED NULL,
  updated_at   DATETIME(6) NOT NULL,
  UNIQUE KEY uq_location (kind, icao),
  CONSTRAINT ck_location_kind CHECK (kind IN ('aerodrome','fir','station'))
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS watch_location (      -- the configurable watch list
  kind        VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,    -- 'aerodrome' | 'fir'
  icao        VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  note        VARCHAR(200) NULL,
  created_at  DATETIME(6) NOT NULL,
  PRIMARY KEY (kind, icao)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ---------- envelope ----------
CREATE TABLE IF NOT EXISTS product (
  id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  kind           VARCHAR(16)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,  -- 'metar' | 'taf' | 'sigmet' | 'vaa' | 'tca' | 'notam' | future kinds
  source_id      SMALLINT UNSIGNED NOT NULL,
  natural_key    VARCHAR(160) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,  -- stable identity within (kind, source)
  location_icao  VARCHAR(4)   CHARACTER SET ascii COLLATE ascii_bin NULL,      -- station, NOTAM item A, FIR, or issuing centre
  raw            MEDIUMTEXT NOT NULL,                                          -- original text; authoritative
  raw_sha256     BINARY(32) NOT NULL,                                          -- change detection
  issued_at      DATETIME(6) NULL,
  valid_from     DATETIME(6) NULL,
  valid_to       DATETIME(6) NULL,                                             -- NULL = permanent / not stated
  status         VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'active',
  ended_at       DATETIME(6) NULL,
  superseded_by  BIGINT UNSIGNED NULL,
  is_test        TINYINT(1) NOT NULL DEFAULT 0,                                -- test / exercise messages
  attrs          JSON NOT NULL DEFAULT '{}',                                   -- decoded fields without a typed column
  geometry       JSON NULL,                                                    -- GeoJSON geometry, [lon, lat]
  bbox_min_lat   DOUBLE NULL,
  bbox_max_lat   DOUBLE NULL,
  bbox_min_lon   DOUBLE NULL,
  bbox_max_lon   DOUBLE NULL,
  bbox_wraps     TINYINT(1) NOT NULL DEFAULT 0,                                -- crosses the antimeridian
  first_run_id   BIGINT UNSIGNED NULL,
  last_run_id    BIGINT UNSIGNED NULL,
  fetched_at     DATETIME(6) NOT NULL,                                         -- contract 'source.fetchedAt'
  last_seen_at   DATETIME(6) NOT NULL,
  change_seq     BIGINT UNSIGNED NOT NULL,
  CONSTRAINT ck_product_status CHECK (status IN ('active','superseded','cancelled','expired')),
  CONSTRAINT fk_product_source FOREIGN KEY (source_id) REFERENCES source (id),
  UNIQUE KEY uq_product_identity (kind, source_id, natural_key),
  UNIQUE KEY uq_product_change (change_seq),
  KEY ix_product_active (status, kind, location_icao),
  KEY ix_product_valid_to (status, valid_to),
  KEY ix_product_ended (status, ended_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Upstream structured payloads, kept apart so 'product' stays narrow.
CREATE TABLE IF NOT EXISTS product_payload (
  product_id  BIGINT UNSIGNED NOT NULL,
  format      VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,      -- 'geojson' | 'json' | 'iwxxm' | 'aixm-5.1'
  body        LONGTEXT NOT NULL,
  PRIMARY KEY (product_id, format),
  CONSTRAINT fk_payload_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ---------- typed extensions ----------
CREATE TABLE IF NOT EXISTS metar (
  product_id    BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  station       VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  observed_at   DATETIME(6) NOT NULL,
  report_type   VARCHAR(5) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'METAR',
  is_corrected  TINYINT(1) NOT NULL DEFAULT 0,
  is_auto       TINYINT(1) NULL,
  visibility_m  INT NULL,            -- decoded extras: event significance and Telegram text only
  ceiling_ft    INT NULL,
  wind_dir_deg  SMALLINT NULL,
  wind_kt       SMALLINT NULL,
  gust_kt       SMALLINT NULL,
  temp_c        FLOAT NULL,
  dewpoint_c    FLOAT NULL,
  qnh_hpa       FLOAT NULL,
  CONSTRAINT ck_metar_type CHECK (report_type IN ('METAR','SPECI')),
  CONSTRAINT fk_metar_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
  KEY ix_metar_station (station, observed_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS taf (
  product_id        BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  station           VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  issued_at         DATETIME(6) NOT NULL,
  valid_from        DATETIME(6) NOT NULL,
  valid_to          DATETIME(6) NOT NULL,
  is_amended        TINYINT(1) NOT NULL DEFAULT 0,
  is_corrected      TINYINT(1) NOT NULL DEFAULT 0,
  is_cancelled      TINYINT(1) NOT NULL DEFAULT 0,
  min_visibility_m  INT NULL,        -- worst forecast values, for significance
  min_ceiling_ft    INT NULL,
  CONSTRAINT fk_taf_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
  KEY ix_taf_station (station, issued_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS sigmet (               -- also AIRMET / G-AIRMET later; one row per area
  product_id      BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  wire_id         VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,   -- 'WAAF-3-1796100000-a'
  class           VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'sigmet',
  fir             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  fir_name        VARCHAR(80) NULL,
  issuer          VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  series          VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,          -- sequence as published
  area_index      SMALLINT NOT NULL DEFAULT 0,
  hazard          VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,              -- TS | TURB | ICE | MTW | VA | TC | DS | SS | CONV
  qualifier       VARCHAR(80) NULL,
  observed        TINYINT(1) NULL,                                                     -- OBS vs FCST
  base_fl         SMALLINT NULL,
  top_fl          SMALLINT NULL,
  move_dir        VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  move_kt         SMALLINT NULL,
  intensity       VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,              -- NC | WKN | INTSF
  valid_from      DATETIME(6) NOT NULL,
  valid_to        DATETIME(6) NOT NULL,
  undrawn         VARCHAR(400) NULL,                                                   -- location text when there is no geometry
  cancels_series  VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,              -- on a CNL bulletin
  cancelled_at    DATETIME(6) NULL,
  CONSTRAINT ck_sigmet_class CHECK (class IN ('sigmet','airmet','gairmet')),
  CONSTRAINT fk_sigmet_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
  KEY ix_sigmet_fir (fir, series),
  KEY ix_sigmet_valid (valid_to)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS advisory (             -- VAA and TCA; forecast steps live in product.geometry / attrs
  product_id       BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  wire_id          VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,  -- 'ADRM-FVAU04-20261201T0203Z'
  type             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,         -- 'vaa' | 'tca'
  centre           VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,         -- 'DARWIN', 'NADI', …
  issuer           VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,         -- 'ADRM'
  wmo_header       VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,         -- 'FVAU04'
  subject          VARCHAR(80) NOT NULL,                                               -- volcano name and number, or cyclone name
  advisory_number  VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NULL,             -- '2026/68'
  issued_at        DATETIME(6) NOT NULL,
  next_at          DATETIME(6) NULL,
  is_final         TINYINT(1) NOT NULL DEFAULT 0,                                      -- 'NO FURTHER ADVISORIES'
  position_lat     DOUBLE NULL,
  position_lon     DOUBLE NULL,
  CONSTRAINT ck_advisory_type CHECK (type IN ('vaa','tca')),
  CONSTRAINT fk_advisory_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
  KEY ix_advisory_subject (type, issuer, subject, issued_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS notam (
  product_id        BIGINT UNSIGNED NOT NULL PRIMARY KEY,
  upstream_id       VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NULL UNIQUE,     -- the provider's id
  classification    VARCHAR(16) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'INTERNATIONAL',
  account_id        VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NULL,            -- issuing office
  series            VARCHAR(1)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  number            INT NOT NULL,
  year              SMALLINT NOT NULL,
  type              VARCHAR(1)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,        -- N | R | C
  ref_series        VARCHAR(1)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  ref_number        INT NULL,
  ref_year          SMALLINT NULL,
  ref_product_id    BIGINT UNSIGNED NULL,
  location          VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,        -- first entry of item A
  affected_fir      VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  q_code            VARCHAR(5)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  q_traffic         VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  q_purpose         VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  q_scope           VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  q_lower_fl        SMALLINT NULL,
  q_upper_fl        SMALLINT NULL,
  q_lat             DOUBLE NULL,
  q_lon             DOUBLE NULL,
  q_radius_nm       SMALLINT NULL,
  valid_from        DATETIME(6) NOT NULL,
  valid_to          DATETIME(6) NULL,
  is_permanent      TINYINT(1) NOT NULL DEFAULT 0,
  is_estimated_end  TINYINT(1) NOT NULL DEFAULT 0,
  schedule          VARCHAR(400) NULL,                                                 -- item D as published
  lower_limit       VARCHAR(40) NULL,                                                  -- item F
  upper_limit       VARCHAR(40) NULL,                                                  -- item G
  text_e            TEXT NULL,                                                         -- item E
  published_at      DATETIME(6) NOT NULL,
  upstream_updated  DATETIME(6) NULL,
  cancelled_at      DATETIME(6) NULL,
  CONSTRAINT ck_notam_type CHECK (type IN ('N','R','C')),
  CONSTRAINT fk_notam_product FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE,
  KEY ix_notam_number (series, number, year, account_id),
  KEY ix_notam_fir (affected_fir),
  KEY ix_notam_published (published_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
-- The full ICAO text is product.raw; the upstream GeoJSON feature is in product_payload;
-- the footprint (upstream geometry, or the Q-line circle) is product.geometry with its bounding box.

CREATE TABLE IF NOT EXISTS notam_location (       -- every entry of item A
  product_id  BIGINT UNSIGNED NOT NULL,
  icao        VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  PRIMARY KEY (product_id, icao),
  KEY ix_notam_location (icao, product_id),
  CONSTRAINT fk_notam_location FOREIGN KEY (product_id) REFERENCES product (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ---------- applications, attestation, devices (§7) ----------
CREATE TABLE IF NOT EXISTS app (
  id                 SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  slug               VARCHAR(32)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL UNIQUE,     -- 'starlog'
  team_id            VARCHAR(10)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,            -- Apple App ID prefix
  bundle_id          VARCHAR(155) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  app_id_sha256      BINARY(32) NOT NULL UNIQUE,                                             -- SHA-256("<team_id>.<bundle_id>") = RP ID hash
  allow_development  TINYINT(1) NOT NULL DEFAULT 0,                                          -- accept development-environment keys
  apns_key_id        SMALLINT UNSIGNED NULL,
  apns_topic         VARCHAR(155) CHARACTER SET ascii COLLATE ascii_bin NULL,                -- normally the bundle id
  enabled            TINYINT(1) NOT NULL DEFAULT 1,
  created_at         DATETIME(6) NOT NULL,
  UNIQUE KEY uq_app_identity (team_id, bundle_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS apns_key (             -- metadata only; the .p8 file never enters the database
  id               SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
  team_id          VARCHAR(10) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  key_id           VARCHAR(10) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  credential_name  VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,   -- name under $CREDENTIALS_DIRECTORY
  enabled          TINYINT(1) NOT NULL DEFAULT 1,
  created_at       DATETIME(6) NOT NULL,
  UNIQUE KEY uq_apns_key (team_id, key_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS attest_challenge (
  id          BINARY(16) NOT NULL PRIMARY KEY,
  challenge   BINARY(32) NOT NULL,
  purpose     VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,          -- 'attest' | 'assert'
  created_at  DATETIME(6) NOT NULL,
  expires_at  DATETIME(6) NOT NULL,
  used_at     DATETIME(6) NULL,
  KEY ix_challenge_expires (expires_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS attested_key (
  id               BINARY(16) NOT NULL PRIMARY KEY,
  app_id           SMALLINT UNSIGNED NOT NULL,
  key_id           BINARY(32) NOT NULL,                                           -- SHA-256 of the public key (the App Attest key identifier)
  public_key       VARBINARY(128) NOT NULL,                                       -- P-256, X9.63 uncompressed
  environment      VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,    -- 'production' | 'development'
  counter          INT UNSIGNED NOT NULL DEFAULT 0,                               -- last accepted assertion counter
  receipt          BLOB NULL,                                                     -- for Apple's risk service, if ever used
  created_at       DATETIME(6) NOT NULL,
  last_assert_at   DATETIME(6) NULL,
  revoked_at       DATETIME(6) NULL,
  UNIQUE KEY uq_attested_key (app_id, key_id),
  CONSTRAINT ck_attested_env CHECK (environment IN ('production','development')),
  CONSTRAINT fk_attested_app FOREIGN KEY (app_id) REFERENCES app (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS device (
  id                   BINARY(16) NOT NULL PRIMARY KEY,
  app_id               SMALLINT UNSIGNED NOT NULL,
  attested_key_id      BINARY(16) NULL,                                           -- NULL only for administrator-issued devices
  platform             VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  app_version          VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NULL,
  apns_token           VARCHAR(200) CHARACTER SET ascii COLLATE ascii_bin NULL,
  apns_environment     VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NULL,    -- 'production' | 'sandbox'
  live_activity_token  VARCHAR(200) CHARACTER SET ascii COLLATE ascii_bin NULL,
  label                VARCHAR(80) NULL,                                          -- administrator note
  created_at           DATETIME(6) NOT NULL,
  updated_at           DATETIME(6) NOT NULL,
  last_seen_at         DATETIME(6) NULL,
  apns_invalid_at      DATETIME(6) NULL,
  revoked_at           DATETIME(6) NULL,
  UNIQUE KEY uq_device_key (attested_key_id),
  CONSTRAINT ck_device_platform CHECK (platform IN ('ios','macos')),
  CONSTRAINT fk_device_app FOREIGN KEY (app_id) REFERENCES app (id),
  CONSTRAINT fk_device_key FOREIGN KEY (attested_key_id) REFERENCES attested_key (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS device_token (         -- the bearer token of a device; only its hash is stored
  id            BINARY(16) NOT NULL PRIMARY KEY,
  device_id     BINARY(16) NOT NULL,
  token_sha256  BINARY(32) NOT NULL UNIQUE,
  issued_at     DATETIME(6) NOT NULL,
  expires_at    DATETIME(6) NOT NULL,
  last_used_at  DATETIME(6) NULL,
  revoked_at    DATETIME(6) NULL,
  KEY ix_token_device (device_id),
  CONSTRAINT fk_token_device FOREIGN KEY (device_id) REFERENCES device (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ---------- subscriptions and events (contract §5–6) ----------
CREATE TABLE IF NOT EXISTS subscription (
  id                  BINARY(16) NOT NULL PRIMARY KEY,
  device_id           BINARY(16) NOT NULL,
  flight_key          VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,   -- opaque hash chosen by the app
  corridor            JSON NULL,                                                    -- [[lat, lon], …] as sent
  half_width_nm       SMALLINT NULL,
  bbox_min_lat        DOUBLE NULL,
  bbox_max_lat        DOUBLE NULL,
  bbox_min_lon        DOUBLE NULL,
  bbox_max_lon        DOUBLE NULL,
  bbox_wraps          TINYINT(1) NOT NULL DEFAULT 0,
  package_created_at  DATETIME(6) NULL,
  limits              JSON NULL,
  products            JSON NOT NULL,                                                -- ["metar","taf","notam","sigmet","vaa","tca"]
  valid_until         DATETIME(6) NOT NULL,
  last_seq            BIGINT UNSIGNED NOT NULL DEFAULT 0,
  created_at          DATETIME(6) NOT NULL,
  updated_at          DATETIME(6) NOT NULL,
  UNIQUE KEY uq_subscription (device_id, flight_key),
  KEY ix_subscription_valid (valid_until),
  CONSTRAINT fk_subscription_device FOREIGN KEY (device_id) REFERENCES device (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS subscription_location (
  subscription_id  BINARY(16) NOT NULL,
  kind             VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,      -- 'aerodrome' | 'fir'
  icao             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  PRIMARY KEY (subscription_id, kind, icao),
  KEY ix_subscription_location (icao, kind, subscription_id),
  CONSTRAINT fk_subloc_subscription FOREIGN KEY (subscription_id) REFERENCES subscription (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS subscription_event (
  subscription_id  BINARY(16) NOT NULL,
  seq              BIGINT UNSIGNED NOT NULL,                                        -- strictly +1 per subscription
  event_id         BINARY(16) NOT NULL,
  kind             VARCHAR(24) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  icao             VARCHAR(4)  CHARACTER SET ascii COLLATE ascii_bin NULL,
  ref              VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NULL,
  action           VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  issued_at        DATETIME(6) NULL,
  created_at       DATETIME(6) NOT NULL,
  significance     VARCHAR(8)  CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  last_minute      TINYINT(1) NOT NULL DEFAULT 0,
  product_id       BIGINT UNSIGNED NULL,
  PRIMARY KEY (subscription_id, seq),
  KEY ix_event_created (created_at),
  CONSTRAINT fk_event_subscription FOREIGN KEY (subscription_id) REFERENCES subscription (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ---------- Telegram module (§9) ----------
CREATE TABLE IF NOT EXISTS telegram_chat (
  chat_id      BIGINT NOT NULL PRIMARY KEY,
  chat_type    VARCHAR(12) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,          -- private | group | supergroup | channel
  title        VARCHAR(255) NULL,
  language     VARCHAR(8) CHARACTER SET ascii COLLATE ascii_bin NULL,
  created_at   DATETIME(6) NOT NULL,
  last_seen_at DATETIME(6) NULL,
  blocked_at   DATETIME(6) NULL                                                     -- the bot was blocked or removed
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS telegram_watch (
  chat_id     BIGINT NOT NULL,
  icao        VARCHAR(4) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  kinds       VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT 'metar,taf',
  created_at  DATETIME(6) NOT NULL,
  PRIMARY KEY (chat_id, icao),
  KEY ix_telegram_watch_icao (icao),
  CONSTRAINT fk_watch_chat FOREIGN KEY (chat_id) REFERENCES telegram_chat (chat_id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
```

Natural keys: METAR `<station>|<observedAt>|<COR flag>`; TAF `<station>|<issuedAt>|<AMD/COR flags>`; SIGMET and advisory the wire id; NOTAM the upstream id.

### 5.6 Change sequence and delta sync

`product.change_seq` is the cursor behind every delta: the event matcher, the Telegram notifier and the `cursor` of `GET /notams` all read "products with `change_seq` greater than X".

A counter that is assigned before commit is unsafe with concurrent writers: a later number can commit first and a reader skips the earlier one. An `AUTO_INCREMENT` column or a MariaDB `SEQUENCE` has exactly this problem. The design avoids it without relying on either:

1. Every transaction that writes products starts with
   `SELECT change_seq FROM writer_state WHERE name = 'products' FOR UPDATE`.
   The row lock makes product writers strictly serial and is released automatically at commit or rollback.
2. The transaction gives each inserted or changed product the next numbers from that value and writes the new value back before committing.

Commit order therefore equals sequence order, the numbers have no gaps, and a crashed writer leaves nothing behind. The same lock keeps two processes from running one feed at the same time. Ingestion transactions are short (one feed file each), so serial writing costs nothing.

Readers never take the lock. Per-subscription event numbers (`subscription.last_seq`) are incremented inside the matcher's transaction in the same way.

### 5.7 Retention and purge

An hourly task, one transaction per table, deleting in batches:

| Data | Kept until |
|---|---|
| METAR | 48 h after `observed_at` |
| TAF | `valid_to` + 24 h; always the latest and previous per station while valid |
| SIGMET | `valid_to` + 48 h (cancel events stay resolvable for 48 h) |
| VAA / TCA | end of validity + 48 h |
| NOTAM, active | until ended (cancelled, replaced, expired, or absent from the daily full load) |
| NOTAM, ended | `ended_at` + 7 days |
| `product_payload` | with its product (cascade) |
| `subscription_event` | 48 h (contract §8) |
| `subscription` | `valid_until` + 6 h (contract §8) |
| `attest_challenge` | expiry + 1 h |
| `device_token`, expired or revoked | + 30 days |
| `device`, `attested_key` | until revoked and unused for 12 months |
| `ingestion_run` | 90 days |

A status task (each minute) moves products past `valid_to` to `expired`, which gives them a new `change_seq`. No partitioning is needed at this size (on the order of 10⁵ rows per large table).

### 5.8 Ingestion runtime

Each feed is a long-lived async task started with the application: sleep to the next slot with jitter, write an `ingestion_run` row, fetch with a conditional request, parse outside any transaction, then upsert inside one writer transaction (§5.6), update `feed_state`, and back off exponentially on failure. `INGEST_ENABLED=false` gives an API-only process. No queue system.

---

## 6. Client protocol

### 6.1 Constraints

starLOG may be on Inmarsat SwiftBroadband: a shared channel of a few hundred kbit/s at best, round trips of about a second, per-megabyte cost, dropped connections. Costs in order of importance: round trips; connection set-up (a full TLS 1.3 handshake is 3–5 KB, a resumed one under 1 KB **[estimate]**); payload bytes. The protocol therefore answers a sync in one request, sends only what changed, compresses, and is safe to repeat.

### 6.2 Encoding: JSON with Brotli

Measured on live NOAA data shaped as the contract's objects (bytes; `br-5` is Brotli at Apache's default quality):

| Payload | Encoding | Plain | gzip‑9 | br‑5 | br‑11 | zstd‑19 |
|---|---|---|---|---|---|---|
| 1 station (1 METAR + 2 TAF) | JSON | 1,080 | 439 | 393 | 372 | 434 |
| | CBOR | 927 | 434 | 380 | 364 | 432 |
| | Protobuf-style binary | 412 | 286 | 262 | 265 | 275 |
| 5 stations + 1 SIGMET | JSON | 5,901 | 1,437 | 1,325 | 1,221 | 1,368 |
| | CBOR | 5,121 | 1,483 | 1,369 | 1,258 | 1,408 |
| | Protobuf-style binary | 2,572 | 1,249 | 1,188 | 1,089 | 1,190 |
| 30 stations + 15 SIGMETs | JSON | 45,969 | 8,826 | 8,322 | 7,278 | 7,811 |
| | CBOR | 39,793 | 9,646 | 9,048 | 7,974 | 8,702 |
| | Protobuf-style binary | 22,245 | 8,874 | 8,446 | 7,457 | 8,140 |
| 300 stations + all SIGMETs | JSON | 420,743 | 63,171 | 58,098 | 47,196 | 51,023 |
| | CBOR | 363,502 | 66,973 | 61,590 | 51,274 | 56,237 |
| | Protobuf-style binary | 193,827 | 61,642 | 58,343 | 49,119 | 53,937 |

The payload is report text. Once compressed, JSON is as small as a binary encoding for route-sized payloads and smaller than CBOR; a binary format saves about 130 bytes on a single-station update, less than one resumed TLS handshake. Brotli beats gzip by 6–25 % and beats zstd at these sizes.

| Option | Verdict |
|---|---|
| **JSON + Brotli** | **Recommended.** The contract's format, one decoder in starLOG, readable with `curl`, transparent in `URLSession`. |
| CBOR | Rejected: larger than JSON after compression; no first-party Swift implementation. |
| Protocol Buffers | Not now: a small gain on tiny messages only, at the price of a schema compiler and a second decoder. Can be added later as another `Accept` type. |
| FlatBuffers | Rejected: built for random access into large buffers. |
| zstd, shared dictionaries | Not now: `URLSession` support unconfirmed **[unverified]**; no Apache module on the server. |

### 6.3 Transport

HTTPS only; HTTP/2 with HTTP/1.1 fallback; TLS 1.3 with session tickets; an **ECDSA P-256 certificate** to shorten the handshake; one `URLSession` for blinkHub in the app. HTTP/3 would suit the link better but Apache httpd does not offer it.

### 6.4 Compression negotiation

Standard HTTP: `Accept-Encoding: br, gzip` from the client (automatic in `URLSession`), `Content-Encoding` and `Vary: Accept-Encoding` from the server. **Apache compresses, the application does not** (Vapor 4 offers gzip only **[verified]**; the server's Apache has `mod_brotli`). One compressor, so nothing is compressed twice (§10.4).

### 6.5 Versioning and base URL

- Production: `https://hub.blink.aero/v1`. Test: `https://hub.blink.aero/test/v1` (a separate test host name can replace the prefix later without any change in the application).
- Major version in the path, `schemaVersion: 1` in every body, additive changes only within a major version.
- `GET /v1/meta` (no authentication): server version, supported optional features, limits, and the list of accepted apps' bundle ids.
- The contract becomes an OpenAPI 3.1 document (`docs/openapi.yaml`) with examples that the test suite validates.

### 6.6 Incremental sync

Built on the contract's own primitive, per-subscription events with a strictly increasing `seq`:

- **First load, one request**: `GET /v1/subscriptions/{id}/snapshot` → `{ metars, tafs, notams, sigmets, advisories, coverage, sigmetsComplete, lastSeq }`, read in one consistent database snapshot.
- **Every later sync, one request**: `GET /v1/changes?subscription={id}&after={lastSeq}&inline=1`. `inline=1` puts the full item in every event; superseded events for the same item may be omitted (coalescing); the client takes `lastSeq` from the response. Nothing changed: about 60 bytes compressed. `410`: sequence older than 48 h, fetch a snapshot.
- **Without a subscription**: `GET /notams?locations=…&cursor=…` as in the contract; the opaque cursor carries the change sequence and a hash of the location list (a list that grew gets `fullReload: true`, one that only shrank gets a delta). `GET /weather` gains an optional `since=`.
- **Expiry** is not an event: items carry their validity and the client drops them itself.

Server side: after each ingestion transaction the matcher finds the affected subscriptions (airport or FIR in the watch list; corridor test for SIGMETs and advisories), increments their `last_seq` and writes event rows.

### 6.7 Conditional requests

For endpoints without a cursor: a weak validator `ETag: W/"<16 hex chars of the SHA-256 of the JSON body>"`; `If-None-Match` → `304`. Apache's gzip filter appends `-gzip` to ETags on this Apache release (the directive that disables this exists only from 2.4.58) **[verified in the Apache documentation]**, so the application ignores a trailing `-gzip` or `-br` when comparing, and Brotli is configured with `BrotliAlterETag NoChange`. Responses carry `Cache-Control: private, no-cache`.

### 6.8 Integrity, retry, resume

- **In transit**: TLS 1.3; HTTP/2 framing and `Content-Length` reveal truncation.
- **Per payload**: `Blinkhub-Digest: sha-256=:<base64>:` over the **uncompressed** body (RFC 9530 syntax; a custom field name because the standard `Repr-Digest` covers the compressed bytes, which `URLSession` never exposes). The client discards a response whose digest does not match.
- **State check**: optional `inventory: { count, digest }` in snapshot and `/changes` answers, a hash over the sorted list of what the subscription should hold; a mismatch makes the client fetch a snapshot.
- **Retry**: all reads are `GET`; the client advances `lastSeq` only after a complete, verified response; `PUT`/`DELETE` on subscriptions are idempotent; device registration is idempotent by construction (§7). Client timeouts 30 s, retries at 2, 5, 15, 30, 60 s.
- **Resume** (built in Phase 7, §21 A): `POST /v1/subscriptions/{id}/bundle` keeps the snapshot of the minute for an hour as an immutable bundle compressed with Brotli 11 at `/v1/bundles/{bundleID}` (a random id; the strong ETag is the SHA-256 of the bytes), with `Accept-Ranges`; `URLSession` download tasks resume it by themselves.

### 6.9 Request scopes

Airport list and route corridor as in the contract; new optional `firs: […]` in the subscription for en-route NOTAMs (FIR indicators are also accepted in `locations`); optional `bbox=` on `/sigmets`, `/advisories` and `/weather`.

### 6.10 Push channels on a constrained link

The contract's channels are kept. On a constrained or expensive path the app does not hold the WebSocket open (a 30-second ping costs roughly 15–20 KB per hour **[estimate]**) and polls `/changes` every 15 minutes instead. Addition: `ping=<seconds>` (30–300) on the WebSocket URL.

### 6.11 Size estimates for a long-haul flight

30 watched airports, 300 NM corridor, 14 hours, sync every 15 minutes:

| Item | Uncompressed | Brotli | Basis |
|---|---|---|---|
| Weather + SIGMET snapshot (30 METAR, 60 TAF, 15 SIGMET) | 46 KB | **8 KB** | measured |
| NOTAM snapshot (about 1,200–1,700 NOTAMs) | 0.8–1.2 MB | **150–300 KB** | **[estimate]**, to be measured in Phase 3 |
| First load in total | about 1 MB | **160–310 KB** | normally on the ground |
| One 15-minute delta in cruise | 4–6 KB | **1–1.5 KB** | weather measured, NOTAM part estimated |
| Connection overhead per sync | | 0.6–1 KB resumed, about 3 KB full | **[estimate]** |
| **In-flight total, 14 h** | | **about 100–250 KB** | |

The contract as written, polled every 15 minutes without compression, deltas or a corridor filter, would be on the order of 3–10 MB per flight.

### 6.12 Differences from `starlog-contract.md`

Nothing here breaks the contract's wire objects. Items marked **change** alter something the contract states; the rest are additions.

| # | Contract v1 | This plan | Kind |
|---|---|---|---|
| 1 | Base URL `https://<host>/blinkhub/v1` | `https://hub.blink.aero/v1`; test `https://hub.blink.aero/test/v1` | **change** (the prefix is redundant on a dedicated host) |
| 2 | Bearer token "issued per pilot" by a sign-up flow | Token issued **per device** after Apple App Attest (§7); no pilot accounts | **change**, settles contract §9 |
| 3 | `POST /devices` → `{ deviceID }` | Device is created by `POST /v1/attest/register`, which returns `{ deviceID, token, expiresAt }`; `PUT /v1/devices/{id}` updates push tokens and app version | **change** |
| 4 | JSON, compression not mentioned | Brotli/gzip by `Accept-Encoding` | addition |
| 5 | First load = three pulls | `GET /subscriptions/{id}/snapshot`; the three pulls remain | addition |
| 6 | Events are hints unless `item` is inline | `inline=1` on `/changes`; coalescing | addition and clarification |
| 7 | `/weather`, `/sigmets` return everything each time | ETag / `304`, optional `since=` | addition |
| 8 | No payload integrity | `Blinkhub-Digest`; optional `inventory` | addition |
| 9 | Subscription has `airports` and `corridor` | optional `firs`; optional `bbox` on pulls | addition |
| 10 | WebSocket ping 30 s | optional `ping=`; advice for constrained links | addition |
| 11 | Products `metar, taf, notam, sigmet` | plus `vaa`, `tca`; new Advisory object, `/advisories`, event kind `advisory` (§3.4) | addition |
| 12 | NOTAM `id` is `{series, number, year}` | **Settled: kept as it is.** Only ICAO-format (international) NOTAMs are served, and they always have a series. US domestic and FDC NOTAMs are out of scope. | none |
| 13 | `coverage: complete` | For NOTAMs it means "the source answered for this location". The source is a relay for non-US NOTAMs: optional per-location `authority: "relay"`, and a notice in the app. | addition and clarification |
| 14 | SIGMET `complete: true` is authoritative | means "everything NOAA publishes" | clarification |
| 15 | Polygons are `[lat, lon]` | kept for v1; the server stores GeoJSON order and converts | none |
| 16 | "Latest and previous TAF" | "previous" exists once two issues have been seen | clarification |
| 17 | `source.provider`: `noaa`, `faa-nms`, `blinkhub` | plus `noaa-tg` for advisories. NOTAMs must not be labelled as official FAA output in the app. | addition and clarification |
| 18 | `401` → "sign-in needed" | `401` → the app refreshes its token with an assertion, or re-attests, silently; a message appears only if that fails | **change** in client behaviour |
| 19 | No data-source statement | `notices` in `/meta` (texts) and on data answers (ids); `feeds` (data age) in `/meta`, snapshot and `/changes` (contract §3.1, Phase 6) | addition |

---

## 7. Client authentication: Apple App Attest

Requirement: one token per device, issued from the app, and only genuine installs of known apps may connect. Several apps (several Team ID and bundle ID pairs) must be supported from the first day.

Reference: Apple, [Validating apps that connect to your server](https://developer.apple.com/documentation/devicecheck/validating-apps-that-connect-to-your-server) and the [Attestation Object Validation Guide](https://developer.apple.com/documentation/devicecheck/attestation-object-validation-guide) **[verified]**. The owner's Offto app and its Swift server already verify App Attest in production. blinkHub reuses that verifier code and its lessons, with one deliberate difference in how requests are authenticated (§7.1, §7.8).

### 7.1 Design choice: attest once, then a device token

| Option | Verdict |
|---|---|
| An assertion on every request, each with a fresh one-time challenge (what Offto does) | Rejected for blinkHub. It doubles the round trips (challenge, then request), adds about 300 bytes and a Secure Enclave signature to every request, and forces the app to send requests strictly one at a time so that the counter stays in order. That is right for Offto's few, sensitive writes; it is wrong for frequent small reads over satcom. |
| **Attest once → device token; refresh the token with an assertion** | **Recommended.** Ordinary requests carry a 43-character bearer token. Obtaining and renewing a token requires proof from the Secure Enclave key. |

### 7.2 Flow

**Registration** (needs a normal internet connection, because the app's `attestKey` call contacts Apple; done on the ground at first launch, in the background):

1. App: `DCAppAttestService.generateKey()` → `keyId`, stored in the Keychain.
2. `POST /v1/attest/challenge` → `{ challengeID, challenge, expiresIn: 300 }`. 32 random bytes, stored, single use.
3. App: `attestKey(keyId, clientDataHash: SHA256(challenge))` → attestation object.
4. `POST /v1/attest/register` with `{ challengeID, keyId, attestation, platform, appVersion }`.
5. Server: verify (§7.3), store the public key, create the device, answer `{ deviceID, token, expiresAt }`.
6. App: store the token in the Keychain (this device only, not synchronised).

The device id is **derived from the key**: the first 16 bytes of `SHA256("blinkhub-device-v1" ‖ keyId)`, the scheme Offto uses. The app can compute it without the server's answer, and the same key registering again returns the same device with a fresh token, so a lost response is harmless. A key can be attested only once (unique `key_id`); a failed attempt discards its key and starts with a new one.

**Normal requests**: `Authorization: Bearer <token>`. The server looks up the SHA-256 of the token.

**Token refresh** (works offline from Apple, so also over satcom): tokens last 30 days. When fewer than 7 days remain, or after a `401`:

1. `POST /v1/attest/challenge` (`purpose: "assert"`).
2. App: `generateAssertion(keyId, clientDataHash: SHA256(clientData))` where `clientData` is the JSON `{ "challenge": …, "deviceID": … }`.
3. `POST /v1/auth/token` with `{ keyId, clientData, assertion }` → new token; the old one stays valid for 24 hours so that an interrupted exchange cannot lock the device out.

To save a round trip on a slow link, the challenge for the next refresh is also returned in every token response and stays valid for the token's lifetime.

### 7.3 Verification

**Attestation** (Apple's steps, all implemented):

1. Decode the CBOR object (`fmt` must be `apple-appattest`; `attStmt.x5c`, `attStmt.receipt`, `authData`).
2. Validate the certificate chain in `x5c` up to Apple's **App Attest root certificate**, which is pinned in the repository (it is public).
3. `nonce = SHA256(authData ‖ SHA256(challenge))`; it must equal the octet string inside the leaf certificate's extension `1.2.840.113635.100.8.2`.
4. SHA-256 of the leaf certificate's public key (X9.62 uncompressed point) must equal `keyId`. The stored public key is taken from the leaf certificate, not from the COSE key in the authenticator data.
5. **`authData.rpIdHash` must equal `app.app_id_sha256` of one enabled row of the `app` table. This lookup is what identifies the app** and is how several Team ID and bundle ID pairs are supported: adding an app is adding a row.
6. `authData.counter` must be 0.
7. `authData.aaguid` must be `appattest` followed by seven zero bytes (production) or `appattestdevelop` (development). Development keys are accepted only when `app.allow_development` is set **and** the instance runs with `ATTEST_ALLOW_DEVELOPMENT=true` (the test instance).
8. `authData.credentialId` must equal `keyId`.
9. The challenge must exist, be unexpired and unused. It is consumed with one statement (`UPDATE attest_challenge SET used_at = ? WHERE id = ? AND used_at IS NULL AND expires_at > ?`, one affected row required) **before** the other checks, so a challenge is spent even when verification fails.

Parsing note from Offto: real authenticator data carries extra bytes after the key without the "extensions present" flag being set, so the parser reads the fixed fields up to the credential id and nothing beyond.

Apple's guide now lists a tenth step (an `apple_validation_category_01` value in the authenticator data's extensions). It is new; its exact handling is to be taken from the current documentation when the verifier is written. **[unverified in detail]**

**Assertion**:

1. Decode the CBOR object (`signature`, `authenticatorData`).
2. `nonce = SHA256(authenticatorData ‖ SHA256(clientData))`; verify the ECDSA P-256 signature with the stored public key, passing the nonce as the message (the verification hashes it once more, which is what Apple's signature covers).
3. `rpIdHash` must match the key's app.
4. **Replay protection**: the counter must be greater than the stored one. The update is a single statement, `UPDATE attested_key SET counter = ? WHERE id = ? AND counter < ?`; zero affected rows means a replay or a lost race. The answer is then "retry with a new challenge", not a permanent refusal. On the app side, assertion calls go through a first-in-first-out queue so counters leave in order; an actor alone does not guarantee that.
5. The challenge inside `clientData` must be valid and unused.

### 7.4 Implementation

- Crypto and X.509 with **swift-crypto, swift-certificates and swift-asn1**, all first-party Apple packages that work on Linux and are already dependencies of Vapor. Offto's server uses exactly these.
- CBOR: the two objects use a tiny subset (maps, arrays, byte strings, text strings, unsigned integers). Offto has a hand-written reader of about a hundred lines; it is carried over instead of adding a dependency.
- The verifier is a pure type (`AppAttestVerifier`) with no database or network access. It is ported from Offto (about 400 lines with the CBOR reader, the root handling and the challenge store) and generalised from one hard-coded app to the `app` table.
- Certificate validation uses swift-certificates' `Verifier` with the RFC 5280 policy and an **injected validation time**, so that fixtures with short-lived certificates stay testable.
- Tests are fixtures only: Apple's published sample attestation (a real production object that validates against the real root within its validity dates), synthetic objects built by a test certificate authority for each refusal case, and assertions for replay and tampering.
- If the pinned root certificate file is missing, the server still starts: registration answers "try later" and existing tokens keep working.
- Rate limits on the unauthenticated endpoints (`/attest/challenge`, `/attest/register`, `/auth/token`) per client address.

### 7.5 Development, simulator, macOS

- The Simulator does not support App Attest. Offto also treats iOS apps running on Mac, Mac Catalyst and Vision Pro as unsupported. For these, and for `curl` testing, an administrator issues a token: `blinkhub device create --app starlog --label "<note>"` prints a token once. Such devices have no attested key and can be listed and revoked like any other.
- **Recommended, as in Offto: set the entitlement `com.apple.developer.devicecheck.appattest-environment` to `production` in every build configuration.** A debug build on a real device then produces production attestations too (confirmed in Offto on a real device), and both instances accept production keys only. `app.allow_development` and `ATTEST_ALLOW_DEVELOPMENT` stay available but off.
- App Attest must be switched on for the App ID in the developer portal and the provisioning profile renewed afterwards.
- `DCError.invalidKey` on an assertion means the key is gone (typically a reinstall that kept the Keychain): the app discards its ids and registers a new key. `serverUnavailable` during attestation is a transient network condition and is retried later with the same key.

### 7.6 Revocation and administration

| Action | Command | Effect |
|---|---|---|
| Register an app | `blinkhub app add --slug starlog --team-id <TEAMID> --bundle-id <bundle id> [--allow-development]` | its installs can attest |
| Disable an app | `blinkhub app disable <slug>` | every request from its devices answers `401` |
| Revoke a device | `blinkhub device revoke <deviceID>` | its tokens and key stop working; the install must attest a new key |
| Revoke one token | `blinkhub token revoke <tokenID>` | that token only |
| List | `blinkhub device list [--app <slug>]` | devices, last seen, app version |

A device row holds no personal data: no name, no email, no pilot identity.

### 7.7 Push for several apps

- `apns_key`: one row per signing key (team id, key id, the name of the credential file). The `.p8` file itself is loaded by systemd (`LoadCredential`, §10.3) and never stored in the database or the repository.
- `app.apns_key_id` and `app.apns_topic` select the key and topic for an app; `device.apns_environment` selects sandbox or production per device.
- The sender keeps one APNs client per (key, environment) pair and one provider token per key, renewed within Apple's validity window.
- starLOG holds the only key for now; a second app is one more row in `apns_key` and `app` and one more credential file.

### 7.8 What Offto already does

Reviewed in the Offto repository (app and its Swift server); the deployed build was not inspected.

| Aspect | Offto | blinkHub |
|---|---|---|
| Verification | Full Apple sequence in Swift on Linux: CBOR, chain to the pinned Apple root, nonce extension, key id, RP ID hash, counter 0, production AAGUID only, credential id | **Same code, ported** |
| Libraries | swift-crypto, swift-certificates, swift-asn1; hand-written CBOR reader | same |
| Request authentication | **An assertion on every request**, each preceded by fetching a one-time challenge; no session or device token | **Attest once → device token**; assertion only to renew the token (§7.1) |
| What is signed | method, path with query, challenge and body | challenge and device id (token renewal only) |
| Challenge store | Redis, 32 bytes, single use, 300 s | MariaDB table, same properties (low volume; no Redis dependency) |
| Replay protection | conditional `UPDATE … WHERE counter < ?`; a lost race answers "retry" | same |
| Device identity | id derived from the key id | same |
| Apps supported | **one**, hard-coded | **several**: `app` table keyed by RP ID hash, `app_id` on every key and device, per-app environment policy |
| Apple receipt / risk metric | not used | not used (the receipt is stored for a possible later use) |
| Android | a parallel Keystore / Play Integrity path | not planned |
| Tests | XCTest, about 20 verifier tests with one refusal per case, Apple's sample as a fixture | ported to Swift Testing: one parameterised test over the refusal cases, `#expect(throws:)` |

Lessons taken from Offto's notes: Apple's sample attestation is usable as a fixture but its documented "expected public key hash" does not match (the hash of the X9.63 key equals the key id, which is the real check); the extension-bytes quirk in the authenticator data; the need for an injected validation time; the provisioning-profile step; the first-in-first-out queue for assertions on the client.

---

## 8. Decoding: reuse starLOG's decoder or write a server one?

### 8.1 What starLOG has today

Reviewed read-only in the starLOG repository (`BriefingKit` package, first commits of the current feature branch):

| Decoder | State | Verdict |
|---|---|---|
| METAR | Written: about 130 lines plus models, Foundation only, Swift 6 clean, 22 Swift Testing tests. Decodes wind, gusts, visibility (metres and statute miles), ceiling including vertical visibility, CAVOK, weather phenomena, COR / AUTO / NIL. Does not keep temperature, dew point, QNH, RVR, the layer list or the trend. | **Solid but narrow** |
| TAF | Not written (specified in starLOG's plan) | — |
| SIGMET | Not written (well specified in starLOG's plan) | — |
| NOTAM | Only a NOTAM-number type. starLOG plans to read NOTAM fields from structured flight-package data and **from blinkHub's wire fields, not from the ICAO text**. No Q-line or item A–G parser exists or is planned. | **Nothing to reuse** |
| Message formatting | None | — |

Portability: the decoder files themselves are Foundation only. The package as a whole does **not** build on Linux today, because it depends on a sibling package that uses the XML parser without the Linux import and other app-side pieces. A shared package would therefore need its own repository and that dependency cut. A Linux build was not attempted. **[unverified]**

### 8.2 Recommendation: a small server decoder now, a shared package later

**Do not extract a shared package now.** Most of what the server needs does not exist on the starLOG side yet, and extracting in the middle of starLOG's current work would disturb it.

For blinkHub now:

1. **Decoders live in `BlinkHubCore`**, which is already a Foundation-only library with no Vapor dependency. It is built to be the seed of the shared package.
2. **METAR**: take a copy of starLOG's METAR decoder and its models (about 310 lines; same owner, so no licence question) so that both sides read ceiling and visibility identically, and add the few fields the server needs for a Telegram line: temperature, dew point, QNH.
3. **TAF**: a minimal decoder for the limits check: change groups (FM, BECMG, TEMPO, PROB) with their periods, and worst ceiling and visibility over a time window. When starLOG's TAF decoder is written, the two are merged.
4. **NOTAM**: blinkHub writes the ICAO NOTAM parser itself (number and NOTAMN/R/C with the referenced number, Q-line, items A to G, validity with EST and PERM, schedule). It is needed in any case: starLOG trusts the server's machine fields, the provider's structured fields need cross-checking against the text, and the reference of a NOTAMR/NOTAMC is only in the text.
5. **SIGMET**: the decoded feed supplies the fields; the server only parses cancellation bulletins.
6. **Formatting** for Telegram is server-only code.

Later, once starLOG's own decoders exist: move the decoders and models of both sides into one package in its own repository (working name `BriefingCore`), Foundation only, built and tested on Linux and Apple platforms, with a neutral coordinate type. Estimated at about a day plus project wiring. **[estimate]**

### 8.3 Mismatches found between starLOG's models and the contract

To settle on the starLOG side before the contract is frozen:

- The contract's TAF has `isCorrected`; starLOG's model folds a correction into "amended".
- The contract's SIGMET has `isCancelled`; starLOG's model has no such field.
- SIGMET `movement`: the contract shows `"MOV NW 10KT NC"`, starLOG's planned package parser produces `"NW 10KT"`.
- starLOG's NOTAM-number type reads only one series letter; numbers with a longer prefix lose information.
- The contract's principle "raw text is authoritative, one decoder" does not hold for NOTAMs as starLOG is built: it uses the wire's machine fields. The server must therefore fill them correctly, which task 4 above covers.

---

## 9. Telegram module

Decision: Telegram stays, brought to the current Bot API (10.4, 2026-11-10), and the existing feature is rebuilt as a module: weather notifications to chats subscribed per ICAO code.

### 9.1 Library or direct client

| | Maintained library (swift-telegram-bot 10.4.1) | Thin direct client over async-http-client |
|---|---|---|
| Coverage | every method and type of Bot API 10.4 | the five methods the module uses |
| Dependencies | three more packages by the same single maintainer, plus its own logger | none (async-http-client is already used) |
| Staying current | a new library release is needed for each Bot API version | nothing to do: the Bot API is backward compatible and unknown JSON fields are ignored |
| Code to own | glue only | about 250 lines |
| Risk | a single-maintainer project (the previous library, Telegrammer, went quiet the same way) | ours to maintain, small and tested |

**Recommendation: the thin direct client.** The reason is the dependency and maintenance cost measured against the need. The module calls five methods, and the Bot API guarantees that existing methods keep working, so "being on 10.4" means using today's field names, not owning bindings for the whole API. A library would add three third-party packages and tie blinkHub's upgrades to one person's release schedule, which is exactly how the current code became unbuildable. The client sits behind a small protocol (`TelegramAPI`), so swapping in the library later, if the bot grows interactive features, touches one file.

### 9.2 Behaviour

- **Receiving**: long polling with `getUpdates` (timeout 50 s, `allowed_updates: ["message", "my_chat_member"]`). No inbound route, no webhook secret, identical in development, test and production. Telegram allows one consumer per bot, so **each instance needs its own bot token**; the module is off when `TELEGRAM_BOT_TOKEN` is empty.
- **Commands** (registered with `setMyCommands`): `/start`, `/help`, `/watch <ICAO> [metar|taf|all]`, `/unwatch <ICAO>`, `/list`, `/wx <ICAO>` (latest METAR and TAF now).
- **Notifications**: a notifier reads products past its own `worker_state` position; for each new METAR or TAF at a watched station it sends one message per subscribed chat: a one-line decoded summary (sky, weather, wind, QNH with its trend arrow, as the old formatter did), then the raw report in a `<pre>` block. Text is HTML-escaped; `parse_mode: "HTML"`; link previews off (`link_preview_options`).
- **Limits**: at most one message per second per chat and 25 per second in total; a `429` is obeyed through its `retry_after`; several reports for one chat within a few seconds are merged into one message.
- **Housekeeping**: a `403` (bot blocked or removed) sets `blocked_at` and stops sending; a group migration (`migrate_to_chat_id`) updates the chat id.
- **Access**: `TELEGRAM_ALLOWED_CHAT_IDS` (comma-separated). When set, only those chats may use the commands; when empty, anyone who finds the bot may. Recommended: set it.
- **Operations alerts** reuse the same client: feed failures and deploy results go to `TELEGRAM_OPS_CHAT_ID` when it is set.

### 9.3 Data

`telegram_chat` and `telegram_watch` (§5.5). The old `j_filters` rows are not migrated: nothing uses them.

---

## 10. Deployment on rbx

Everything here needs root on the server once. None of it has been done. The databases and accounts already exist (§5.1).

### 10.1 Layout and flow without GitHub

```
/opt/blinkHub/
  repo.git/                    bare repository: the push target
  src/                         working clone of repo.git, used only as build workspace
  releases/<UTC time>-<sha>/   one directory per build: blinkhub binary, version.env
  test  -> releases/…          the release the test instance runs
  prod  -> releases/…          the release the production instance runs
```

`test` and `prod` are each instance's "current" link. One build can be run by both, which is the point: **production only ever runs a binary that the test instance has already run.**

Flow:

1. On the Mac: commit locally; `git push rbx main` (remote `rbx:/opt/blinkHub/repo.git`, over SSH). Tags mark production releases (`v1.2.3`).
2. On the server: `scripts/deploy.sh test main` fetches into `src`, checks out the ref, builds, tests, creates a release, switches `test`, restarts `blinkhub@test`, and checks its health.
3. `scripts/deploy.sh promote` switches `prod` to the release `test` is running, restarts `blinkhub@prod`, and checks its health.

Pushing to GitHub is added later as a second remote; nothing in this flow depends on it. A `post-receive` hook that deploys to test on every push can be added once the flow is trusted; it is not part of the first version.

One-time setup (the deploy user is the administrator's own account; it needs no special privileges beyond `sudo systemctl restart`):

```bash
sudo install -d -o "$USER" -g "$USER" /opt/blinkHub /opt/blinkHub/releases
git init --bare /opt/blinkHub/repo.git
git clone /opt/blinkHub/repo.git /opt/blinkHub/src      # empty until the first push
# on the Mac:
git remote add rbx rbx:/opt/blinkHub/repo.git
git push rbx main
```

### 10.2 Toolchain and build

**A system-wide toolchain under `/opt/swift/<version>`**, installed from the official swift.org archive and owned by root. Neither the build nor the service then depends on any login user's home directory.

```bash
cd /tmp
base=https://download.swift.org/swift-6.4.3-release/ubuntu2204/swift-6.4.3-RELEASE
curl -fLO "$base/swift-6.4.3-RELEASE-ubuntu22.04.tar.gz"          # about 1.1 GB
curl -fLO "$base/swift-6.4.3-RELEASE-ubuntu22.04.tar.gz.sig"
curl -fsSL https://swift.org/keys/all-keys.asc | gpg --import -
gpg --verify swift-6.4.3-RELEASE-ubuntu22.04.tar.gz.sig          # must report a good signature
sudo install -d /opt/swift/6.4.3
sudo tar -xzf swift-6.4.3-RELEASE-ubuntu22.04.tar.gz --strip-components=1 -C /opt/swift/6.4.3
/opt/swift/6.4.3/usr/bin/swift --version
rm swift-6.4.3-RELEASE-ubuntu22.04.tar.gz*
```

Both archive URLs were checked on 2026-12-01 **[verified]**. The repository's `.swift-version` file names the version; the deploy script uses `/opt/swift/$(cat .swift-version)/usr/bin/swift` and stops with a clear message if that toolchain is missing. Several versions can sit side by side.

Build command: `swift build -c release --static-swift-stdlib`. The binary then carries the Swift runtime and needs no toolchain at run time. The build runs as the deploy user; the service runs as a different user that can only read the release.

### 10.3 systemd

Two system users without login (`blinkhub-prod`, `blinkhub-test`). One template unit, `/etc/systemd/system/blinkhub@.service`:

```ini
[Unit]
Description=blinkHub (%i)
After=network-online.target mariadb.service
Wants=network-online.target mariadb.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=blinkhub-%i
Group=blinkhub-%i
# Read by systemd as root before privileges are dropped; the service user cannot read the file itself.
# Provides DATABASE_HOST, DATABASE_PORT, DATABASE_NAME, DATABASE_USERNAME, DATABASE_PASSWORD and the rest of §11.
EnvironmentFile=/etc/blinkhub/%i.env
EnvironmentFile=-/opt/blinkHub/%i/version.env
WorkingDirectory=/opt/blinkHub/%i
ExecStartPre=/opt/blinkHub/%i/blinkhub migrate --yes --env production
ExecStart=/opt/blinkHub/%i/blinkhub serve --env production --hostname 127.0.0.1 --port ${BLINKHUB_PORT}
Restart=always
RestartSec=3
TimeoutStopSec=20
UMask=0077
SyslogIdentifier=blinkhub-%i

# Sandbox
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
SystemCallArchitectures=native
SystemCallFilter=@system-service
CapabilityBoundingSet=
AmbientCapabilities=
MemoryMax=1G
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
```

APNs signing keys are added per instance in a drop-in, one line per key, when push is implemented (the unit does not start while a named file is missing):

```ini
# /etc/systemd/system/blinkhub@prod.service.d/apns.conf
[Service]
LoadCredential=apns-<TEAMID>-<KEYID>:/etc/blinkhub/apns/<TEAMID>-<KEYID>.p8
```

The process finds the key at `$CREDENTIALS_DIRECTORY/apns-<TEAMID>-<KEYID>`, the name stored in `apns_key.credential_name`.

- Autostart: `sudo systemctl enable --now blinkhub@test blinkhub@prod`.
- `Restart=always` with `StartLimitIntervalSec=0` and `Wants=` (not `Requires=`): the service always comes back, including after a database restart during unattended upgrades.
- `ProtectHome=yes` is possible because nothing the service needs lives in a home directory.
- The process writes nothing to disk. `systemd-analyze security blinkhub@prod` is run after installation.

### 10.4 Apache reverse proxy

Enable once: `sudo a2enmod brotli` (and `proxy_wstunnel` only if `configtest` rejects the `upgrade=websocket` form).

```apache
# Use the same address form as the server's other virtual hosts.
<VirtualHost <address>:443>
    ServerName hub.blink.aero
    Protocols h2 http/1.1

    SSLEngine on
    SSLCertificateFile    /etc/letsencrypt/live/hub.blink.aero/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/hub.blink.aero/privkey.pem
    Include /etc/letsencrypt/options-ssl-apache.conf
    Header always set Strict-Transport-Security "max-age=63072000"

    ProxyRequests Off
    ProxyPreserveHost On
    # Forwarding headers come from Apache only, never from the client.
    RequestHeader unset X-Forwarded-For
    RequestHeader unset Forwarded
    RequestHeader set X-Forwarded-Proto "https"

    # Test instance under /test/ (longest prefixes first).
    ProxyPass        /test/v1/stream http://127.0.0.1:8281/v1/stream upgrade=websocket timeout=660
    ProxyPass        /test/v1/       http://127.0.0.1:8281/v1/ timeout=60
    ProxyPassReverse /test/v1/       http://127.0.0.1:8281/v1/
    # Production instance.
    ProxyPass        /v1/stream      http://127.0.0.1:8280/v1/stream upgrade=websocket timeout=660
    ProxyPass        /v1/            http://127.0.0.1:8280/v1/ timeout=60
    ProxyPassReverse /v1/            http://127.0.0.1:8280/v1/

    # Nothing else is served.
    DocumentRoot /var/www/empty
    <Directory /var/www/empty>
        Require all denied
    </Directory>

    # Compression happens here and only here: the application sends plain JSON.
    <LocationMatch "^/(test/)?v1/">
        AddOutputFilterByType BROTLI_COMPRESS application/json
        AddOutputFilterByType DEFLATE application/json
        BrotliCompressionQuality 5
        BrotliAlterETag NoChange
    </LocationMatch>
    # Already-compressed bundles and the WebSocket pass through untouched.
    <LocationMatch "^/(test/)?v1/(bundles/|stream)">
        SetEnv no-brotli 1
        SetEnv no-gzip 1
    </LocationMatch>

    LimitRequestBody 1048576

    # No query strings in the log: they carry airport lists and route corridors.
    LogFormat "%h %l %u %t \"%m %U %H\" %>s %O %D" blinkhub
    CustomLog ${APACHE_LOG_DIR}/blinkhub_access.log blinkhub
    ErrorLog  ${APACHE_LOG_DIR}/blinkhub_error.log
</VirtualHost>
```

- The application knows nothing about `/test`: Apache maps the prefix away. Where the application must produce an absolute URL (`Content-Location`), it uses `BLINKHUB_PUBLIC_BASE_URL`.
- **No double compression**: the application never sets `Content-Encoding` on JSON. Verify after deployment with `curl -H 'Accept-Encoding: br' -I` (exactly one `Content-Encoding`) and with `Accept-Encoding: identity` (none).
- `/health` is not proxied; it is for the deploy script on the loopback port.
- `upgrade=websocket` in `mod_proxy_http` exists from Apache 2.4.47 **[from memory; confirm with `apachectl configtest`]**.
- Moving the test instance to its own host name later is a second virtual host with the same rules and no prefix.

### 10.5 DNS and certificate

1. **Fix DNS first.** The record for `hub.blink.aero` currently does not resolve to the server (the alias target is not fully qualified). Check with `dig +short hub.blink.aero` until it returns the server's address.
2. Create the port 80 virtual host for `hub.blink.aero` (redirect to HTTPS; nothing else) and reload Apache. Do **not** enable the port 443 virtual host yet: it names certificate files that do not exist, and Apache would refuse to reload.
3. `sudo certbot certonly --apache -d hub.blink.aero --key-type ecdsa`. The installed certbot defaults to RSA; ECDSA makes every TLS handshake about 1.5 KB smaller **[estimate]**.
4. Enable the port 443 virtual host, `sudo apachectl configtest`, reload.
5. Renewal runs from the existing certbot timer.

### 10.6 Logs, monitoring, backup

- Application logs go to standard output with swift-log, and from there to the journal (`journalctl -u blinkhub@prod -f`). `LOG_LEVEL` is in the environment file. Tokens, push tokens, attestation objects and query strings are never logged.
- `GET /health` (loopback only): process up and database reachable.
- `GET /v1/status` (authenticated): per feed, time of the last success and count of consecutive failures.
- Telegram operations alerts (§9.2) for a feed that has not succeeded for three intervals, for provider authentication or rate-limit errors, and for every deploy.
- Backup: a nightly `mariadb-dump --single-transaction` of `blinkhub`, stored with the server's other backups. Only `app`, `apns_key`, `attested_key`, `device`, `device_token`, `watch_location` and the Telegram tables are irreplaceable; everything else can be fetched again.
  *In place (checked 2026-12-03):* the server's existing nightly job dumps all MariaDB databases (`--single-transaction`, both instances included) offsite, with one copy per weekday; its log reports each run. Subscriptions are irreplaceable too, but the app can recreate them with one `PUT`. Restore: load the dump of the wanted day into an empty database, then start the release that matches its migrations.

### 10.7 Deploy script

`scripts/deploy.sh`, run on the server:

1. `deploy.sh test <ref>`: `git -C /opt/blinkHub/src fetch --tags origin`, `git checkout --detach <ref>`, build with the pinned toolchain, run the tests that need no database.
2. Copy the binary into `releases/<UTC time>-<sha>/` and write `version.env` (`BLINKHUB_VERSION`, `BLINKHUB_GIT_SHA`).
3. Switch `test` atomically (`ln -sfn` to a temporary name, then `mv -T`), `sudo systemctl restart blinkhub@test` (the unit runs migrations first), wait up to 30 s for `http://127.0.0.1:8281/health` to answer 200.
4. On failure: point the link back to the previous release, restart, report.
5. `deploy.sh promote`: the same switch-and-check for `prod` (port 8280), using the release `test` runs.
6. Keep the last five releases.

Migrations must stay compatible with the previous release (add first, remove one release later) so that step 4 can always go back. Because MariaDB schema changes cannot be rolled back, a migration that fails half-way must be safe to run again.

---

## 11. Secrets handling

- **No secret is ever committed**: database passwords, provider credentials, APNs keys, bot tokens, device tokens.
- **On the server**: `/etc/blinkhub/prod.env` and `/etc/blinkhub/test.env`, `root:root`, mode `0600`. systemd reads them as root; the service users cannot open them. APNs `.p8` files are in `/etc/blinkhub/apns/` (`0600`) and reach the process through `LoadCredential=`.
- **On a developer machine**: a local `.env`, ignored by git, with test credentials only. Production credentials exist only on the server.
- **Provider credential files** go into a password manager, never into the project directory. Provider-specific notes live in a private directory outside the repository.
- **Committed template**, `.env.example`, placeholders only:

  ```dotenv
  # --- instance ---
  BLINKHUB_PORT=8281
  BLINKHUB_PUBLIC_BASE_URL=https://hub.blink.aero/test/v1
  LOG_LEVEL=info
  INGEST_ENABLED=true

  # --- database (MariaDB on loopback) ---
  DATABASE_HOST=127.0.0.1
  DATABASE_PORT=3306
  DATABASE_NAME=blinkhub_test
  DATABASE_USERNAME=blinkhub_test
  DATABASE_PASSWORD=CHANGE_ME

  # --- NOAA ---
  AWC_BASE_URL=https://aviationweather.gov
  NOAA_TG_BASE_URL=https://tgftp.nws.noaa.gov
  HTTP_USER_AGENT=blinkHub/0.0 (+https://example.invalid/contact)

  # --- NOTAM provider (see the private note) ---
  NMS_ENABLED=false
  NMS_AUTH_URL=https://NMS_HOST/v1/auth/token
  NMS_BASE_URL=https://NMS_HOST/nmsapi/v1
  NMS_CLIENT_ID=CHANGE_ME
  NMS_CLIENT_SECRET=CHANGE_ME
  NMS_CLASSIFICATIONS=INTERNATIONAL

  # --- App Attest ---
  ATTEST_ALLOW_DEVELOPMENT=true

  # --- Telegram (module is off when the token is empty) ---
  TELEGRAM_BOT_TOKEN=
  TELEGRAM_ALLOWED_CHAT_IDS=
  TELEGRAM_OPS_CHAT_ID=
  ```

  Apps and APNs keys are rows in the database (§7), not environment variables.

- **`.gitignore`** (there is none today):

  ```gitignore
  .build/
  .swiftpm/
  *.xcodeproj
  DerivedData/
  .DS_Store
  .env
  .env.*
  !.env.example
  *.p8
  *.pem
  *.key
  *.xlsx
  *.eml
  Tests/Fixtures/private/
  ```

- **Pre-commit secret scan**: gitleaks as a pre-commit hook (`gitleaks git --pre-commit --staged --redact`). When the repository goes to GitHub: the same scan in CI, and GitHub secret scanning with push protection.
- **Before the first push anywhere public**: run gitleaks over the full history. The old README shows sample values for a bot token and a database URL and the old source contains a numeric Telegram chat id. Confirm they were placeholders; revoke the bot token if it was ever real. Deleting the files does not remove them from history. Because the repository has not been published with the new work yet, rewriting history to drop those three commits is still an option.
- **Fixtures**: recorded upstream responses are reviewed before commit. Provider fixtures must contain no token, no signed or content URL and no account identifier. Attestation fixtures come from a development key that is revoked afterwards.
- **Device tokens** are shown to the app once and stored hashed.
- **Rotation**: editing the environment file or key file and restarting the unit; no rebuild.

---

## 12. Gaps

### 12.1 Data

| Need | Have | Missing |
|---|---|---|
| METAR, TAF worldwide | NOAA cache files | stations that do not report internationally stay uncovered |
| SIGMET worldwide | NOAA unified feed with geometry | no completeness guarantee; no AIRMET outside the US |
| VAA, TCA worldwide | NOAA gateway text bulletins from all 9 VAACs and 7 TCACs | no service level; only the latest bulletin per header; a parser to write; wire object to agree |
| NOTAMs (international, ICAO format) | provider test-environment access | the password for the credential file; **production access**; an authoritative source for non-US NOTAMs (accepted for now: the provider is the only source) |
| FIRs crossed by a route | the app sends them | a FIR boundary dataset, only if the server should derive them |

### 12.2 Things starLOG expects that no source provides directly

- Previous TAF: from blinkHub's own history only.
- NOTAM `references` and whether `raw` is the originator's text: to confirm on real data (private note).
- Event `significance`: Q-code rules for closures, and ceiling and visibility decoding for the limits check (§8).
- Live Activity push content: undefined in the contract.

### 12.3 Credentials, accounts, names

| Item | State |
|---|---|
| Database accounts and environment files | being created by the owner (§5.1) |
| NOTAM provider credentials (test) | in a password-protected file; **password not received yet** |
| NOTAM provider credentials (production) | to request after testing |
| starLOG Team ID and bundle id | needed for the first `app` row |
| APNs key (`.p8`), key id | held by the owner; needed in the push phase |
| DNS record for `hub.blink.aero` | to correct |
| Telegram bot tokens | one per instance, if the module is switched on |
| Contact URL for the outbound `User-Agent` | to choose |

### 12.4 Server prerequisites (root)

- Swift 6.4.3 under `/opt/swift` (§10.2).
- `/opt/blinkHub`, users `blinkhub-prod` and `blinkhub-test`, the unit file, `/etc/blinkhub`.
- `a2enmod brotli`; the two virtual hosts; the ECDSA certificate after the DNS fix.
- Run `sudo apachectl configtest` before the first reload: the state of the existing configuration could not be confirmed without root.
- Free space on the system volume is limited (the toolchain goes to `/opt`).
- Ubuntu 22.04 leaves standard support in April 2027.

### 12.5 Legal and terms

- **NOTAM provider**: redistribution allowed; not to be presented as FAA data; no warranty; binding rate limits; a notice that it is not authoritative for non-US NOTAMs.
- **NOAA**: public data; respect the rate limit; custom user agent; no service level.
- **Advisories**: show the issuing centre; safety-information use (§3.4).
- **Operational status**: blinkHub is supplementary information, not an approved briefing source. The app should say so.
- **Privacy**: device rows hold push tokens (personal data under GDPR) but no identity; routes are not logged; deletion follows the contract's schedule.
- **Apple**: App Attest and APNs need the Apple Developer Program; the App Attest capability and environment entitlement must be added to each app.

---

## 13. Decisions taken (2026-12-01) and what remains open

| # | Question | Decision |
|---|---|---|
| 1 | Restart? | Yes. Nothing uses the old code; delete it and its table mapping. |
| 2 | Telegram | Keep, on Bot API 10.4, as a module; thin direct client (§9). |
| 3 | Database | MariaDB 11.4, existing server; databases and accounts as in §5.1. |
| 4 | Host | `hub.blink.aero`; test under `/test/` for now. |
| 5 | NOTAM scope | All NOTAMs for monitored airports and FIRs (subscriptions + watch list). |
| 6, 7 | NOTAM source | The NMS API only; `INTERNATIONAL` classification; US domestic out of scope. The contract's NOTAM id stays `{series, number, year}`. |
| 8 | Client auth | One token per device, Apple App Attest, several apps from day one (§7). |
| 9 | Provider detail | In a private note outside the repository. |
| 10 | Decoding | A small server decoder now, seeded with starLOG's METAR decoder; a shared package later (§8). |
| 11 | Advisories and push | All VAACs and TCACs (§3.4); APNs for several apps in the database (§7.7). |
| 12 | Build and deploy | Native on the server, pushed over SSH to a bare repository, system-wide toolchain (§10). |
| 13 | GitHub | Later, once stable. |

Still open:

1. **Provider credential password**: when it arrives, Phase 3 can start.
2. **starLOG's Team ID and bundle id**, and whether a second app should be registered from the start.
3. **Contract changes to confirm on the starLOG side** (§6.12, the rows marked **change**; the Advisory object of §3.4; the model mismatches of §8.3).
4. **Telegram**: who may use the bot (allow-list recommended), and whether a bot token for the test instance is wanted.
5. **Mac version of starLOG**: App Attest is treated as unavailable on Mac (as in Offto). If the Mac app must connect, are administrator-issued tokens acceptable there (§7.5)?
6. **WIFS account**: request one as the official channel for advisories, or stay with the public gateway?

---

## 14. Phased plan

**Status, 2026-12-03.** Phases 0, 1, 3 and 2 are done (in that order) and run on both instances; the production
instance uses the NOTAM provider's production access since 2026-12-02 and the test instance its test environment.
Phase 6 is partly done: provider production access, first push of the repository (single branch `main`). Phase 4
(§19) runs in production. Phase 5 (§20) is built and runs on the test instance since 2026-12-03, not yet promoted;
APNs stays off there until a key is installed. Apache prefers Brotli for clients that also accept gzip, and keeps TLS session tickets valid 24 h
(`deploy/apache-hub.conf`). Server-wide TCP tuning (BBR, no slow start after idle) was considered and not applied: it
would affect every site on the server.

**Phase 0 — Prerequisites** (owner, root): database accounts and environment files; DNS fix; toolchain under `/opt/swift`; `/opt/blinkHub` and the bare repository; users and unit file; `a2enmod brotli`; gitleaks over the old history.

**Phase 1 — Skeleton, NOAA weather and SIGMET, read API, App Attest, deployment.** Detailed in §15. Needs no provider credentials.

**Phase 2 — Advisories, decoding and Telegram.** Gateway feed and VAA/TCA parsers; `/v1/advisories`; METAR decoder (copied from starLOG and extended) and minimal TAF decoder in `BlinkHubCore` (§8); Telegram client, commands and notifier; operations alerts.

**Phase 3 — NOTAMs.** Provider token client; daily full load and timed delta for `INTERNATIONAL`; ICAO NOTAM text parser (§8); mapper settled on recorded data; `GET /v1/notams` with cursor; watch-list commands; real size measurements.

**Phase 4 — Subscriptions and delta sync.** `PUT`/`DELETE /subscriptions/{flightKey}`; event matcher with significance and `lastMinute`; `/changes` with `inline=1`; snapshot; inventory digest; contract document updated.

**Phase 5 — Push.** WebSocket stream with resume; APNs alert and background pushes for several apps; invalid-token handling.

**Phase 6 — Production.** Provider production access; production instance and certificate; backups; data-source notices in starLOG; first push to GitHub with CI. **Done on the server (2026-12-03)**: backups by the server's nightly dump, CI (Linux tests with MariaDB, Redocly lint, gitleaks), and the notices: `GET /v1/meta` carries `notices` (texts of §12.5 by id, with a `version`) and `feeds` (each feed's last successful check from `feed_state.last_ok_at`, to the minute); `/weather`, `/sigmets`, `/notams`, `/advisories` and the snapshot name their notices by id; the snapshot and `/changes` carry the feed times of the subscription's products. Pull answers carry no times, because a time that moves every minute would defeat their `ETag`. **Still open: starLOG must display the notices and the data age** (contract §3.1).

**Phase 7 — Later.** Resumable bundles; IWXXM advisories; G-AIRMET and PIREP; FIR boundaries; SIGMET cross-check against the gateway; Vapor 5 when stable. Scoped and ordered in §21 (2026-12-03): bundles built and on the test instance; SIGMET gap filler next; PIREP/AIREP, G-AIRMET, IWXXM and Vapor 5 skipped with measured reasons; FIR boundaries deferred.

---

## 15. Phase 1 task list

Ordered and implementation-ready. Every task ends with `swift build` clean under Swift 6 language mode with no warnings, and `swift test` green. "Accept" lists the checks specific to the task.

Target layout:

```
Package.swift   .swift-version   .gitignore   .env.example   README.md   CHANGELOG.md   LEARNING.md
Sources/
  BlinkHubCore/        pure Swift, Foundation only (no Vapor, no NIO): contract types, geometry, parsers
  CZlib/               system library target (module map for zlib)
  blinkhub/            the executable: Vapor application
Tests/
  BlinkHubCoreTests/   BlinkHubTests/   Fixtures/
scripts/deploy.sh
deploy/blinkhub@.service   deploy/apache-hub.conf   deploy/README.md
docs/openapi.yaml
```

### A. Skeleton

**1. Remove the legacy code.**
Delete `Sources/App`, `Sources/Run`, `Tests/AppTests`, `Dockerfile`, `docker-compose.yml`, `vscode.code-workspace`, `Package.resolved`.
Accept: the working tree holds only `docs/`, `README.md` and `.git`.

**2. Package manifest.**
Create `Package.swift` (tools 6.2; platforms macOS 14; Swift 6 language mode on every target), `.swift-version` (`6.4.3`). Dependencies: vapor `from: "4.122.0"`, fluent `from: "4.13.0"`, fluent-mysql-driver `from: "4.8.0"`, async-http-client `from: "1.37.0"`, swift-crypto, swift-certificates, swift-asn1. Targets: `BlinkHubCore` (no dependencies), `CZlib` (system library), `blinkhub` (executable), the two test targets (`VaporTesting` for `BlinkHubTests`).
Create `Sources/blinkhub/entrypoint.swift` (async `@main`), `configure.swift`, `routes.swift`.
Accept: `swift build` on macOS; `swift run blinkhub routes` lists no routes; `Package.resolved` is committed.

**3. Repository hygiene.**
Create `.gitignore` and `.env.example` (§11), `CHANGELOG.md`, `LEARNING.md`, a README that describes the new project. Add the gitleaks pre-commit hook under `scripts/hooks/` with a one-line install instruction.
Accept: `git status` shows no `.build`; `gitleaks dir .` reports nothing; a staged test file containing a fake key is blocked by the hook.

**4. Configuration loading.**
Create `Sources/blinkhub/Config/AppConfig.swift`: one `Sendable` struct built once from the environment. Required: `DATABASE_HOST`, `DATABASE_PORT`, `DATABASE_NAME`, `DATABASE_USERNAME`, `DATABASE_PASSWORD`, `BLINKHUB_PORT`, `BLINKHUB_PUBLIC_BASE_URL`, `HTTP_USER_AGENT`. Optional with defaults: `LOG_LEVEL`, `INGEST_ENABLED`, `AWC_BASE_URL`, `NOAA_TG_BASE_URL`, `ATTEST_ALLOW_DEVELOPMENT`, the `NMS_*` and `TELEGRAM_*` groups. A missing or malformed required value throws an error naming the variable; values are never printed. In development a local `.env` is read; in production only the process environment.
Create `Tests/BlinkHubTests/AppConfigTests.swift` (parameterised over missing and malformed values).
Accept: starting without `DATABASE_PASSWORD` exits with "missing DATABASE_PASSWORD" and a non-zero status; the password appears in no log line at any level.

**5. Database connection.**
In `configure.swift`: `app.databases.use(.mysql(hostname:port:username:password:database:tlsConfiguration: nil, maxConnectionsPerEventLoop: 2), as: .mysql)`, with the loopback check of §5.1.
Create `Sources/blinkhub/API/HealthController.swift`: `GET /health` → `200 {"status":"ok"}` after `SELECT 1`, `503` otherwise.
Create `Tests/BlinkHubTests/HealthTests.swift`.
Accept: `/health` answers 200 with a local MariaDB and 503 with the database stopped; setting `DATABASE_HOST` to a non-loopback address refuses to start.

**6. Errors and `/v1/meta`.**
Create `Sources/BlinkHubCore/Contract/ErrorBody.swift`, `Sources/blinkhub/Middleware/ContractErrorMiddleware.swift` (every error becomes `{ schemaVersion: 1, error: { code, message } }` with the contract's status codes), `Sources/blinkhub/API/MetaController.swift`.
Accept: an unknown route answers 404 in the contract's error shape; `/v1/meta` returns the version from `version.env` or `dev`.

### B. Database

**7. Migration runner and reference tables.**
Create `Sources/blinkhub/Database/Migrations/M001_Provenance.swift` (`source`, `ingestion_run`, `feed_state`, `writer_state`, `worker_state`, with the seed rows for `source` and `writer_state`), `M002_Reference.swift` (`location`, `watch_location`). Each runs the DDL of §5.5 through SQLKit.
Accept: `blinkhub migrate --yes` on an empty database creates the tables; running it again changes nothing; `SHOW CREATE TABLE` shows InnoDB and `utf8mb4_unicode_ci`.

**8. Product tables.**
Create `M003_Product.swift` (`product`, `product_payload`), `M004_Weather.swift` (`metar`, `taf`, `sigmet`), and Fluent models in `Sources/blinkhub/Database/Models/` (`ProductModel`, `MetarModel`, `TafModel`, `SigmetModel`).
Accept: a test inserts a product with JSON `attrs` and `geometry` and reads it back unchanged; times round-trip in UTC to the microsecond.

**9. Single writer.**
Create `Sources/blinkhub/Database/ProductWriter.swift`: `func write<T>(_ body: (inout WriteContext) async throws -> T) async throws -> T` opens a transaction, locks `writer_state FOR UPDATE`, hands out change numbers, upserts products by `(kind, source_id, natural_key)` (unchanged `raw_sha256` only updates `last_seen_at`; a change gets a new `change_seq`), writes the counter back.
Create `Tests/BlinkHubTests/ProductWriterTests.swift` (`@Suite(.serialized)`).
Accept: twenty concurrent writers produce strictly increasing, gap-free `change_seq` values in commit order; re-ingesting identical data allocates no number; a thrown error leaves the counter untouched.

### C. Core types and parsers (no Vapor)

**10. Contract types.**
Create `Sources/BlinkHubCore/Contract/`: `Metar.swift`, `Taf.swift`, `Sigmet.swift`, `SourceInfo.swift`, `Coverage.swift`, `WeatherResponse.swift`, `SigmetsResponse.swift`. `Codable`, `Sendable`, field names exactly as contract §3; dates as ISO 8601 UTC with `Z`.
Create `Tests/BlinkHubCoreTests/ContractCodingTests.swift` with the contract's own JSON examples as fixtures.
Accept: each example decodes and re-encodes to equivalent JSON.

**11. Geometry.**
Create `Sources/BlinkHubCore/Geo/`: `GeoPoint.swift`, `BoundingBox.swift` (with antimeridian wrap), `GreatCircle.swift` (distance, cross-track distance), `Polygon.swift` (point in polygon on the sphere), `Corridor.swift` (`func intersects(polygon:within nm:) -> Bool`, encoded-polyline decoding).
Create `Tests/BlinkHubCoreTests/GeoTests.swift` (parameterised: known distances, a corridor across 180°, a polygon across 180°, a polar case, a polygon entirely inside the corridor, one just outside the half-width).
Accept: distances within 0.1 % of reference values; all listed cases pass.

**12. NOAA parsers.**
Create `Sources/BlinkHubCore/Parsing/`: `CSVReader.swift` (RFC 4180), `AWCMetarCSV.swift`, `AWCTafXML.swift` (SAX), `AWCSigmetJSON.swift` (including multi-area and no-coordinate cases), `AWCStationsJSON.swift`, `ReportFlags.swift` (COR / AMD / CNL / AUTO / SPECI from raw text).
Record fixtures once into `Tests/Fixtures/awc/` (one of each cache file, trimmed to a few hundred records, plus hand-made edge cases).
Create `Tests/BlinkHubCoreTests/AWCParserTests.swift`.
Accept: every record of the fixtures parses or is reported with a reason; a malformed record never aborts the file; SIGMET polygons come out as open `[lat, lon]` rings with longitudes in [−180, 180].

### D. Ingestion

**13. Outbound HTTP.**
Create `Sources/blinkhub/Ingest/UpstreamClient.swift` (one shared `HTTPClient`; user agent; 30 s timeout; `If-None-Match` / `If-Modified-Since`; size cap; returns `.notModified` or body with validators), `Gunzip.swift` over `CZlib`, `Sources/CZlib/module.modulemap`.
Accept: a test against a local stub server shows the conditional headers being sent and a 304 being handled; a gzip fixture inflates correctly; a truncated gzip throws.

**14. Feed runner.**
Create `Sources/blinkhub/Ingest/FeedRunner.swift` (the loop of §5.8: slot, jitter, run row, backoff, `feed_state`), `IngestLifecycle.swift` (starts the feeds when `INGEST_ENABLED`, cancels them on shutdown).
Accept: with a stub feed, a failure doubles the delay up to a cap and success resets it; shutdown completes within 5 s while a feed sleeps; each run leaves one `ingestion_run` row with the right status.

**15. METAR, TAF, SIGMET and station feeds.**
Create `Sources/blinkhub/Ingest/Feeds/MetarFeed.swift`, `TafFeed.swift`, `SigmetFeed.swift`, `StationsFeed.swift`. Each maps parsed records to products and typed rows through `ProductWriter`. `SigmetFeed` also handles `CNL` bulletins and writes `geometry` with its bounding box. The SIGMET feed is the unified one; no separate "isigmet" job exists because that endpoint is deprecated and its content is included (§3.1).
Create `Tests/BlinkHubTests/FeedTests.swift` using fixtures through a stub client.
Accept: ingesting a fixture twice creates rows once; a changed report supersedes the old one and gets a new `change_seq`; a cancelled SIGMET is marked cancelled; against the live service, a 10-minute run shows `ok` and `not-modified` runs and plausible row counts (several thousand METARs).

**16. Expiry and purge.**
Create `Sources/blinkhub/Ingest/Housekeeping.swift` (§5.7).
Accept: a product past `valid_to` becomes `expired` with a new `change_seq`; rows past retention are deleted in batches; the latest and previous TAF of a station survive.

### E. Authentication

**17. App and attestation tables.**
Create `M005_Apps.swift` (`app`, `apns_key`, `attest_challenge`, `attested_key`, `device`, `device_token`) and the models. Create `Sources/blinkhub/Commands/AppCommand.swift` (`app add | list | disable`), `DeviceCommand.swift` (`device create | list | revoke`).
Accept: `blinkhub app add --slug starlog --team-id … --bundle-id …` stores the SHA-256 of `<team>.<bundle>`; adding the same pair twice fails cleanly; two apps can be registered side by side; `device create` prints a token once and stores only its hash.

**18. App Attest verifier.**
Port from Offto's server and generalise to several apps: `Sources/BlinkHubCore/Attest/MiniCBOR.swift`, `AuthenticatorData.swift`; `Sources/blinkhub/Auth/AppAttestVerifier.swift` (pure; §7.3; the app is found by RP ID hash among the enabled apps passed in), `AppleAppAttestRoot.swift` and `Resources/apple-app-attestation-root.pem` (the public root certificate).
Create `Tests/BlinkHubTests/AttestFixtures.swift` (test certificate authority, attestation and assertion builders) and `AppAttestVerifierTests.swift`: Apple's sample attestation with the real root at an injected time, and one parameterised test over the refusal cases (wrong challenge, unknown app, non-zero counter, development environment, key id mismatch, credential id mismatch, broken chain, expired certificate, wrong format).
Accept: the valid objects pass; every tampered variant fails with its own error case; an attestation for app B is not accepted as app A; no network access in tests.

**19. Registration and token endpoints.**
Create `Sources/blinkhub/API/AttestController.swift`: `POST /v1/attest/challenge`, `POST /v1/attest/register`, `POST /v1/auth/token` (§7.2), with per-address rate limiting.
Create `Sources/blinkhub/Auth/BearerAuthenticator.swift` (token hash lookup, expiry, revocation, app enabled; sets `last_used_at` at most once a minute), `RateLimiter.swift` (60 requests per minute per device; `429` with `Retry-After`).
Create `Tests/BlinkHubTests/AttestFlowTests.swift`.
Accept: a full register → request → refresh sequence works from fixtures; the device id equals the value derived from the key id; a reused challenge is refused, and a challenge is spent even when verification fails; a replayed assertion (same counter) is refused and two concurrent refreshes yield one success and one "retry"; registering the same key twice returns the same device; a revoked device answers 401 in the contract's error shape; with the root certificate file removed, registration answers "try later" while existing tokens still work; the 61st request in a minute answers 429.

### F. Read API

**20. `GET /v1/weather`.**
Create `Sources/blinkhub/API/WeatherController.swift`: `ids` (≤ 300, validated), optional `since`; latest METAR plus latest and previous TAF per station; `coverage` per requested id (`complete` when the station is known and its data is current, `none` when the station is unknown or silent, `failed` when the feed has been failing).
Accept: the response validates against `docs/openapi.yaml`; 301 ids answer 400; an unknown station appears in `coverage` as `none`, not as an error.

**21. `GET /v1/sigmets`.**
Create `Sources/blinkhub/API/SigmetController.swift`: optional `corridor` (encoded polyline) and `halfWidthNM`; active SIGMETs are held in an in-memory snapshot refreshed after each SIGMET ingestion; `complete` is true when the last feed run succeeded.
Accept: a corridor fixture across the Pacific returns exactly the expected SIGMET ids from the fixture set, including one across 180°; without a corridor the whole set is returned.

**22. ETag and digest.**
Create `Sources/blinkhub/Middleware/ResponseValidatorsMiddleware.swift`: weak ETag and `Blinkhub-Digest` on JSON responses; `If-None-Match` handling that ignores `-gzip` / `-br` suffixes; `Cache-Control: private, no-cache`.
Accept: a repeated request with the returned ETag answers 304 with an empty body; the digest equals the SHA-256 of the body as received by a client that decompresses.

**23. OpenAPI document.**
Create `docs/openapi.yaml` for everything built so far, with examples; a test loads each example and decodes it with the `BlinkHubCore` types.
Accept: the document passes an OpenAPI 3.1 linter; every example decodes.

### G. Deployment

**24. Deploy files.**
Create `scripts/deploy.sh` (§10.7), `deploy/blinkhub@.service` (§10.3), `deploy/apache-hub.conf` (§10.4, with the address placeholder), `deploy/README.md` (the one-time steps of §10.1, §10.2 and §10.5 as a checklist).
Accept: `shellcheck scripts/deploy.sh` is clean; the script refuses to run when the pinned toolchain is absent.

**25. First deployment of the test instance.**
On the server: one-time setup; `git push rbx main`; `scripts/deploy.sh test main`.
Accept: `systemctl status blinkhub@test` is active; `curl http://127.0.0.1:8281/health` answers 200; after ten minutes `ingestion_run` shows successful METAR, TAF and SIGMET runs; `systemd-analyze security blinkhub@test` has been reviewed; a reboot brings the service back by itself.

**26. Public endpoint for test.**
After the DNS fix: port 80 virtual host, certificate, port 443 virtual host, `a2enmod brotli`, reload.
Accept: `https://hub.blink.aero/test/v1/meta` answers 200 over HTTP/2 with an ECDSA certificate; `curl -H 'Accept-Encoding: br'` shows `Content-Encoding: br` exactly once; `Accept-Encoding: identity` shows none; a request with a valid device token to `/test/v1/weather?ids=NWWW,NZAA` returns data; the access log shows the path without the query string; `/health` is not reachable from outside.

**27. Production instance.**
`scripts/deploy.sh promote`; `blinkhub app add` for starLOG on the production database.
Accept: the same checks as task 26 on `https://hub.blink.aero/v1/…`; a development-environment attestation is refused by production and accepted by test.

**28. Close the phase.**
Update `CHANGELOG.md` and `LEARNING.md`; record the measured build time, binary size and memory use; correct this plan where reality differed.
Accept: a starLOG development build registers against the test instance and reads weather and SIGMETs for a real route over a throttled link; sizes are noted against §6.11.

---

## 16. Phase 3 task list

Written after probing the provider's test environment (one full load, deltas), so the mapping rests on real data. The
provider details stay in the private note. Every task ends with `swift build` clean and `swift test` green.

What the recorded data settled, as far as it shapes the design:

- The full load is one gzip file holding a JSON array of GeoJSON features; a delta answers in the body. One feature
  per NOTAM and per location: a NOTAM with several item A locations comes as one feature per location, each with its
  own provider id. So the served location is the feature's location, and `notam_location` is not needed.
- The ICAO text in the feature is the originator's text (number line, Q-line, items A–G), sometimes preceded by a
  provider header ("NOTAM REPLACED BY …", "ORIGINAL NOTAM"). It is the `raw` of the product and the source of the
  NOTAMR/NOTAMC reference, which has no structured field.
- Designators repeat across states, so a reference is resolved by designator **and** location. A NOTAM ended by a
  replacement or cancellation also comes back in the delta with a cancellation time.
- The "active" set also holds NOTAMC (valid 72 h), SNOWTAMs (no ICAO text; not served) and, in the test
  environment, stale NOTAMs whose end is long past (not stored).
- Sizes (test environment): 43,134 NOTAMs; 12.1 MB compressed, 74.7 MB uncompressed; ICAO text 13.4 MB in total;
  about 10 changed NOTAMs a minute in a delta.

### A. Core (no Vapor)

**1. ICAO NOTAM text parser.** `Sources/BlinkHubCore/Parsing/ICAONotam.swift`: number line (series of one or two
letters, number, year, NOTAMN/R/C and the referenced number), Q-line (FIR, code, traffic, purpose, scope, lower and
upper FL, centre and radius), items A–G with C's `EST`/`PERM`/`UFN`; tolerant of CRLF, missing spaces after `)`,
one-line texts, an enclosing parenthesis and a provider header before the number line.
Accept: every fixture text parses; parameterised edge cases (two-letter series, NOTAMC without C, F/G limits, E text
containing `C)`); a text without a number line is reported, not guessed.

**2. Provider GeoJSON mapper.** `Sources/BlinkHubCore/Parsing/NMSGeoJSON.swift`: the full-load array and the delta
envelope; one malformed feature is rejected with a reason, never the file; a record combines the parsed text (first)
with the structured fields (fallback); SNOWTAMs and features without ICAO text are rejected. GeoJSON is used, not
AIXM: it carries the ICAO text, the structured fields and the footprint, and is a quarter of the size.

**3. Wire types.** `Contract/Notam.swift`, `Contract/NotamsResponse.swift`: the contract's NOTAM object plus optional
`designator`, `fir`, `q`, `lowerLimit`, `upperLimit`; the answer adds `removed` (§E).

### B. Storage

**4. `notam` table.** `M006_Notam.swift` per §5.5 with these changes: `series`/`ref_series` `VARCHAR(4)`,
`text_e` `MEDIUMTEXT`, `schedule` `TEXT`, limits `VARCHAR(80)`; no `notam_location` (see above). The writer gains the
`notam` typed row and `product_payload` (the provider feature, `geojson`).
Accept: a fixture NOTAM round-trips through the writer; re-ingesting it allocates no change number.

### C. Ingestion

**5. Provider client.** `Sources/blinkhub/Ingest/NMSClient.swift` over a small request/response transport: token
cached in memory and renewed after 25 minutes, renewed once on `401`; full load = classification request with
`allowRedirect=false`, then the content path downloaded at once with the bearer token; delta = classification plus
`lastUpdatedDate`. `429`/`408` are distinct errors. Tokens and content paths never appear in a log line or an error.
Accept: stub-transport tests for token reuse, renewal on `401`, the two requests of a full load, error mapping.

**6. One NOTAM feed.** `Ingest/Feeds/NotamFeed.swift`, one feed (`notam`) on a 210-second slot, so the provider
never sees two pulls at once; each run records itself as `notam-full` or `notam-delta`. A full load runs when 24 h
have passed since the last full pull; otherwise a delta from the watermark minus 60 s (at most 24 h back). Guards
kept in `feed_state` before any request: no pull within 180 s of the previous one (restarts included), no full pull
within 24 h; backoff starts at 210 s. The watermark moves only after the commit.
Accept: stub tests for full-then-delta, the 180-second and 24-hour guards, watermark only after success.

**7. Applying changes.** `Ingest/NotamIngest.swift`, shared by the feed and the import command: upsert by provider
id in transactions of 1,000; a NOTAMR ends its reference (`superseded`), a NOTAMC (`cancelled`), resolved by
designator and location; a feature with a cancellation time is ended; on a full load, active NOTAMs absent from the
file and not updated since the file was built are ended (`cancelled`). NOTAMs already past their end are not stored.
Accept: fixture tests for each case; the full-load fixture twice gives no new change numbers.

**8. Retention.** Ended NOTAMs are purged 7 days after `ended_at` (§5.7); the highest purged change number is kept
so that an older cursor answers `410`.

### D. Administration

**9. `blinkhub watch add|remove|list`.** Aerodromes by default, `--fir` for FIRs; `list` shows the active NOTAM count
per watched location. **`blinkhub notam import <file.gz> --pulled-at <time>`** ingests a downloaded full load and
records it as the last full pull (seeding without a second pull).

### E. Read API

**10. `GET /v1/notams`.** `locations` (item A) and `firs` (item A, or Q-line FIR with an en-route or warning scope),
together at most 300; `cursor` as in §6.6, carrying the change number and both lists, so a shrunk list gets a delta
and only a grown one `fullReload`. Full answers: active NOTAMN/NOTAMR in effect or coming. Deltas: changed NOTAMs
including NOTAMC, plus `removed` for those that ended. Coverage `complete` when the feed is healthy and a full load
has been applied, `partial` before, `failed` after three failures. Same auth, ETag and digest as the other endpoints.
Accept: fixture tests for full, delta, grown and shrunk lists, `410`, the FIR filter.

**11. Documents.** `docs/openapi.yaml` and examples; `docs/starlog-contract.md` only where the output differs.

**12. Test deployment.** Migrate, seed the full-pull time of the probe, import the probe file, let deltas run.
Accept: rows ingested, deltas `ok` every 210 s, `/test/v1/notams` answers for real airports; sizes noted against
§6.11.

---

## 17. Phase 2 task list

Written after reading the live gateway directories (2026-12-02): 63 files under `fv`, 35 under `fk`, most of them
years old. What the files settled:

- One file per bulletin header, holding only the latest bulletin. Some headers exist twice, as `fvak21.pawu..txt` and
  `fvak21.pawu.vaa.ak1.txt` (an AWIPS copy with an extra identifier line, sometimes a different advisory). The latest
  file per header and issuer is the one read.
- The directory listings carry no `ETag` or `Last-Modified`; the files do. A file is fetched only when its time in the
  listing differs from the stored one.
- Layout varies by centre: blank lines between labels (Washington, Buenos Aires), aligned columns (Tokyo, Nadi, Miami),
  `+6 HR`, `+6HR`, `+06HR`, `PSN+06HR`, two labels on one line (`MAX WIND: NIL FCST PSN +6HR: NIL`), continuation
  lines with or without indentation, a preamble before `TC ADVISORY` (Miami, Honolulu), `DTG` without the slash,
  forecast times with or without `Z`, `NR:` instead of `ADVISORY NR:` (New Delhi), centre names or indicators after
  `TCAC:`. `FKPS20 NFFN` is a regional cyclone outlook, not an advisory.
- Test and exercise messages are common (`STATUS: TEST`, `STATUS: EXER`, `VOLCANO: TEST 999999`).

Every task ends with `swift build` clean and `swift test` green on macOS and Linux.

### A. Core (no Vapor)

**1. Advisory text parser.** `Parsing/AdvisoryText.swift`: WMO header (`TTAAii CCCC YYGGgg [BBB]`), the advisory line
found within the first lines (anything else is `notAdvisory`), labels found by a tolerant pattern (spacing, several
per line, continuation lines; after `RMK` only the closing labels), DTG, centre, subject (volcano name and number,
or cyclone name), position, advisory number, status, VA cloud areas (observed or estimated and `+6/+12/+18 HR`, with
levels, polygons, movement; several layers per step), TC observed and forecast positions with maximum wind, CB
polygon or radius and top, movement, intensity change, pressure; next advisory time or "no further advisories";
remarks. Unknown lines stay in the raw text and never reject a bulletin.
Accept: every live fixture of both directories parses or is classified as not an advisory; tests for each layout
variant, the coordinate forms, test/exercise flags and the final bulletin.

**2. Directory listing parser.** `Parsing/GatewayListing.swift`: file name, header, issuer and time of every entry;
latest entry per header and issuer.

**3. Wire types.** `Contract/Advisory.swift`, `Contract/AdvisoriesResponse.swift`: the Advisory object of §3.4 plus
`header`, `validTo`, `region`, `movement`, `intensityChange`, `pressureHPa`, `maxWindKt`, `track` (TC forecast
positions), `remarks`; the answer carries `removed`, `cursor`, `fullReload` and `complete`.

**4. METAR decoder.** `Decoding/MetarDecoder.swift`, `Decoding/ReportTime.swift`: starLOG's decoder (wind, gusts,
visibility in metres and statute miles, ceiling, vertical visibility, CAVOK, weather, COR/AUTO/NIL), extended with
temperature and dew point, QNH (`Q` and `A`), the cloud layer list, RVR and the trend kept as text.
Accept: starLOG's cases plus Pacific and US examples (NWWW, NFFN, NZAA, YSSY, KJFK).

**5. TAF decoder.** `Decoding/TafDecoder.swift`: groups (base, FM, BECMG, TEMPO, PROB, PROB TEMPO) with their periods,
AMD/COR/CNL/NIL, and the worst ceiling and visibility over a time window.

**6. Message formatting.** `Decoding/WeatherSummary.swift`: a one-line summary of a METAR (sky, weather, wind, QNH with
its arrow) and of a TAF (validity, worst ceiling and visibility); HTML escaping is done by the Telegram module.

### B. Storage

**7. Migrations.** `M007_Advisory` (`advisory` per §5.5, `subject` 120 characters, an index on issuer and header)
and `M008_Telegram` (`telegram_chat`, `telegram_watch` per §5.5; the watch's foreign key also cascades on update, so
a group migration moves its watches). The writer gains the `advisory` row.

### C. Ingestion

**8. Outbound retry.** A GET that fails below HTTP (for example an HTTP/2 stream closed by NOAA mid-download) is
retried once, after a second, within the same run. HTTP status errors are not retried.

**9. Advisory feed.** `Ingest/Feeds/AdvisoryFeed.swift`, feed `advisory` of source `noaa-tg`, every 5 minutes: both
listings, the latest file per header, only files whose listing time changed and is under 48 h old; a changed file
whose bulletin is older than 48 h or is not an advisory is counted and skipped. Upsert by wire id; an advisory
supersedes the active ones of the same centre and subject, or of the same header, issued before it; end of validity is
the last forecast time (at least issue + 6 h), or issue + 18 h (VAA) / 24 h (TCA) without forecast times. File
times are stored in `feed_state.detail` in the same transaction as the products.
Accept: stub tests for first run, unchanged listing (no fetch), supersession, 48-hour filter, test messages flagged.

**10. Retention.** Advisories purged 48 h after `valid_to`; the purge horizon makes older cursors answer `410`.

### D. Read API

**11. `GET /v1/advisories`.** `types=vaa,tca`, `corridor` + `halfWidthNM` (polygons, positions and track within the
half-width), `includeTest`, `cursor` (change number and a hash of the filters; changed filters give `fullReload`).
`complete` when the feed's last run succeeded. Same auth, ETag and digest as the other endpoints. `/v1/meta` lists
`advisories`.

### E. Telegram (off when `TELEGRAM_BOT_TOKEN` is empty)

**12. Client.** `Telegram/TelegramAPI.swift`: protocol `TelegramAPI` (`getMe`, `deleteWebhook`, `getUpdates`,
`sendMessage`, `setMyCommands`) and `TelegramBotClient` over the request/response transport, Bot API 10.4 field names
(`link_preview_options`, `allowed_updates`); errors keep `error_code`, `retry_after` and `migrate_to_chat_id`; the
token never appears in a log line or an error.

**13. Bot.** Long polling (timeout 50 s, `message` and `my_chat_member`), commands registered with `setMyCommands`:
`/start`, `/help`, `/watch <ICAO> [metar|taf|all]`, `/unwatch <ICAO>`, `/list`, `/wx <ICAO>`. Allow-list from
`TELEGRAM_ALLOWED_CHAT_IDS` (a chat outside it is answered with its chat id, so that the owner can add it); chats
stored in `telegram_chat`, watches in `telegram_watch`; removal from a chat sets `blocked_at`; a group migration moves
the chat id. The next update offset is kept in `worker_state` (`telegram-updates`), so a restart answers nothing
twice. The webhook is deleted at start (long polling and a webhook exclude each other).

**14. Notifier.** Reads METAR and TAF products past its `worker_state` position (starting at the current change number
on first run); one message per chat per pass with the summary and the raw text in `<pre>`; at most one message per
second per chat and 25 per second in total; `429` waits `retry_after`; `403` blocks the chat.

**15. Operations alerts.** To `TELEGRAM_OPS_CHAT_ID`: the start of an instance (version), a feed reaching 3
consecutive failures, and its recovery.

### F. Documents and deployment

**16.** OpenAPI, examples and contract (Advisory object, `/advisories`), changelog; deploy to test; advisories
ingested per centre and answer sizes noted.

---

## 18. Risks

| Risk | Effect | Mitigation |
|---|---|---|
| NOTAM provider production access is slow or refused | no production NOTAMs | request early; the test environment proves the integration; everything else works without it |
| The provider is not authoritative outside the US | foreign NOTAMs missing while shown as covered | honest coverage wording and an in-app notice; a second source can be added behind the same tables |
| NOTAM mapping assumptions wrong | contract object cannot be filled | settle on recorded data before anything depends on it |
| Provider rate limit breached | errors, possible suspension | one instance per environment, the writer lock, fixed schedule, backoff |
| NOAA API or gateway changes, or blocks the client | a feed stops | cache files, custom user agent, conditional requests, fixtures in tests, staleness alerts |
| Advisory text deviates from the template | an advisory is not decoded | raw text is always served; unknown lines never reject a bulletin; IWXXM as a later alternative |
| App Attest verification mistake | genuine apps locked out, or forged ones admitted | Apple's published vectors and recorded fixtures; administrator tokens as a fallback; development keys only on the test instance |
| Apple changes the attestation format | registration fails for new installs | existing devices keep their tokens; the verifier is one small, well-tested type |
| fluent-mysql-driver receives little attention | a bug stays open | only its lower layers do real work and they are maintained; SQLKit is used directly for anything unusual |
| MariaDB schema changes are not transactional | a failed migration leaves a half-changed schema | small, repeatable migrations; test instance first; additive changes |
| Single server, single process | outage means no updates | the app keeps its package data; `Restart=always`; health-checked deploys with rollback |
| Little free space on the system volume | installs or logs fail | toolchain and builds on `/opt`; journal is capped |
| OS support ends April 2027 | forced upgrade | static binary, plain systemd units and one environment file make the service easy to move |
| Satcom network blocks WebSocket or APNs | no push in flight | pull is the truth by design; 15-minute `/changes` polling |
| Secrets leak through the repository | credential revocation | §11 |
| NOTAM size estimates wrong | higher satcom cost | measure in Phase 3; first load is meant for the ground |
| Use as a primary briefing source | safety and liability | positioned as supplementary; raw text always shown; source and fetch time on every item |

---

## 19. Phase 4 task list

Subscriptions, the event log and delta sync (contract §5–6, plan §6.6, §6.8). Written on 2026-12-03 after Phases 1, 3
and 2. Every task ends with `swift build` clean and `swift test` green on macOS and Linux.

The client's cycle, which every task serves:

1. On the ground: `PUT /v1/subscriptions/{flightKey}` → `{ subscriptionID, lastSeq, snapshotRequired: true }`, then
   `GET /v1/subscriptions/{id}/snapshot` → everything the flight needs and the `lastSeq` it reflects.
2. In flight, every 15 min (or on a push): `GET /v1/changes?subscription={id}&after={lastSeq}&inline=1` → the events
   since, each with its item. One call brings the whole flight up to date; nothing changed is about 60 bytes.
3. When the remaining route changes (at most every 5 min): `PUT` again; the events that follow say what entered and
   what left the scope, so no snapshot is needed.

Design points settled here:

- **The event log describes the subscription's set exactly.** Every change to what the subscription holds is an
  event: `new` (hold the item, replacing a held copy of the same identity), `replace` (NOTAMR: drop `ref`, hold the
  item), `cancel` (the item `ref` ended early: NOTAMC, cancelled SIGMET, superseded advisory, withdrawn NOTAM; the
  item, when present, is the NOTAMC), `remove` (the item `ref` left the subscription's scope after a `PUT`). Expiry
  is not an event (§6.6): items carry their validity. METAR and TAF are never dropped by an event: the client keeps the
  latest METAR and the latest two TAFs per station. `remove` is an addition to the contract's action list.
- **`ref` names the item the action applies to**: the NOTAM designator (with `icao` = item A), the SIGMET or advisory
  id, the METAR/TAF station. For `replace` and `cancel` of a NOTAM it is the replaced or cancelled NOTAM, so the rule
  "drop `icao` + `ref`" needs no look into the item.
- **Inline items are built when `/changes` is read**, from the product the event points to (`product_id`), not stored
  per event: no duplicate storage per subscription, and the client gets the item's latest state. Events for the same
  identity are coalesced in an answer (only the last is sent; only the last METAR and last two TAFs per station), so a
  two-hour gap costs one METAR per station, not eight. `seq` values may skip in a `/changes` answer; the client takes
  `lastSeq` from the answer.
- **One subscription writer at a time.** Every writer of subscription tables (the matcher, `PUT`, `DELETE`, the purge)
  first locks the `subscription-matcher` row of `worker_state` (`SELECT … FOR UPDATE`), like the product writer lock of
  §5.6. Per-subscription `seq` is then gap-free without further locking, and the matcher can never race a scope change.
- **Pull-driven matching.** The matcher is a function "catch up from the stored product position to the current change
  number". A background loop calls it every 15 s, and `PUT`, `/changes` and the snapshot call it first, inside their
  own transaction. So an answer always reflects every product committed before it, and the snapshot's `lastSeq` and
  data come from the same database snapshot (no duplicates, no gaps). On its first run the position starts at the
  current change number (no backlog).
- **Scope**: `airports` (METAR, TAF, NOTAMs by item A), `firs` (NOTAMs whose item A is the FIR, or whose Q-line FIR is
  it with scope `E`/`W`, as `/notams`; SIGMETs of that FIR without a drawable area), `corridor` + `halfWidthNM`
  (SIGMETs and advisories as `/sigmets` and `/advisories`). Without a corridor, SIGMETs come only through `firs`, and
  advisories (a dozen worldwide) are all included.
- **NOTAM corridor filter** (deferred from Phase 3): with a corridor, a NOTAM selected only through a FIR is kept when
  its footprint comes within the half-width of the route: the provider's polygons when the feature has them, otherwise
  the Q-line circle (centre and radius). A NOTAM without a footprint is kept (it cannot be placed). Aerodrome NOTAMs
  (item A in `airports`) are never filtered. The same filter is offered on `GET /v1/notams` (`corridor`,
  `halfWidthNM`; a changed corridor gives `fullReload`).
- **Significance and `lastMinute`** (contract §6): NOTAM `critical` for an aerodrome or runway closure (Q-code subject
  `FA`/`MR` with condition `LC`, or `XX` with `CLSD`/`CLOSED` in item E), otherwise `caution`; `lastMinute` when
  `publishedAt` > `packageCreatedAt`. METAR/TAF `caution` when, with the subscription's `limits`, the new report is on
  the other side of a limit than the previous one of the station (ceiling and visibility each; a first report counts
  as crossing when below), otherwise `info`; TAFs use their worst ceiling and visibility. SIGMET and advisory `new`
  are `caution`. `cancel` and `remove` are `info`, except a NOTAMC (`caution`).
- **Snapshot**: `{ subscriptionID, lastSeq, asOf, metars, tafs, notams, sigmets, advisories, weatherCoverage,
  notamCoverage, sigmetsComplete, advisoriesComplete, inventory }`, ordered deterministically and evaluated at
  the start of the current minute (`asOf`), so a retry within the minute gets the same bytes (weak ETag, `304`). It depends only on the subscription's scope and the data, which is what
  a later immutable, pre-compressed, resumable bundle (§6.8, Phase 7) needs; Range support is not built now.
- **Inventory**: `{ count, digest }` over the NOTAMs, SIGMETs and advisories the subscription holds at `asOf` (those
  are the sets that only events change; METAR/TAF heal themselves with the next issue). Keys `notam|<location>|<series>
  <number>/<yy>`, `sigmet|<id>`, `vaa|<id>`, `tca|<id>`; digest = the first 16 hex characters of the SHA-256 of the
  sorted keys joined by `\n`. Validity is judged at `asOf` (server time), so the client's clock does not matter. Always
  in the snapshot; in `/changes` with `inventory=1` (not on every call: it costs a full scope evaluation).
- **Size**: answers aim at ~14 KB compressed (one TCP initial window). `/changes` returns at most 300 events per answer
  (`more: true` asks for another call); typical 15-minute deltas are far below.
- **Subscription row** (new table, additive migration M009; the reviewed §5.5 DDL plus): `firs` and `airports` as JSON
  (the matcher reads all live subscriptions into memory; `subscription_location` is not needed at this scale),
  `corridor` stored as an encoded polyline, `purged_seq` (highest purged event, for `410`), `expired_at` (the
  `subscription.expired` event was written). `subscription_event` as in §5.5.
- **Owners** (M010): a subscription has `owner_kind` (`device`, or `operator` for the operator tools' watches and alert
  rules) and `owner_ref` (the owner's name for it; required unless `device`). The matcher ignores the owner, so
  operator watches reuse the same engine; the device API only ever sees `device` subscriptions.
- **Later use by operator tools** (the MCP plan): a named watch is an `operator` subscription; its event `seq` is the
  stored server-side cursor ("what changed since" = the events after it, coalesced as in `/changes`). A raw cursor over
  products is also available without a subscription: `product.change_seq` (current value in `writer_state`), read with
  the same loader as the matcher (`StoredItems.changed(after:upTo:…)`), with the purge horizons in `worker_state`
  deciding when such a cursor is too old.
- **Daily NOTAM full load**: unchanged NOTAMs keep their change number (the writer compares `raw_sha256`), so a full
  load gives subscribers no events; only NOTAMs it ends or changes do. Tested end to end through the feed.

### A. Core (no Vapor)

**1. Subscription scope and matcher.** `Sources/BlinkHubCore/Subscription/SubscriptionScope.swift`: airports, FIRs,
corridor, half-width, products; `matches(notam:polygons:)` with the corridor filter, `matches(sigmet:)`,
`matches(advisory:)` (the `/advisories` corridor rule, moved here from the controller), `matches(station:)`.
Accept: parameterised tests for aerodrome, FIR item A, Q-line FIR with and without `E`/`W`, corridor in and out,
radius widening, polygon footprint, NOTAM without footprint, antimeridian route, products filter.

**2. Significance.** `Subscription/Significance.swift`: NOTAM closure rule, METAR/TAF limit crossing, `lastMinute`.
Accept: table tests for each closure form, each limit crossing direction, missing values, no limits.

**3. Wire types.** `Contract/Subscription.swift`: `SubscriptionRequest` (contract §5 plus optional `firs`, corridor
as `polyline` or `encoded`), `SubscriptionResponse`, `Event` (item typed by kind), `ChangesResponse`,
`SnapshotResponse`, `Inventory` with its key and digest functions; event coalescing as a pure function.
Accept: round trips; coalescing tests (same product, METAR per station, two TAFs, cancel after new).

### B. Storage

**4. Migration M009.** `subscription`, `subscription_event` (additive; the previous release ignores them).

### C. Matching

**5. Item loaders.** One loader per kind building wire items from product rows for a condition (by product ids, by
change range, or in effect for a scope); `/weather`, `/notams`, `/sigmets`, `/advisories` keep their own SQL.

**6. Matcher.** `Subscriptions/SubscriptionMatcher.swift`: under the subscription lock, reads the product changes in
(position, current], matches them against the live subscriptions, writes events with `seq` +1 per subscription and
the significance of each, a `subscription.expired` event once `validUntil` has passed, then stores the position.
NOTAMs ended by a NOTAMR/NOTAMC that exists give no own event; expired products give none.
Accept: DB tests for each kind and action, two subscriptions, the gap-free sequence, no backlog on first run,
expiry event once.

**7. Background loop and retention.** The loop runs with the ingestion (every 15 s). Purge (hourly): events older than
48 h (raising `purged_seq`), subscriptions 6 h after `validUntil`.

### D. API

**8. `PUT /v1/subscriptions/{flightKey}`** and **`DELETE`**: validation (flight key 1–64 of `[A-Za-z0-9_-]`, ≤ 300
airports and FIRs together, polyline 2–2,000 points, half-width 1–1,000 NM, `validUntil` in (now, now + 72 h], at most
20 live subscriptions per device); idempotent; a changed scope writes `new`/`remove` events for the difference; a new
or revived subscription answers `snapshotRequired: true`. `DELETE` answers `204`, also when absent.

**9. `GET /v1/subscriptions/{id}/snapshot`**, **10. `GET /v1/changes`** (`subscription`, `after`, `inline`,
`inventory`): `404` for another device's or an unknown subscription, `409` when `after` > `lastSeq`, `410` when
`after` is below the purge horizon; coalescing; `more`.

**11. NOTAM corridor on `/v1/notams`.** `corridor`, `halfWidthNM`; the cursor carries a key of the corridor; in a
delta a NOTAM that changed and no longer passes the filter is in `removed`.

**12. Documents.** OpenAPI paths and schemas, examples (`subscription-request.json`, `subscription.json`,
`snapshot.json`, `changes.json`, `changes-empty.json`), contract §4–6 marked 2026-12-03, `/v1/meta` feature
`subscriptions`, changelog.

**13. Test deployment.** Deploy to test, subscribe a realistic long-haul flight (NWWW–RJAA with alternates and FIRs),
measure snapshot and `/changes` sizes with `Accept-Encoding: gzip, deflate, br`, record them in LEARNING.md.

## 20. Phase 5 task list

Push: the WebSocket stream with resume, APNs alert and background pushes for several apps, invalid-token handling
(contract §5, §7; plan §6.10, §7.7). Written on 2026-12-03 on top of Phase 4: the stream and the pushes read the
events the matcher writes (§19); there is no second event engine. Every task ends with `swift build` clean and
`swift test` green on macOS and Linux.

The client's cycle, which every task serves:

1. At every launch and whenever iOS hands out a new APNs token: `PUT /v1/devices/{deviceID}` with the token and its
   environment → `{ deviceID, apnsEnvironment, pushAvailable }`.
2. In the foreground with a usable link: `wss://hub.blink.aero/v1/stream?subscription={id}&after={lastSeq}` (Bearer
   header). The socket first sends what happened since `lastSeq`, then each event as it is matched. On a close the
   client reconnects with backoff (2, 5, 15, 30, 60 s) and resumes from its `lastSeq`.
3. In the background: an alert for a last-minute or critical NOTAM; a background push (best effort) for other
   significant events; the next foreground `/changes` (or the socket's catch-up) is the truth.

Design points settled here:

- **Stream authentication: the Bearer header of the upgrade request**, checked by the same authenticator as every
  other route before the upgrade (`401` as plain HTTP, with the contract's error body). Never a token in the URL:
  URLs end up in logs. `URLSessionWebSocketTask` takes a `URLRequest`, so the header is free. On an open socket the
  token, its device and its app are checked again every 5 minutes; a revoked or expired token closes the socket with
  `4401`. Opening a socket counts as one request against the 60 per minute device limit.
- **One socket per subscription**, as the contract's URL says: resume, `lastSeq` and gaps are per subscription, and a
  device normally follows one flight. At most 4 open sockets per device (`429` before the upgrade). A new socket for a
  subscription that already has one **replaces** it (the old one is closed with `4001`): after a satellite drop the
  client reconnects long before the server notices that the old TCP connection is dead. At most 1,000 sockets per
  instance (`503`).
- **Catch-up is `/changes` on the socket.** After the upgrade the server sends the events after `after`, coalesced
  exactly like `/changes` (only the last event per item, last METAR, last two TAFs per station) and with their items
  inline (`inline=0` asks for hints only), at most 300 per batch; then every new event as it is matched. Coalescing
  skips `seq` values, so every stream frame carries **`prevSeq`** (addition): the `seq` of the previous frame on this
  socket, or `after` for the first. On the stream the gap rule is "`prevSeq` > `lastSeq` → `/changes` first"; a
  client that ignores `prevSeq` only makes a redundant `/changes` call.
- **Backpressure: pull, not queue.** Each socket keeps only its own `sentSeq`. When woken it reads its events after
  `sentSeq` from the database, sends one batch, waits until the writes are flushed, and only then reads again. Memory
  per socket is one batch whatever the client's speed. A batch not flushed within 30 s closes the socket (`4408`).
  The client sends nothing but pongs: inbound frames are limited to 1 KB and ignored.
- **Ping and idle timeout.** A ping every `ping` seconds (default 30; `ping=` 30–300 for constrained links, §6.10).
  A socket that has not answered the previous ping when the next one is due is closed (`4408`). `URLSession` answers
  pings by itself.
- **Delivery is confirmed by a pong.** Right after each batch the server sends a ping; TCP keeps order, so the pong
  proves the client received the batch (`ackedSeq`). Events acknowledged that way are never pushed. Events with no
  socket, or sent but not acknowledged within 20 s, follow the push rules. A socket that died silently when the app
  went to the background therefore cannot swallow an alert, and a live foreground socket keeps the phone quiet.
- **Close codes** (the client's reaction in brackets): `1001` server restart [reconnect]; `4001` replaced by a newer
  socket [stop this one]; `4401` token invalid [renew the token, reconnect]; `4404` subscription deleted, expired
  (after its `subscription.expired` event) or purged [stop; `PUT` again if the flight goes on]; `4408` ping or write
  timeout [reconnect]; `4409`, `4410` as the HTTP codes [snapshot]. Errors before the upgrade are HTTP with the error
  body: `400`, `401`, `404`, `409` (`sequence_ahead`), `410` (`sequence_expired`), `429`, `503`.
- **What is pushed** (per event not delivered by the stream; the device must have a valid token, its app a key, and
  push must be on):
  - **alert** (`apns-push-type: alert`, priority 10, `interruption-level: time-sensitive`): a NOTAM event (`new`,
    `replace`, `cancel`) with `lastMinute` or `significance: critical` (contract §7);
  - **background** (`content-available: 1`, priority 5): every other event of significance `caution` or `critical`
    (a METAR/TAF crossing a limit, a new SIGMET or advisory, a NOTAM change before the package);
  - **nothing**: `info` events (routine METAR/TAF, `remove`, ended SIGMETs and advisories): the next pull has them;
  - **nothing stale**: an event older than 10 minutes when the dispatcher sees it (after a restart or an APNs outage)
    is left to the next pull. A push about the state of an hour ago is worse than none.
- **Rate limits and coalescing for satellite links.** Per subscription and dispatch pass (one pass per matcher run,
  every 15 s): at most one alert and one background push. Several alert-worthy NOTAMs fold into one alert
  (`"WAAA · 3 NOTAMs"`, critical first). A background push at most every 15 minutes per subscription (the app's own
  refresh period; iOS throttles more anyway). At most 12 alerts per device per hour; beyond that they fold into the
  next background push. APNs itself keeps only the last undelivered push per app on an offline device. Every push is
  under 1 KB, and its `starlog` key names the newest event (its `seq` is the subscription's `lastSeq` at the time),
  so one `/changes` brings the app up to date.
- **Token storage.** `device.apns_token` (hex, lower case, 64–200 characters: Apple says not to assume 32 bytes),
  `device.apns_environment` (`production` for TestFlight and App Store builds, `sandbox` for builds run from Xcode),
  `device.apns_token_at` (new: when the token was registered, compared with the timestamp of a `410`),
  `device.apns_invalid_at`. Registered with `PUT /v1/devices/{deviceID}` (only the bearer's own device; another id is
  `404`). The same token held by another device of the same app (a reinstall) is cleared there. `apnsToken: null`
  unregisters. `liveActivityPushToken` is stored and not used (reserved).
- **Invalid tokens and APNs errors.** `410 Unregistered` (unless the token was registered after Apple's timestamp),
  `400 BadDeviceToken` (also a sandbox token sent to production) and `400 DeviceTokenNotForTopic`: `apns_invalid_at`
  is set and the device gets no pushes until the app registers a token again. `429 TooManyRequests`: that device
  backs off 1 minute, doubling up to 1 hour. `5xx` or a transport error: that key and environment back off 1 s,
  doubling up to 5 minutes, and the subscription's push position is not advanced, so the push is retried until it is
  stale. `403 ExpiredProviderToken` / `InvalidProviderToken`: one retry with a new JWT, then the key is disabled for
  an hour and logged by key id. Other `4xx` (a payload or topic error): logged and dropped.
- **Several apps and keys.** `app.apns_key_id` → `apns_key` (team id, key id, credential name); `app.apns_topic`
  (default: the bundle id). One JWT per key (ES256; header `kid`, claims `iss`, `iat`), renewed after 45 minutes
  (Apple: not more often than every 20, not less often than every 60). One HTTP/2 client (AsyncHTTPClient) with a
  connection per host; `api.push.apple.com` or `api.sandbox.push.apple.com` by the device's environment. One key per
  team serves every app of the team; a second team is one more `apns_key` row and one more credential.
- **Key material.** The `.p8` file reaches the process through systemd `LoadCredential=` (§10.3): the unit reads
  `/etc/blinkhub/apns/<TEAMID>-<KEYID>.p8` as root and the process finds it at
  `$CREDENTIALS_DIRECTORY/apns-<TEAMID>-<KEYID>`, readable by the service only. The key is never in the repository,
  the database or an environment file, and never logged: errors name the key id and credential name only.
- **Config.** `APNS_ENABLED` (default `false`): the explicit switch, so a test instance never pushes by accident.
  Switched on with no usable key, the process logs it once and pushes nothing; the stream works without APNs.
- **Push position.** `subscription.push_seq` (new; set to `last_seq` for existing rows so the first start pushes
  nothing old) and `subscription.push_background_at`. One dispatcher per process, poked after every commit of the
  subscription lock (`SubscriptionStore.withLock`) and run outside it: no network call ever holds the lock.
- **Cleanup.** A device's APNs token is cleared 30 days after it was marked invalid and when the device is revoked.
  Sockets close when their subscription is deleted, expires or is purged, when the token stops being valid, and on
  shutdown (`1001`). In-memory backoff and rate counters are pruned every hour.
- **Test push** (addition): `POST /v1/devices/{deviceID}/push-test` sends one alert to the device's own token
  (at most one per minute) and answers what APNs said. For the app's settings screen and to check a new key.
- **No WebSocket compression.** websocket-kit has no `permessage-deflate`, and Apache tunnels the socket untouched:
  frames are plain JSON. On a constrained link the app keeps polling `/changes` (Brotli) as §6.10 says; `inline=0`
  makes frames small hints. Frame sizes are measured in task 14.

### A. Core (no Vapor)

**1. Push policy.** `Sources/BlinkHubCore/Push/PushPolicy.swift`: the class of an event (`alert`, `background`,
`none`), staleness, and the plan of one dispatch pass for one subscription (alerts folded, background at most every
15 minutes, the device's alert budget).
Accept: table tests for each kind, action, significance and `lastMinute`; folding order (critical first); stale
events; background interval; alert budget overflow into background.

**2. Payloads.** `Push/PushPayload.swift`: alert and background JSON with the `starlog` key, title and body rules,
collapse id, and a hard limit of 4,096 bytes (the body is shortened, never the `starlog` key).
Accept: exact JSON for each shape; a 5,000-character NOTAM gives a payload ≤ 4,096 bytes; non-ASCII text cut on a
character boundary.

**3. Wire types.** `Contract/Device.swift`: `DeviceUpdateRequest`, `DeviceResponse`, `PushTestResponse`; `Event`
gains `prevSeq` (absent when null).
Accept: round trips; an `Event` without `prevSeq` decodes.

### B. Storage

**4. Migration M011.** `device.apns_token_at`, an index on `(app_id, apns_token)`, `subscription.push_seq`
(initialised to `last_seq`), `subscription.push_background_at`. Additive; the previous release ignores the columns.

### C. Stream

**5. Event reader.** The `/changes` read (events after a sequence, coalesced, items inline, `409`/`410`) moves into
one function used by `/changes` and the stream.

**6. Stream hub.** `Sources/blinkhub/Push/StreamHub.swift`: an actor holding the open sockets per subscription and
device, poked after every subscription-lock commit; it wakes the sockets whose subscription has new events and then
runs the push dispatcher.

**7. `GET /v1/stream`.** Validation before the upgrade (`subscription`, `after`, `ping`, `inline`; owner, `409`,
`410`, limits); the session: catch-up, live batches, `prevSeq`, ping with idle timeout, pong acknowledgement, token
re-check, replacement, close codes; shutdown closes every socket with `1001`.
Accept: unit tests of the session with a fake socket and clock (ping, pong, idle close, ack, write timeout); live
tests over a real socket (resume after a gap with coalescing and `prevSeq`, `409`/`410`/`401`/`404` before the
upgrade, replacement, `4404` on delete, a matched event reaching an open socket).

### D. APNs

**8. Client.** `Push/APNsClient.swift`: JWT (ES256 with swift-crypto, cached per key, renewed after 45 min), request
headers (`authorization`, `apns-topic`, `apns-push-type`, `apns-priority`, `apns-expiration`, `apns-collapse-id`),
host by environment, response classification (sent, invalid token with timestamp, retry later, provider token, drop),
over `HTTPTransport` so tests use a fake.
Accept: the JWT verifies with the public key and carries `kid`, `iss`, `iat`; headers per push type; each Apple error
maps to its outcome; one renewal on `ExpiredProviderToken`.

**9. Keys and administration.** `blinkhub apns add-key --team-id --key-id [--credential]`, `apns list`,
`apns disable <KEYID>`, `apns app <slug> --key <KEYID> [--topic <topic>]` (the key must be of the app's team). Keys
load from `$CREDENTIALS_DIRECTORY` on first use when `APNS_ENABLED=true`; the drop-in is `deploy/apns.conf.example`.

**10. Dispatcher.** `Push/PushDispatcher.swift`: for each device subscription with events beyond `push_seq` and not
acknowledged by a socket, the plan of task 1, one push per class, per-app topic and key, per-device environment;
invalid tokens marked; backoffs; `push_seq` advanced only when done.
Accept: DB tests with a fake transport: per-app topic and key, sandbox and production hosts, quiet while a socket has
acknowledged, push when the socket did not, invalid token marked and skipped afterwards, `5xx` retried, stale events
dropped.

**11. Device endpoints.** `PUT /v1/devices/{deviceID}` (validation, de-duplication across devices of the app,
`pushAvailable`), `POST /v1/devices/{deviceID}/push-test` (one per minute).

**12. Housekeeping.** Clear tokens 30 days after `apns_invalid_at` and on device revocation.

### E. Documents and deployment

**13. Documents.** Contract §5 and §7 marked 2026-12-03 (device registration, stream, close codes, `prevSeq`,
pushes as built), OpenAPI (`/devices/{deviceID}`, `/devices/{deviceID}/push-test`, `/stream`), examples, `/v1/meta`
features `stream` and `push`, changelog, README, the systemd drop-in for keys in `deploy/`.

**14. Test deployment.** Deploy to test; over `wss://hub.blink.aero/test/v1/stream` with an administrator-issued
device: catch-up, live event, reconnect and resume, frame sizes. APNs stays off until a key is installed.

## 21. Phase 7 task list

The candidates of §14 ("Later"), ordered by their value to a crew on a satellite link and scoped on measurements
made on 2026-12-03 (test instance, NWWW–RJAA subscription of §19, one-off requests to the NOAA servers with the
project's user agent). Every task built ends with `swift build` clean, `swift test` green on macOS and Linux (CI),
a test deployment and measured numbers in LEARNING.md.

| # | Candidate | Measured | Decision |
|---|---|---|---|
| 1 | Resumable snapshot bundles | Snapshot 724 KB plain: Brotli 5 (Apache) 80.3 KB, Brotli 9 78.7 KB, **Brotli 11 66.2 KB (−18 %)**, gzip 9 91.9 KB; Brotli 11 takes ~0.7 s of CPU per snapshot on the Mac | **Build.** The first load is the largest transfer of a flight and the one most often cut by a dropped link; resuming instead of restarting saves more than the 14 KB. |
| 2 | SIGMET cross-check against the gateway (`/data/raw/ws`, `wv`, `wc`) | 78 bulletins changed in 8 h; 40 SIGMETs in force: 37 from FIRs that the AWC feed also has, **3 (8 %) from FIRs absent from it** (Beirut, Mexico, Ho Chi Minh; in force for 2–3 h). Five more were issued ahead of their validity and are not a gap. The gateway keeps only the latest bulletin per header, so it complements the AWC feed and cannot replace it. No Pacific FIR was missing in the sample. | **Build, as a gap filler** (task 7–9), after the bundles: a missing SIGMET is a safety gap, and the parser reuses the advisory coordinate code. |
| 3 | PIREP/AIREP (`aircraftreports.cache.csv.gz`, 71 KB) | 1,227 reports over 1.5 h: 1,005 routine North Atlantic AIREPs (position, wind, temperature), 149 PIREPs over the contiguous US, 18 Alaska, **27 in the Pacific/Asia/Australia, none with turbulence or icing** | **Skip.** Outside the US the file is routine position reports, not hazard reports. Revisit if the AWC adds other regions. |
| 4 | G-AIRMET | US domestic product only (contiguous US) | **Skip.** No value for the Pacific operation; a further XML parser and per-forecast-hour geometry for it. |
| 5 | IWXXM advisories (`/data/raw/lu`, `lk`) | Issuers present: VAA from Montréal, Washington, Anchorage, Buenos Aires; TCA from Miami, Washington (WPC), Honolulu. **No Darwin, Tokyo, Wellington or Nadi**, and no TCA in the last 24 h | **Skip.** The Pacific centres send text only, and the text parser already gives their polygons; IWXXM would add structure for the Americas only. |
| 6 | FIR boundaries | The only good file is licence-restricted | **Defer, nothing built.** The app sends the FIRs of its route, which is all the server needs today; boundaries would only draw "ENTIRE FIR" SIGMETs and derive FIRs from a route. If wanted later: an operator-provided path (`FIR_BOUNDARIES_FILE`, off by default), loaded at start, never committed, never served to clients, used only for server-side tests. |
| 7 | Vapor 5 | GitHub releases: `5.0.0-beta.5` (2026-12-01); latest stable 4.122.4 | **Skip.** Still beta. Stay on Vapor 4.122.x. |

### A. Resumable bundles (contract §4, plan §6.8)

Design points:

- **Flow, two requests.** `POST /v1/subscriptions/{id}/bundle` builds (or reuses) the bundle of the current snapshot
  and answers a small JSON `{ bundleID, path, size, plainSize, digest, lastSeq, asOf, expiresAt }`; the app then
  downloads `GET /v1/bundles/{bundleID}` with a `URLSessionDownloadTask`, which resumes by itself after a drop
  (`Range`, `If-Range`). The snapshot endpoint is unchanged; a bundle is optional.
- **Body**: the snapshot JSON, byte for byte the same answer as `GET …/snapshot` in that minute, compressed with
  Brotli at quality 11 (window 22). **`Content-Type: application/octet-stream`, no `Content-Encoding`**, so the range
  arithmetic is on the bytes URLSession stores and nothing in between decodes them; Apache passes `/v1/bundles/`
  untouched (`deploy/apache-hub.conf`). The app decodes with the Compression framework (`COMPRESSION_BROTLI`, iOS 15
  and later) and checks `digest` (SHA-256 of the decoded JSON, also in `Blinkhub-Digest`).
- **Validators**: strong `ETag: "<SHA-256 hex of the compressed bytes>"`, `Accept-Ranges: bytes`,
  `Cache-Control: private, max-age=<seconds left>, immutable`; `206` with `Content-Range` for one range (`a-b`, `a-`,
  `-n`), `416` when unsatisfiable, the whole body for several ranges or a stale `If-Range`, `304` for a matching
  `If-None-Match`. HEAD answers the headers.
- **Lifetime**: 1 h from creation (enough to finish a resume on the ground or after take-off; short because the data
  ages). Expired: `410` `bundle_expired` (load a new one). Bundles are deleted with their subscription and by the
  hourly housekeeping after expiry.
- **Ownership**: a bundle belongs to the device that built it (another device's id answers `404`). The id is random
  (32 hex characters), not the content hash: two devices can produce identical bytes.
- **Storage**: table `bundle` (migration `M012_Bundle`), body as `MEDIUMBLOB`, so a resume survives a restart or a
  deploy. A repeated `POST` within the same minute for the same subscription reuses the row (same JSON digest), so a
  retry costs no recompression.
- **Cost**: Brotli 11 runs on the thread pool, one bundle at a time per process; ~1 s of CPU per first load.
- **Build**: the system `libbrotlienc` through a module map (`CBrotli`, like `CZlib`); `libbrotli-dev` on Linux
  (installed on rbx; added to the CI job), Homebrew `brotli` on macOS.

**1. Encoder.** `Sources/CBrotli`, `BlinkHubCore`-free wrapper `Brotli.compress(_:quality:window:)`.
Accept: round trip through the `brotli` decoder in tests (Linux and macOS); quality 11 smaller than quality 5 on the
snapshot example.

**2. Ranges.** Pure parser of `Range` / `If-Range` (single range, suffix, open end, invalid, unsatisfiable,
several ranges).
Accept: table tests.

**3. Migration M012 and store.** `bundle (id, device_id, subscription_id, plain_sha256, last_seq, as_of, plain_size,
body, created_at, expires_at)`, foreign key to `subscription` with `ON DELETE CASCADE`; purge in housekeeping.

**4. Endpoints.** `POST /v1/subscriptions/{id}/bundle`, `GET`/`HEAD /v1/bundles/{bundleID}`.
Accept: DB tests: the decoded bundle equals the snapshot of the same minute; reuse within the minute; `206` resume
reassembles the body; `If-Range` with another tag gives `200`; `416`; another device `404`; expired `410`; deleted
subscription deletes its bundles.

**5. Documents.** Contract §4 and OpenAPI (`/subscriptions/{id}/bundle`, `/bundles/{bundleID}`), examples, `/meta`
feature `bundles`, changelog.

**6. Test deployment.** Through Apache: bundle size against the snapshot with Brotli 5, a download cut half-way and
resumed with `Range`, build time on rbx.

**Done 2026-12-03** (tasks 1–6, on the test instance). Measured through Apache on the NWWW–RJAA subscription:
snapshot 723,680 B plain, 80,926 B with Apache's Brotli 5, **bundle 66,187 B (−18.2 %)**; `POST …/bundle` 3.1 s the
first time (1.7 s of it is the snapshot itself, ~1.3 s Brotli 11 on rbx), 1.7 s when reused; a download cut at
30,000 B and resumed with `Range: bytes=30000-` and `If-Range` reassembled byte-identical; the decoded bundle was
byte-identical to `GET …/snapshot` of the same minute and matched `digest`; `Range` beyond the end `416`.

### B. SIGMET gap filler from the gateway (plan §3.2)

Design points:

- **Feed `sigmet-tg`** (source `noaa-tg`, every 5 min): the `ws`, `wv` (volcanic ash SIGMET) and `wc` (tropical
  cyclone SIGMET) listings, files whose listed time changed (kept in `feed_state.detail`, as the advisory feed), at
  most 48 h old.
- **Parse** the bulletin (`<FIR> SIGMET <id> VALID ddhhmm/ddhhmm <MWO>-`, FIR name line, phenomenon, `OBS`/`FCST`,
  `WI` polygon with the advisory coordinate parser, `FL…`/`TOP FL…`/`SFC/FL…`, `MOV`/`STNR`, `CNL SIGMET`); anything
  unparsed is served as `undrawn` text with the raw bulletin. US domestic convective SIGMETs (`WST`) are skipped.
- **Only gaps are stored.** A gateway SIGMET is written only when the AWC feed holds no SIGMET of the same FIR,
  series and start of validity; when the AWC feed later has it, the gateway copy ends (`superseded`). Same wire id
  scheme as the AWC feed, so the client sees one identity. `source.provider` is `noaa-tg`, and `/sigmets` and
  subscriptions name the `noaa-tg` notice too.

**7. Parser** (`BlinkHubCore/Parsing/SigmetText.swift`), on recorded and scrubbed gateway bulletins.
**8. Feed and gap rule**, DB tests with AWC and gateway fixtures (gap stored, duplicate skipped, superseded when the
AWC feed catches up, `CNL`).
**9. Documents and test deployment**: contract note on `noaa-tg` SIGMETs, measured gaps per day.

**Done 2026-12-03** (tasks 7–9, on the test instance). First 15 minutes on test: 7 gateway copies at 03:14 Z, 10 at
03:26 Z out of 134 SIGMETs served (7.5 %): Beirut, Mexico (MMID), Ho Chi Minh, Warsaw (2), St Petersburg, Shanghai,
Melbourne (YMMM P12) and Khabarovsk (2). One, Nadi `NFFF 07` (issued 02:33 Z ahead of its 03:25 Z start), was
taken over by the AWC copy within 25 minutes and its gateway copy ended, as designed. `/sigmets` grew from 92 KB to
98 KB plain (18.7 to 19.4 KB with Brotli). A count over a full day is still to be taken.
