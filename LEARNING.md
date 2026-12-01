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
