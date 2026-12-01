# Changelog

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
