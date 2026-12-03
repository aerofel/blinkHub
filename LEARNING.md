# LEARNING

## 2026-12-01 — Restart evaluation
- Legacy code (Vapor 4.10, MySQL `j_*` tables, Telegrammer) fetches nothing itself; it was a PATCH sink for an external collector. Restart as a new package.
- Vapor 5 is still beta (5.0.0-beta.4); build on Vapor 4.12x in async/Sendable style.
- On live NOAA data, JSON + Brotli (~8.3 KB) is about the same size as protobuf (~8.4 KB) or CBOR (~9.0 KB). Bandwidth savings come from delta sync + ETag + corridor filtering, not from the encoding.
- NOTAM source specifics are kept in the private note outside the repo (not here — public repo).
- Repo is public: no secrets or account identifiers in docs or code; secrets go in root-only EnvironmentFiles on the server.

## 2026-12-01 — Server setup on rbx (task 24/26 groundwork)
- Swift on rbx is swiftly 1.0.1 (`/usr/local/bin/swiftly`, env in `/usr/local/share/swift/env.sh`, toolchains under the login user's home). `--static-swift-stdlib` builds carry no libswift*.so and run as another user; no `/opt/swift` toolchain needed.
- swiftly picks the toolchain from `.swift-version` in the working directory; `deploy.sh` checks `swiftly list` first so a missing version fails instead of triggering an install.
- `readlink -f` prints a path even when the link does not exist; use `readlink -e` to test whether an instance link is set.
- `BrotliCompressionQuality`/`BrotliAlterETag` are server/vhost-level only (not inside `<Location>`); Ubuntu's `brotli.load` adds no global filter.
- `ConditionFileIsExecutable=/opt/blinkHub/%i/blinkhub` lets an enabled instance be skipped (not failed) before the first release.
- `systemd-analyze verify` exits non-zero while the binary is missing; that is the only complaint expected before the first deploy.

## 2026-12-01 — Phase 1 implementation (tasks 1–23)
- mysql-nio prepared statements do not support `INSERT … RETURNING` (debug assertion "Statement not closed"); use `SELECT LAST_INSERT_ID()` on the same connection (inside a transaction).
- SQLKit `raw(...).first()` on MySQL can leave a statement open; use `.all().first`.
- `Data` is not `MySQLDataConvertible`: bound as-is it is written through `Codable`. Wrap bytes for BINARY/BLOB columns (`Binary`).
- Fluent's MySQL driver reads a database-generated id only into `Int`-like types; `UInt16` fails with "not valid as a last insert ID".
- `\(binds: ids)` in `SQLQueryString` renders `?, ?, ?` without parentheses: write `IN (\(binds: ids))`.
- JSONEncoder key order is not stable between encodes; ETags need `.sortedKeys`.
- `Application.Services` already exists in Vapor; name app storage types differently (`HubServices`, `app.hub`).
- Executable targets are testable with `@testable import`; fixtures shared by both test targets are read via `#filePath` instead of bundle resources (works on Linux).
- AWC SIGMET JSON: `coords` is one ring for `AREA` and a list of rings for `AREAS`; areas crossing 180° are split upstream and may carry a longitude > 180 (normalise); US series names (`WHISKEY 1`) exceed 8 characters.
- The AWC cache CSV now starts directly with the header row (no status lines); files change every minute, so 2-minute polls rarely see a 304, but the server does answer 304 to the stored ETag.
- Corridor expectations in tests were computed independently (dense sampling on the sphere in Python) rather than with the code under test.
- The deprecated `RFC5280Policy(validationTime:)` warns; the injected validation time uses the `@_spi(FixedExpiryValidationTime)` initializer, as in Offto.

## 2026-12-01 — First deploy on Linux
- swift-corelibs-foundation `XMLParser.parse()` returns true for a truncated document (macOS returns false). Track element depth and require a closed root element.
- Quote env-file values containing spaces/parentheses (`KEY="a (b)"`): systemd strips the quotes, and the file stays valid if a shell ever sources it.
- "Failed to set thread priority … errno=13" at startup is harmless under the hardened unit (no realtime scheduling allowed).
- First release build on the server takes ~3.5 min (Vapor + deps); tests run there with DATABASE_* unset, so DB suites skip.

## 2026-12-01 — Phase 3 (NOTAMs)
- `blinkhub@.service` runs the migrations at start: a "schema missing" guard in a feed never fires after a deploy. Any state a new feed needs (here: the time of a manual full pull) must be in the database **before** `deploy.sh` restarts the instance. Not doing so cost one extra full pull on the test account.
- The provider's full load is ~43k NOTAMs, 12 MB gzip / 75 MB JSON; parse + apply via `notam import` peaks at ~400 MB RSS and 26 s on rbx (unit cap 1 GB). First insert of 43k rows ~700 rows/s.
- Provider features come one per location (a multi-location item A is split), and the same NOTAM can appear twice under two ids: identify by number + location, end references by number + location, de-duplicate when serving.
- References (NOTAMR/NOTAMC) exist only in the ICAO text's first line; some texts start with a provider header before `(A0223/26 NOTAMN`, so search for the number line instead of anchoring at the start.
- `LTXX`-style Q-line FIRs are valid indicators (several FIRs), not parse errors.
- A slot interval close to a rate limit plus jitter can violate it (180 s slots + 10 s jitter give 171 s gaps): use an interval above the limit (210 s) and a stored "last pull" guard that survives restarts.
- MariaDB `JSON_SET(NULL, …)` is NULL: wrap with `COALESCE(detail, '{}')`.

## 2026-12-02 — NOTAM EST ends
- An item C ending in `EST` is an estimate, not an expiry (ICAO practice): the NOTAM stays in force until a NOTAMR/NOTAMC ends it. Generic "expire at `valid_to`" housekeeping must skip EST NOTAMs, and ingest/serve filters must treat them as in force. The provider's own "active" set keeps such NOTAMs for years (back to 2001 on the test environment).
- Rows already expired by the old rule are reactivated when the provider sends them again (delta or full load), so the fix repairs data without a manual step.

## 2026-12-02 — Phase 2 (advisories, decoders, Telegram)
- Gateway directories (`/data/raw/fv/`, `/fk/`) send no `ETag`/`Last-Modified` on the listing (the files do): compare the listed minute times, kept in `feed_state.detail` and written in the product transaction.
- Most gateway files are years old; some headers exist twice (`fvak21.pawu..txt` and an AWIPS copy `….vaa.ak1.txt` with an extra id line and sometimes another advisory): take the latest file per header and issuer.
- Not everything under `fv`/`fk` is an advisory: regional cyclone outlooks (`FKPS20 NFFN`), `PART 2` of long London bulletins, `VA EXTENDED ADVISORY`, a WINTEM under `FVXX01 SABM`. Classify by the advisory line, don't reject.
- Advisory layouts differ per centre (blank lines, aligned columns, two labels on one line, `+6 HR`/`+6HR`/`+06HR`, `PSN+06HR`, `NR:`, DTG without slash, forecast times without `Z`, preambles before `TC ADVISORY`). A label regex anchored on "start or whitespace" + colon, with only closing labels accepted after `RMK`, handles them all.
- VAAC "USER MESSAGE" bulletins (service notices, `PSN: S0000 W00000`) are not advisories: flag them like tests.
- `Regex<AnyRegexOutput>` is not `Sendable`: a `static let` of it fails under Swift 6; keep the pattern text static and compile per call (cheap at this volume).
- Telegram: `getUpdates` refuses while a webhook is set, so delete it at start; keep the update offset in the database so a restart does not answer commands twice; the request URL holds the token, so never let a transport error's description through.
- `ON UPDATE CASCADE` on `telegram_watch`'s foreign key makes a group→supergroup migration a single `UPDATE telegram_chat SET chat_id`.
- Live on test: 12 active VAAs (Washington 6, Darwin 4, Buenos Aires 1, Tokyo 1), no TCA; `/v1/advisories` 28 KB plain, 5 KB Brotli.

## 2026-12-02 — Apache picks gzip over Brotli
- With `AddOutputFilterByType BROTLI_COMPRESS;DEFLATE`, Apache 2.4.52 answers gzip as soon as the client also accepts gzip (q-values ignored). URLSession sends `gzip, deflate, br`, so iOS got gzip. Fix: `SetEnvIfNoCase Accept-Encoding "(^|[\s,])br($|[\s,;])" no-gzip` in the `/v1/` LocationMatch. Test with the exact client header, not `Accept-Encoding: br` alone.
- rbx defaults that matter for satellite clients: cubic (BBR not loaded), `tcp_slow_start_after_idle=1`, `SSLSessionCacheTimeout 300` (TLS resumption lost between 15 min polls).

## 2026-12-03 — Phase 4 (subscriptions and delta sync)
- InnoDB fixes a transaction's read view at its first *consistent* read, not at `START TRANSACTION` and not at a
  locking read. A writer lock taken with `SELECT … FOR UPDATE` must be the first statement; any plain `SELECT` before
  it would read a snapshot older than the previous lock holder's commit (duplicate `seq` numbers). Creating the lock
  row therefore happens in its own statement before the transaction.
- Pull-driven matching (catch up under the lock at the start of `PUT`, snapshot and `/changes`) makes `lastSeq` and
  the snapshot data come from one read view, so there is no window of events that are both in the snapshot and after
  `lastSeq`. The 15 s background loop is only for timeliness.
- A product row keeps only its latest `change_seq`: a NOTAM inserted and withdrawn between two matcher passes yields
  one `cancel` event and never a `new`. Tests must expect the collapsed state, not the history.
- A response that carries "now" (`asOf`) never matches `If-None-Match`. Evaluating the snapshot at the start of the
  minute made retries within the minute `304` (seen on test: 200 → 304, 80.6 KB → 0 B).
- Re-upserting a fixture with the same `raw` is not a change (`raw_sha256`): a test that "moves" a NOTAM must change
  its text.
- Measured on test (NOTAM provider test environment, NWWW–RJAA, 12 aerodromes, 5 FIRs, 150 NM corridor, Brotli via
  Apache with `gzip, deflate, br`): snapshot 846 NOTAMs + 11 METAR + 22 TAF + 3 SIGMET = 722 KB plain / 80.6 KB br;
  the corridor filter halves the NOTAMs (`/notams` 1.29 MB / 139 KB br → 707 KB / 78 KB br); empty `/changes` 56 B;
  16-minute delta (7 weather events, inline) 3.3 KB / 797 B br; inventory check 113 B; `PUT` body 401 B with an
  encoded polyline. RJJJ (336) and RJTT (178) dominate the NOTAM volume.

## 2026-12-03 — Operator API
- VaporTesting's in-memory tester has no peer address (`remoteAddress` is nil). A loopback-only check must refuse nil;
  test it with `app.testing(method: .running(hostname: "127.0.0.1", port: 0))` (port 0 is allowed).
- `SET STATEMENT max_statement_time=3 FOR SELECT …` works as a prepared statement with binds (mysql-nio, MariaDB 13);
  the timeout error's description contains `max_statement_time`.
- A non-NULL `valid_until` with an optional expiry: store a far sentinel (2100-01-01) and answer it as absent.
- Two agents running `swift test` against one database empty each other's tables: point a second worktree at its own
  `test_*` database with `DATABASE_NAME=… swift test` (the process environment overrides `.env.testing`).

## 2026-12-03 — Phase 6 (data-source notices)
- Times in a pull answer's body defeat its `ETag`/`304` (a feed's last check moves every 1–5 min), so feed times go
  only where the body changes anyway (snapshot, `/changes`, `/meta`), floored to the minute so retries within a
  minute stay byte-identical. Notice texts live once in `/meta`; answers carry ids only.
- Cost on the in-flight path: an empty `/changes` grew from 56 B to 118 B with Brotli (+62 B per poll, ~3.5 KB per
  14 h flight at 15 min). `/meta` with the four texts: 1.8 KB plain, 761 B Brotli.
- macOS `/usr/bin/curl` (SecureTransport build) has no Brotli: with `--compressed` and a `br` answer it writes an
  empty file and reports 0 bytes. Measure with Homebrew curl (`/opt/homebrew/opt/curl/bin/curl`).
- `deploy.sh` runs the test suite on rbx before switching: an OpenAPI example left uncommitted (the example test
  compares it with the served notices) stopped a deploy, which is the intended guard.
- The login user on rbx cannot read the instance's journal; a feed's health is visible from outside in `/v1/meta`
  (`feeds[].updatedAt`).

## 2026-12-03 — Phase 7 (bundles, SIGMET gap filler, scope)
- Brotli 11 against Apache's Brotli 5 on the 724 KB NWWW–RJAA snapshot: 66.2 KB against 80.9 KB (−18 %); gzip 9
  91.9 KB. Brotli 11 costs ~1.3 s on rbx (0.7 s on the Mac), so it is done once per bundle, one at a time, on the
  thread pool. Building the snapshot itself takes ~1.7 s on test.
- Resumable downloads: serve the compressed bytes as `application/octet-stream` with no `Content-Encoding`, so ranges
  count stored bytes and URLSession's resume data stays valid; Apache's `mod_proxy` passes `Range`/`206` through and
  its compression is off for `/v1/bundles/`. iOS decodes Brotli with the Compression framework
  (`COMPRESSION_BROTLI`, iOS 15+). Vapor answers `HEAD` on a `GET` route by itself.
- `libbrotli-dev` is already on rbx (headers, `.so`, `pkg-config libbrotlienc`); CI installs it. On the Mac,
  Homebrew's dylibs are built for macOS 26 and the package targets 14: a harmless linker warning.
- Adding a defaulted parameter to `AWCSigmetJSON.areas(of:)` broke every `flatMap(AWCSigmetJSON.areas(of:))`
  reference: add an overload instead.
- `sigmet.wire_id` is UNIQUE across sources: a second source for the same SIGMET needs its own ids (`…-ga`), which
  also gives the client a clean `cancel` + `new` when the AWC feed catches up.
- Gateway SIGMET listings: `ws` ~98 KB, `wv` ~52 KB, `wc` ~25 KB, no validators; the first run of the gap filler
  fetches ~80 files sequentially (~40 s). The gateway keeps one bulletin per header, so it complements the AWC feed.
- Scope measurements: AWC aircraft reports are North Atlantic AIREPs and US PIREPs (27 of 1,227 in the
  Pacific/Asia/Australia over 1.5 h, none with turbulence or icing); IWXXM advisories on the gateway come only from
  the Americas centres; Vapor 5 is still `5.0.0-beta.5` (2026-12-01).
- Gap filler live on test: 10 of 134 served SIGMETs (7.5 %) came from the gateway after 15 min (Beirut, Mexico,
  Ho Chi Minh, Warsaw, St Petersburg, Shanghai, Melbourne, Khabarovsk). SIGMETs issued ahead of their start are
  missing from the AWC feed for a while: Nadi `NFFF 07` (issued 02:33 Z) reached the AWC feed between 03:14 and
  03:26 Z and its gateway copy ended.
- `probe.sh raw <name> <path>`: argument order matters; a reversed pair silently fetched 404s for 15 minutes.

## 2026-12-03 — Pushing workflows, parallel agents, production checks
- `gh`'s OAuth token cannot create `.github/workflows/*` without the `workflow` scope ("refusing to allow an OAuth App…"). Pushing over SSH (`git remote set-url --push origin git@github.com:…`) avoids it.
- Two agents in one working tree: give the second one its own `git worktree` on a temporary branch, number its migrations apart (M020 against M011–M019), then fast-forward `main` and delete the branch.
- Deploy restarts keep the NMS pull spacing: the new process skips its first pull when the previous one was less than 180 s before.
- Real data, test instance: an unchanged daily NOTAM full load changed 29 of 44,084 NOTAMs (no change storm), but added 1,387 old NOTAMs that never came through a delta. To be compared with production.
