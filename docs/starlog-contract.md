# starLOG ↔ blinkHub contract (v1, draft)

Status: draft, 2026-12-01; subscriptions and events as built 2026-12-03; stream and push as built 2026-12-03 (Phase 5); data-source notices and data age as built 2026-12-03 (Phase 6, §3.1). Owner of the server side: blinkHub (`~/Sites/blinkHub`, Vapor 4, deployed on rbx). Owner of the client side: starLOG `BriefingKit/Live/` (Part 7 of the FLT cruise alternates plan).

blinkHub collects weather and NOTAMs on the server (NOAA Aviation Weather Center, FAA NMS-API with the server's credentials, other sources later). It serves them to starLOG apps and pushes changes. This document fixes the messages between the two. Anything not written here is free on either side.

## 1. Principles

1. **Push is a hint; pull is the truth.** Every event says *what* changed. The app confirms by fetching through the pull endpoints, unless the event carries the full item inline, which then has the same schema as the pull answer. A lost, duplicated or late event can never leave wrong data in the app.
2. **Raw text is authoritative.** METAR, TAF, NOTAM and SIGMET are sent as their original text plus a few machine fields (times, ids, coordinates). starLOG decodes the raw text with its own decoder, so there is one decoder for package, NOAA and blinkHub data. Fields the server decodes are optional extras.
3. **Additive only within v1.** New fields and new event kinds may appear; clients ignore what they don't know. Removing or renaming anything means `/v2`.
4. **No position, no crew.** The app sends a watch list (airports plus a route corridor), an opaque flight key and push tokens. It never sends the aircraft position, names, callsigns or the OFP.
5. **Coverage is explicit.** Every list answer says, per location, whether its data is `complete`, `partial`, `failed` or `none`. An empty list never means "nothing exists" unless coverage is `complete`.

## 2. Transport and authentication

- Base URL: `https://<rbx host>/blinkhub/v1` (exact host chosen on deployment). HTTPS only. JSON in UTF-8. Times are ISO 8601 UTC with `Z`, for example `2026-12-01T06:42:00Z`.
- Auth: `Authorization: Bearer <pilot token>`. A token is issued per pilot by blinkHub (sign-up flow is blinkHub's choice), revocable, and stored by the app in the Keychain. A `401` makes the app stop and show "blinkHub sign-in needed" in Settings › LIVE DATA, with no retry loop.
- Every response carries `schemaVersion: 1`.
- Errors: `{ "schemaVersion": 1, "error": { "code": "…", "message": "…" } }`, with HTTP `400` (bad request), `401`, `404`, `409` (sequence conflict), `410` (cursor or sequence too old; do a full pull), `429` (with `Retry-After`), or `5xx`.

## 3. Wire objects

These mirror starLOG's `BriefingKit` models. Names match so the client maps one to one.

```jsonc
// Source of any item
"source": { "provider": "noaa" | "noaa-tg" | "faa-nms" | "blinkhub", "fetchedAt": "2026-12-01T06:40:00Z" }

// METAR
{ "station": "WAAA", "raw": "WAAA 010630Z 09008KT 9999 FEW020 31/24 Q1009",
  "observedAt": "2026-12-01T06:30:00Z", "isCorrected": false, "source": {…} }

// TAF
{ "station": "WAAA", "raw": "TAF WAAA 010500Z 0106/0212 …",
  "issuedAt": "2026-12-01T05:00:00Z", "validFrom": "…", "validTo": "…",
  "isAmended": false, "isCorrected": false, "isCancelled": false, "source": {…} }

// NOTAM
{ "id": { "series": "A", "number": 2210, "year": 2026 },
  "location": "WAAA",                 // ICAO item A; mandatory, also on NOTAMR/NOTAMC
  "action": "new" | "replace" | "cancel",
  "references": { "series": "A", "number": 2187, "year": 2026 },   // NOTAMR/NOTAMC only
  "qCode": "QMRLC", "validFrom": "…", "validTo": "…" | null,
  "isPermanent": false, "isEstimatedEnd": false,
  "schedule": "0130-0400" | null,     // item D text as published
  "publishedAt": "2026-12-01T06:28:00Z",   // creation time; mandatory for live NOTAMs
  "raw": "A2210/26 NOTAMN Q) WAAF/QMRLC/…", "source": {…},
  // optional extras (blinkHub, 2026-12-01): "designator": "A2210/26", "fir": "WAAF",
  // "q": { "traffic", "purpose", "scope", "lowerFL", "upperFL", "lat", "lon", "radiusNM" }, "lowerLimit", "upperLimit" }

// SIGMET (one object per area; a multi-area bulletin gives ids ending -a, -b …)
{ "id": "WAAF-3-1796100000-a", "fir": "WAAF", "sequence": "3", "phenomenon": "EMBD TS",
  "area": { "polygon": [[-5.0, 115.5], [-5.5, 114.07], …] } | { "undrawn": "OBS W OF E10040" },
  "baseFL": null, "topFL": 530, "validFrom": "…", "validTo": "…",
  "movement": "MOV NW 10KT NC" | null, "isCancelled": false, "raw": "…", "source": {…} }

// ADVISORY (volcanic ash "vaa" or tropical cyclone "tca"; added 2026-12-02). Optional fields are absent, not null.
{ "id": "ADRM-FVAU02-20261202T0435Z", "type": "vaa" | "tca",
  "centre": "DARWIN", "issuer": "ADRM", "header": "FVAU02",
  "subject": "SEMERU 263300",          // volcano name and number, or cyclone name
  "advisoryNumber": "2026/1373", "issuedAt": "…",
  "position": [-8.1, 112.9167],        // volcano, or observed cyclone centre
  "region": "INDONESIA",
  "areas": [ { "step": "obs" | "+6" | "+12" | "+18", "validAt": "…", "baseFL": 0, "topFL": 150,
               "polygon": [[-8.1667, 112.9833], …], "radiusNM": 250, "movement": "W 05KT",
               "text": "SFC/FL150 S0810 E11259 - … MOV W 05KT" } ],   // VA cloud layers; TC cumulonimbus area
  "track": [ { "step": "+6", "validAt": "…", "position": [29.8333, 152.6667], "maxWindKt": 60, "text": "…" } ],  // TC only
  "movement": "ENE 25KT", "intensityChange": "WKN", "pressureHPa": 980, "maxWindKt": 65,   // TC only
  "remarks": "…", "nextAt": "…", "validTo": "…",
  "isTest": false, "isFinal": false, "raw": "FVAU02 ADRM 020435\nVA ADVISORY\n…", "source": {…} }
```

SIGMET notes (2026-12-03, Phase 7): SIGMETs come from the NOAA AWC feed (`source.provider` `"noaa"`). When the AWC
feed lacks a SIGMET that the NOAA/NWS gateway carries (measured: about 8 % of the gateway's SIGMETs in force, from FIRs
absent from the AWC feed), blinkHub serves the gateway copy with `source.provider` `"noaa-tg"` and an id ending in
`-ga`, `-gb`, … (the AWC copy of the same SIGMET would end in `-a`, `-b`, …). When the AWC feed catches up, the
gateway copy is cancelled (event `cancel`) and the AWC copy arrives as `new`. Gateway copies without a `WI` polygon
are `undrawn`. The `noaa-tg` notice applies to them.

Advisory notes (2026-12-02):
- Source: the NOAA/NWS gateway, which relays the bulletins of all nine VAACs and seven TCACs (`source.provider`
  `"noaa-tg"`). The app shows the issuing centre, not NOAA, as the originator.
- An advisory stays in effect until a later one of the same series (same issuer and subject, or same issuer and WMO
  header) replaces it, or until `validTo`: the last forecast time, else issue time + 18 h (VAA) or + 24 h (TCA).
  `isFinal` ("NO FURTHER ADVISORIES") does not end it before `validTo`.
- `isTest` covers `STATUS: TEST`, `STATUS: EXER` and VAAC service messages; they are served only with
  `includeTest=true`.
- A step without coordinates (`NO VA EXP`, `NOT AVBL`, `VA NOT IDENTIFIABLE …`) is an area with `text` only.

NOTAM notes (settled on the provider's data, 2026-12-01):
- `id.series` has **one or two letters** as published (`VA0967/26` → `"VA"`); `designator` carries the number as published. A parser that keeps one letter loses information.
- A NOTAM with several item A locations is served as **one object per location**, each with that location in `location`; numbers repeat across states, so a NOTAM is identified by `id` **and** `location`.
- `references` is read from the NOTAM's first line; the referenced NOTAM is identified by `references` + `location`.
- `qCode` may be null (a few NOTAMs carry no Q-line).
- `isEstimatedEnd: true` (item C ends with `EST`): `validTo` is an estimate, not an expiry. The server keeps serving the NOTAM after `validTo` until a NOTAMR or NOTAMC ends it (it then appears in `removed`); the client must not drop it at `validTo`. "Overdue" = `isEstimatedEnd` and `validTo` past.

Polygons are `[lat, lon]` in decimal degrees, open rings (closing point omitted), longitudes in [-180, 180]. A ring may cross the antimeridian; the client splits it.

### 3.1 Data-source notices and data age (as built 2026-12-03, Phase 6)

The app must show where data comes from and the conditions of each source. The texts are served once, in
`GET /v1/meta`; data answers name the ones that apply by id.

```jsonc
// GET /v1/meta (additions)
"notices": { "version": "2026-12-03",
             "items": [ { "id": "supplementary", "providers": [], "title": "Supplementary information", "text": "…" },
                        { "id": "noaa", "providers": ["noaa"], "title": "METAR, TAF and SIGMET", "text": "…" },
                        { "id": "noaa-tg", "providers": ["noaa-tg"], "title": "Volcanic ash and tropical cyclone advisories", "text": "…" },
                        { "id": "faa-nms", "providers": ["faa-nms"], "title": "NOTAMs", "text": "…" } ] },
"feeds": [ { "feed": "metar", "provider": "noaa", "updatedAt": "2026-12-03T05:14:00Z" }, … ]

// /weather, /sigmets, /notams, /advisories, snapshot
"notices": ["supplementary", "noaa"]
// snapshot and /changes
"feeds": { "metar": "2026-12-03T05:14:00Z", "notam": "2026-12-03T05:13:00Z", … }
```

- Notice ids are `supplementary` (all data) and the `source.provider` values `noaa`, `noaa-tg`, `faa-nms`. An answer
  lists `supplementary` first, then the providers of the data it can hold, also when its lists are empty (snapshot:
  by the subscription's `products`). Cache the texts by `notices.version`; an id the cache does not know means the
  texts changed: fetch `/meta` again. Show the texts as written.
- What the app shows: the `supplementary` notice wherever blinkHub data appears (for example in Settings › LIVE DATA
  and at the foot of a briefing page); the `faa-nms` notice with every NOTAM list; the `noaa` notice with weather and
  SIGMETs; for advisories the issuing centre (`centre`) on each advisory, plus the `noaa-tg` notice. NOTAMs must
  never be labelled "FAA NOTAMs" or "official".
- `feeds` gives, per feed, when blinkHub last checked the source successfully (also when nothing had changed), to the
  minute: the age of the data. Feeds: `metar`, `taf`, `sigmet` (provider `noaa`), `sigmet-gateway` (`noaa-tg`, the
  SIGMET gap filler, added 2026-12-03), `advisory` (`noaa-tg`, for `vaa` and `tca`), `notam` (`faa-nms`). A feed that has not succeeded yet is absent. Snapshot and `/changes` hold the
  feeds of the subscription's products; `/meta` holds all of them. The pull endpoints carry no times, so that their
  `ETag` stays valid; a pull-only client reads `/meta`. An old time (for example more than 15 min for `metar`) means
  the source or blinkHub is not updating: show the age.

## 4. Pull endpoints

| Method and path | Query or body | Answer |
|---|---|---|
| `GET /weather` | `ids=WAAA,YBCS,…` (≤ 300) | `{ metars: [METAR], tafs: [TAF], coverage: { ICAO: Coverage } }`. It returns the latest METAR, plus the latest and previous TAF, per station. |
| `GET /notams` | `locations=…`, `firs=…` (≤ 300 together), `cursor=<opaque>` optional | `{ notams: [NOTAM], removed: [{ id, location }], cursor: "…", fullReload: Bool, coverage: { ICAO: Coverage } }`. `locations` match item A; `firs` match item A or the Q-line FIR with scope `E`/`W`. Optional `corridor=<encoded polyline>&halfWidthNM=…` (2026-12-03): NOTAMs selected only through `firs` are kept when their footprint (provider polygon, else Q-line circle) comes within the half-width of the route; NOTAMs without a footprint are kept; a changed corridor gives `fullReload`. Without a cursor, or when a list has grown since the cursor (`fullReload: true`), the answer holds all NOTAMN and NOTAMR in effect or to come for those locations. With a cursor and the same or shorter lists it holds only changes since then, including NOTAMR and NOTAMC, and `removed` lists the NOTAMs no longer in effect. `410` means the cursor is too old. |
| `GET /sigmets` | `corridor=<encoded polyline>&halfWidthNM=300` optional | `{ sigmets: [SIGMET], complete: Bool }`. With `complete: true` the list is authoritative and replaces the client's live list. Without a corridor, the answer is the whole world. |
| `GET /advisories` | `types=vaa,tca`, `corridor=<encoded polyline>&halfWidthNM=300`, `includeTest=true`, `cursor=<opaque>`, all optional | `{ advisories: [ADVISORY], removed: [id], cursor: "…", fullReload: Bool, complete: Bool }` (added 2026-12-02). Without a cursor, or with other filters than the cursor's (`fullReload: true`), every advisory in effect; otherwise the new or changed ones since the cursor and the ids that ended or left the filter. `410` means the cursor is too old. |
| `GET /changes` | `subscription=<id>&after=<seq>`, `inline=1`, `inventory=1` optional | `{ events: [Event], lastSeq: Int, more: Bool, asOf?, inventory? }`, oldest first. `410` (`sequence_expired`) means the sequence is too old and `409` (`sequence_ahead`) that it is beyond the last event: load the snapshot. Details in §6 (2026-12-03). |
| `GET /subscriptions/{id}/snapshot` | | `{ subscriptionID, lastSeq, asOf, validUntil, metars, tafs, notams, sigmets, advisories, weatherCoverage, notamCoverage, sigmetsComplete, advisoriesComplete, inventory }`: everything the subscription holds and the `lastSeq` it reflects, read together (added 2026-12-03). It replaces the three pulls as the first load. Evaluated at the start of the current minute (`asOf`): a retry within the minute with `If-None-Match` gets `304`. |

| `POST /subscriptions/{id}/bundle`, then `GET /bundles/{bundleID}` | | The snapshot as an immutable, Brotli-11 bundle with resumable download (added 2026-12-03, Phase 7; details below). |
`Coverage` is one of `"complete" | "partial" | "failed" | "none"`.

Snapshot bundles (as built 2026-12-03, Phase 7). For the first load on a slow or unstable link:
- `POST /v1/subscriptions/{id}/bundle` → `{ bundleID, path: "bundles/<bundleID>", size, plainSize, digest, lastSeq,
  asOf, expiresAt }`. It compresses the snapshot of the current minute once with Brotli at quality 11 (measured on
  NWWW–RJAA: 66 KB, against 81 KB for `GET …/snapshot` with the proxy's Brotli and 724 KB plain). A repeat within the
  minute returns the same bundle.
- `GET /v1/bundles/{bundleID}` with a `URLSessionDownloadTask`: `application/octet-stream`, **no**
  `Content-Encoding`. Decompress with the Compression framework (`COMPRESSION_BROTLI`, iOS 15+), check `digest`
  (SHA-256 of the JSON, also in `Blinkhub-Digest`), then use it exactly like the snapshot answer (`lastSeq`, then
  `/changes`). Strong `ETag`, `Accept-Ranges: bytes`, one range per request (`206`), `If-Range`: the download task's
  resume data does all of this by itself.
- Kept 1 h; after that `410` `bundle_expired` (request a new bundle or load the snapshot). Only the device that built
  it can read it (`404` otherwise). The plain snapshot endpoint stays and needs no change on the client.

## 5. Devices and subscriptions

```jsonc
// POST /devices  →  { "deviceID": "…" }
{ "platform": "ios" | "macos", "appVersion": "1.4.0",
  "apnsToken": "hex…" | null, "apnsEnvironment": "production" | "sandbox",
  "liveActivityPushToken": "hex…" | null }

// PUT /subscriptions/{flightKey}  →  { "subscriptionID": "…", "lastSeq": 0 }
{ "deviceID": "…",
  "airports": ["WAAA", "YBCS", "NFFN", "…"],          // the app's remaining-route watch list
  "corridor": { "polyline": [[13.7, 100.7], …], "halfWidthNM": 300 },   // remaining route only
  "packageCreatedAt": "2026-11-26T06:05:00Z",          // NOTAMs published after this are "last-minute"
  "limits": { "minCeilingFt": 400, "minVisibilityM": 1500 },   // optional, for significance only
  "validUntil": "2026-12-01T20:10:00Z",                // block-in + 1 h; server drops it after
  "products": ["metar", "taf", "notam", "sigmet"] }

// DELETE /subscriptions/{flightKey}
```

- `flightKey` is opaque to the server: the app sends a SHA-256 of `flightID + revision + device salt`.
- The app sends `PUT` again whenever the watch list changes, at most once every 5 minutes. As the flight moves on, the list shrinks.
- A subscription expires at `validUntil`; the server then sends `subscription.expired` and stops.

As built (2026-12-03):
- The device is the bearer token's; `deviceID` in the body is accepted and ignored (contract change of §6.12 row 3).
- Additions: `firs: [ICAO]` (en-route NOTAMs, undrawn SIGMETs of those FIRs); `corridor.encoded` (an encoded polyline, precision 5) instead of `corridor.polyline`; `products` may add `vaa`, `tca` (default: all six).
- Answer: `{ subscriptionID, lastSeq, snapshotRequired, validUntil }`. `snapshotRequired: true` (new subscription, or one that had expired): load `GET /subscriptions/{id}/snapshot`, then read `/changes` from its `lastSeq`. A `PUT` that changes the scope of a live subscription needs no snapshot: the next events say what entered (`new`) and what left (`remove`). The same body again changes nothing.
- Scope: METAR/TAF of `airports`; NOTAMs of `airports` (never filtered) and of `firs` filtered by the corridor as on `/notams`; SIGMETs within the corridor's half-width, plus those of `firs` without a drawable area (all of `firs` without a corridor); advisories as `/advisories` (all without a corridor).
- Limits: 20 live subscriptions per device, 300 airports and FIRs together, 2–2,000 corridor points, half-width 1–1,000 NM (default 300), `validUntil` at most 72 h ahead. `DELETE` answers `204`, also when there is none.

Push registration as built (2026-12-03, **change**: replaces `POST /devices`; the device itself is created by App Attest registration):

```jsonc
// PUT /v1/devices/{deviceID}  →  { "schemaVersion": 1, "deviceID": "…", "apnsEnvironment": "production", "pushAvailable": true }
{ "apnsToken": "hex…" | null,               // the token from didRegisterForRemoteNotificationsWithDeviceToken, in hex
  "apnsEnvironment": "production" | "sandbox", // required with a token
  "appVersion": "1.5.0",                    // optional; kept when absent
  "liveActivityPushToken": "hex…" | null }  // reserved: stored, not used yet
```

- `{deviceID}` is the bearer's own device (the `deviceID` of the token answer); another id answers `404`.
- Send it at every launch and whenever iOS hands out a new token (tokens change after a restore or reinstall). It is idempotent. `apnsToken: null` (or absent) unregisters push.
- `apnsEnvironment`: `production` for TestFlight and App Store builds, `sandbox` for a build run from Xcode (the `aps-environment` entitlement of the build). A wrong value makes APNs refuse the token, and the server then stops pushing to it.
- The token is 64–200 hex characters (Apple does not promise 32 bytes); the server stores it in lower case. The same token on another device of the same app (an old install) is cleared there.
- `pushAvailable: false`: push is off on the server, the app has no APNs key yet, or no token is registered. The app then relies on the stream and its own 15 min refresh.
- When APNs reports a token invalid (`410 Unregistered`, `BadDeviceToken`, `DeviceTokenNotForTopic`), the server stops pushing to it until the app sends `PUT` again; the launch-time `PUT` heals it.
- `POST /v1/devices/{deviceID}/push-test` (addition): one test alert (`title` "blinkHub", `starlog.kind` = `"test"`, `seq` 0) to the registered token, at most one per minute; answers `{ "result": "sent" | "no-token" | "invalid-token" | "unavailable" | "failed", "reason"? }`. For a settings screen ("send a test notification").

## 6. Events

```jsonc
{ "seq": 42,                       // per subscription, strictly +1, starts at 1
  "eventID": "uuid",               // idempotency key
  "kind": "notam" | "metar" | "taf" | "sigmet" | "subscription.expired",
  "icao": "WAAA" | null,           // null for sigmet / subscription events
  "ref": "A2210/26" | "WAAF-3-1796100000-a" | null,
  "action": "new" | "replace" | "cancel" | "update",
  "issuedAt": "…",                 // the item's publication or issue time
  "sentAt": "…",
  "significance": "info" | "caution" | "critical",
  "lastMinute": true,              // NOTAM published after packageCreatedAt
  "item": { … } | null }           // optional inline item, same schema as §3
```

What the server should emit:
- `notam`: any new, replaced or cancelled NOTAM at a watched airport. `lastMinute: true` when `publishedAt > packageCreatedAt`. `significance: critical` for aerodrome or runway closures, otherwise `caution`.
- `metar` and `taf`: every new issue at a watched airport. `significance: caution` when, using the subscription's `limits`, the new report crosses a limit either way; otherwise `info`.
- `sigmet`: new, cancelled or amended SIGMETs intersecting the corridor.

As built (2026-12-03):
- Event kinds also include `advisory` (item: the ADVISORY object). `icao` is null for `sigmet`, `advisory` and `subscription.expired`. Null fields (`icao`, `ref`, `issuedAt`, `item`) are left out.
- `ref` names the item the action applies to: the NOTAM designator (with `icao` = item A), the SIGMET or advisory id, the METAR/TAF station. For `replace` and `cancel` of a NOTAM it is the **replaced or cancelled** NOTAM; the NOTAMR/NOTAMC itself is the `item`.
- Actions: `new` (hold the item, replacing a held copy of the same identity), `replace` (NOTAMR: drop `icao` + `ref`, hold the item), `cancel` (drop `ref`: NOTAMC with the NOTAMC as item, a NOTAM withdrawn by the source with no item, a cancelled SIGMET, a superseded advisory), `remove` (**addition**: `ref` left the subscription's scope after a `PUT`; for METAR/TAF it drops every report of station `ref`). `update` is not sent by this version. `subscription.expired` has action `cancel`. Expiry is not an event: items carry their validity.
- A METAR or TAF is never dropped by `cancel`: the client keeps the latest METAR and the latest two TAFs per station.
- Significance: NOTAM `critical` for an aerodrome or runway closure (Q-code `QFALC`, `QMRLC`, or `QFAXX`/`QMRXX` with `CLSD`/`CLOSED` in item E), otherwise `caution`; a NOTAMC `caution`. METAR/TAF `caution` when, with `limits`, the report is on the other side of a limit than the station's previous one (ceiling, visibility; a TAF by its worst values). SIGMET and advisory `new`: `caution`. Other `cancel` and `remove`: `info`.
- `/changes` with `inline=1`: every event that holds an item carries the item's **current** state. Of several events about one item only the last is sent, and only the last METAR and last two TAFs per station, so `seq` may skip inside an answer; take `lastSeq` from the answer. At most 300 events per answer (`more: true`: call again).
- `inventory` (snapshot always, `/changes` with `inventory=1`): `{ count, digest }` over the NOTAMs, SIGMETs and advisories held at `asOf`, keys `notam|<location>|<designator>`, `sigmet|<id>`, `vaa|<id>`, `tca|<id>`, digest = first 16 hex characters of SHA-256 of the keys sorted by UTF-8 bytes and joined by `\n`. Validity is judged at `asOf`. A different digest on the client: load the snapshot.
- Events are kept 48 h (§8). The server matches products within 15 s, and every `/changes`, snapshot and `PUT` first catches up, so an answer reflects everything stored before it.

The client handles each event the same way:
1. **Duplicate:** if `seq ≤ lastSeq`, ignore it.
2. **Gap:** if `seq > lastSeq + 1`, call `GET /changes?after=lastSeq` first.
3. **Apply:** apply the inline `item`, or fetch the matching pull endpoint for `icao` and `kind`.
4. **Advance:** set `lastSeq = seq`.

## 7. Channels

| App state | Channel | Contract |
|---|---|---|
| Foreground | WebSocket `wss://…/v1/stream?subscription=<id>&after=<seq>` (Bearer header) | Server sends Event JSON text frames and pings every 30 s. The client reconnects with backoff (2, 5, 15, 30, 60 s) and resumes with `after=lastSeq`. If the socket is down, the client keeps its own 15 min refresh. |
| Background or locked | APNs alert push (`push-type: alert`, `interruption-level: time-sensitive`) | For `lastMinute` NOTAMs and `significance: critical` only. `aps.alert.title` reads `"WAAA · new NOTAM"`; `aps.alert.body` holds the first 180 characters of the raw text. `apns-collapse-id` is the NOTAM ref. The custom key `"starlog": { "subscriptionID", "seq", "kind", "icao", "ref" }` is the event without `item`. Payload ≤ 4 KB. |
| Background | APNs background push (`content-available: 1`) | Best effort, for other events, carrying the `starlog` key only. The app may not wake; the next foreground pull catches up. |
| Lock screen | Live Activity push (`push-type: liveactivity`) | Reserved. The content-state shape will be defined when starLOG adds Live Activity pushes (plan Part 9). |

Stream as built (2026-12-03):
- `wss://hub.blink.aero/v1/stream?subscription=<id>&after=<lastSeq>[&ping=<30–300>][&inline=0]`, `Authorization: Bearer …` on the upgrade request (`URLSessionWebSocketTask(with: URLRequest)`). Never a token in the URL.
- Refusals come before the upgrade as plain HTTP with the error body: `400` (also `upgrade_required` without a WebSocket upgrade), `401`, `404`, `409` `sequence_ahead`, `410` `sequence_expired` (both: load the snapshot), `429` (rate limit, or `too_many_streams`: 4 sockets per device), `503`. `URLSessionWebSocketTask` reports them as a failed task whose `response` is an `HTTPURLResponse` with that status.
- Frames: text, one Event each, the §6 object plus **`prevSeq`** (addition): the `seq` of the previous frame on this socket, or `after` for the first. First the events after `after`, **coalesced as on `/changes`** and **with items inline** (default; `inline=0` gives hints), at most 300 per batch, then each new event within about 15 s of the data arriving. Because coalescing skips `seq` values, on the stream the gap rule of §6 is **`prevSeq > lastSeq` → `GET /changes?after=lastSeq` first** (a client that ignores `prevSeq` only makes an unnecessary `/changes` call). The client sends nothing.
- Pings every `ping` seconds (default 30). `URLSession` answers them itself; the pong confirms delivery (the ping payload is the `seq` of the last frame), and confirmed events are not pushed by APNs. A ping still unanswered when the next is due closes the socket. On a constrained or expensive link use `ping=300`, or do not hold the socket and poll `/changes` (Brotli-compressed; WebSocket frames are not compressed).
- One socket per subscription: a newer socket for the same subscription replaces the older one. At most 4 per device.
- Close codes: `1001` server restart → reconnect; `4001` replaced by a newer socket → do nothing on this one; `4401` token no longer valid (checked every 5 min) → renew the token, reconnect; `4404` subscription deleted, ended (after its `subscription.expired` event) or purged → stop, `PUT` again if the flight goes on; `4408` ping or write timeout → reconnect; `4410` events after the position were purged → load the snapshot. Any other close or a network error → reconnect with backoff 2, 5, 15, 30, 60 s and `after=lastSeq`.

Pushes as built (2026-12-03):
- Nothing is pushed for an event that an open socket confirmed with a pong. Events not confirmed within 20 s, or with no socket, follow these rules. An event older than 10 min when the server would push it is not pushed (the next pull has it).
- **Alert** (`apns-push-type: alert`, `apns-priority: 10`, `interruption-level: time-sensitive`, `sound: default`, `thread-id` = the subscription id, expires after 6 h): a NOTAM event (`new`, `replace`, `cancel`) with `lastMinute` or `significance: critical`. Title `"WAAA · new NOTAM"`, `"WAAA · NOTAM replaced"`, `"WAAA · NOTAM cancelled"`; several in one pass fold into one alert (`"WAAA · 3 NOTAMs"`, `"3 NOTAMs · NFFN, NWWW"`), critical first. **Change**: the body is the designator and item E (`"A1437/26 RWY 11/29 CLSD …"`), whitespace collapsed, at most 180 characters with `" (+2 more)"` when folded: the first 180 characters of the raw text are mostly the Q, A, B and C lines. **Change**: `apns-collapse-id` is `"<icao> <ref>"` (`"NWWW A1437/26"`: NOTAM numbers repeat across locations); none on a folded alert.
- **Background** (`content-available: 1`, `apns-push-type: background`, `apns-priority: 5`, expires after 1 h): any other event of significance `caution` or `critical` (a METAR/TAF crossing a limit, a new SIGMET or advisory, a NOTAM change that is not last-minute), at most one per subscription every 15 min; what comes in between is owed and sent when the interval ends.
- Nothing for `info` events (routine METAR/TAF, `remove`, ended SIGMETs and advisories).
- At most 12 alerts per device and hour; beyond that they fold into the next background push.
- The `starlog` key: `{ "subscriptionID", "seq", "kind", "icao"?, "ref"? }`. For an alert it names the NOTAM shown; for a background push the newest event of the subscription (its `seq` is the `lastSeq` to reach), so one `/changes` brings the app up to date. Payloads are at most 4 KB (in practice under 1 KB).

```jsonc
// alert
{ "aps": { "alert": { "title": "NWWW · new NOTAM", "body": "A1437/26 RWY 11/29 CLSD DUE TO WORK IN PROGRESS" },
           "interruption-level": "time-sensitive", "sound": "default", "thread-id": "<subscriptionID>" },
  "starlog": { "subscriptionID": "<subscriptionID>", "seq": 43, "kind": "notam", "icao": "NWWW", "ref": "A1437/26" } }
// background
{ "aps": { "content-available": 1 },
  "starlog": { "subscriptionID": "<subscriptionID>", "seq": 57, "kind": "metar", "icao": "NFFN", "ref": "NFFN" } }
```

## 8. Limits and housekeeping

- Pull requests: at most 60 per minute per token. `GET /weather` and `GET /notams` take at most 300 ids.
- The server keeps events for 48 h per subscription; older sequences answer `410`.
- Retention: subscriptions and device rows are deleted 6 h after `validUntil`; push tokens stay until the device unregisters or APNs reports them invalid.

## 9. Not covered yet (to settle in the blinkHub session)

- Pilot sign-up and token issue flow; whether one token may serve several devices.
- Exact host and path on rbx; TLS certificate.
- ~~How the server maps the NOTAM provider to the §3 NOTAM object~~: settled 2026-12-01 (GeoJSON; `publishedAt` = issue time; references from the text; see the NOTAM notes in §3). International coverage: the provider relays other states' NOTAMs and is not authoritative for them; the app should say so.
- ~~APNs key~~: settled 2026-12-03: the team's `.p8` key stays on the server and reaches the process through systemd credentials; one key serves every app of the team.
- ~~WebSocket proxying~~: settled 2026-12-03 (Apache `upgrade=websocket`, 660 s timeout).
- Live Activity content-state.
