# blinkHub

The data feed of the starLOG iOS app: aviation weather (METAR, TAF), SIGMETs and, in later phases, NOTAMs and
volcanic ash / tropical cyclone advisories. blinkHub mirrors the NOAA Aviation Weather Center cache files into MariaDB
and serves them over a small JSON API to devices registered with Apple App Attest.

- Design and phased plan: [`docs/upgrade-plan.md`](docs/upgrade-plan.md)
- Client contract: [`docs/starlog-contract.md`](docs/starlog-contract.md)
- API description: [`docs/openapi.yaml`](docs/openapi.yaml) (examples in `docs/examples/`)

## Stack

Swift 6 (language mode 6, toolchain in `.swift-version`), Vapor 4, Fluent with the MySQL driver on MariaDB, swift-crypto
and swift-certificates for App Attest, Swift Testing. Linux and macOS.

```
Sources/BlinkHubCore   contract types, geometry, NOAA parsers, CBOR (Foundation only)
Sources/CZlib          system zlib, for the gzip cache files
Sources/blinkhub       the executable: configuration, database, ingestion, App Attest, API
Tests/                 Swift Testing suites and recorded fixtures (Tests/Fixtures)
```

## Local development

1. A local MariaDB with an empty database and an account for it.
2. Copy `.env.example` to `.env.development` (for `swift run`) and `.env.testing` (for `swift test`) and fill in the
   database values. Both files are ignored by git; never commit credentials.
3. Create the schema and run:

   ```sh
   swift run blinkhub migrate --yes
   swift run blinkhub serve            # INGEST_ENABLED=true starts the NOAA feeds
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
blinkhub routes
```

## API (v1)

| Method and path | Auth | Purpose |
|---|---|---|
| `GET /v1/meta` | none | version, features, limits, accepted apps |
| `POST /v1/attest/challenge` | none | one-time challenge |
| `POST /v1/attest/register` | none | App Attest registration, returns a device token |
| `POST /v1/auth/token` | none | token renewal with an assertion |
| `GET /v1/weather?ids=…` | bearer | latest METAR, latest and previous TAF, coverage |
| `GET /v1/sigmets[?corridor=…&halfWidthNM=…]` | bearer | active SIGMETs, worldwide or along a route |
| `GET /health` | loopback only | process and database up |

## Configuration

Environment variables, listed in `.env.example`. Required: `DATABASE_HOST` (loopback only: the database connection
runs without TLS), `DATABASE_PORT`, `DATABASE_NAME`, `DATABASE_USERNAME`, `DATABASE_PASSWORD`, `BLINKHUB_PORT`,
`BLINKHUB_PUBLIC_BASE_URL`, `HTTP_USER_AGENT`. A missing or malformed value stops the process with a message that
names the variable, never its value.

Data: NOAA Aviation Weather Center (public). blinkHub is supplementary information, not an approved briefing source.
