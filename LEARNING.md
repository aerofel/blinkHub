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

## 2026-12-03 — Phase 5 (stream and push)
- Vapor 4.122: a request with `Connection: Upgrade` answered without `101` leaves its connection unusable (the HTTP
  decoder has already switched to the upgraded protocol). Apache reuses backend connections, so every second refusal
  on `/stream` hung until the proxy timeout; loopback tests with fresh connections never showed it. Fix: a route
  middleware sets `Connection: close` on every non-101 stream answer (Vapor still appends its own `keep-alive`;
  Apache honours the `close`). `Request.isKeepAlive` is internal, so the app cannot close the connection itself.
- websocket-kit: `channel` is internal; the only public way to drop a dead peer after sending a close frame is
  `ws.pingInterval` (its timeout closes the channel). The synchronous `onText`/`onPong` must run on the event loop
  (`NIOLoopBound` precondition trap from an `onUpgrade` Task); use the async variants or none.
- No `permessage-deflate` in websocket-kit, and Apache tunnels the socket: frames are plain JSON. Measured through
  Apache (NWWW–RJAA, 12 aerodromes, 5 FIRs): METAR frames 446–475 B, inline NOTAM frames 982–2,504 B (median 1.2 KB),
  hint frames (`inline=0`) ~240 B; a 10-frame catch-up 6.95 KB plain, 1.65 KB if it were deflated. On satcom,
  `/changes` with Brotli stays cheaper than a held socket.
- A socket stayed open 12.6 min through Apache (`timeout=660`) with 30 s pings; live NOTAM events arrived on the
  provider's 210 s delta slot. URLSessionWebSocketTask reports a refused upgrade as a failed task whose `response`
  carries the HTTP status, and server close codes in `closeCode` (4001 seen on replacement).
- Between two matcher passes a product keeps only its latest state, so tests of stream coalescing must run the
  matcher after each write.
- Push quiet-while-connected needs proof of delivery, not just an open socket: every ping carries the last sent
  `seq`, and the pong echoes it (TCP order), so the dispatcher skips exactly what the client received.
- gitleaks `generic-api-key` flags identifiers ending in `key` followed by a type (`var privateKey: P256…`), hex
  example tokens and the RFC 6455 sample nonce: rename (`signer`), use low-entropy examples, build nonces at run time.
- Redocly wants a 2xx on every operation; a WebSocket route has only `101`: one entry in `.redocly.lint-ignore.yaml`.
