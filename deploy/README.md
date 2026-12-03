# Deployment

blinkHub runs on one Linux server (Ubuntu 22.04) behind Apache, as two systemd instances of one template unit:
`blinkhub@prod` on `127.0.0.1:8280` (public at `https://hub.blink.aero/v1/`) and `blinkhub@test` on
`127.0.0.1:8281` (public at `https://hub.blink.aero/test/v1/`). Background and reasons: `docs/upgrade-plan.md` §10.

| File | Installed as |
|---|---|
| `blinkhub@.service` | `/etc/systemd/system/blinkhub@.service` |
| `blinkhub@prod.service.d/instance.conf` | `/etc/systemd/system/blinkhub@prod.service.d/instance.conf` (port, public URL) |
| `blinkhub@test.service.d/instance.conf` | `/etc/systemd/system/blinkhub@test.service.d/instance.conf` |
| `apns.conf.example` | `/etc/systemd/system/blinkhub@<instance>.service.d/apns.conf` once a key exists (see APNs keys) |
| `apache-hub-http.conf` | `/etc/apache2/sites-available/<nn>-hub.blink.aero.conf` (port 80: ACME challenge, redirect) |
| `apache-hub.conf` | `/etc/apache2/sites-available/<nn>-hub.blink.aero-ssl.conf` (port 443: the proxy) |
| `deploy.sh` | run from the checkout: `/opt/blinkHub/src/deploy/deploy.sh` |

In both Apache files, replace `@ADDRESS@` with the address form the server's other virtual hosts use.

## Layout

```
/opt/blinkHub/                 owned by the deploy user
  repo.git/                    bare repository: the push target
  src/                         working clone of repo.git, build workspace only
  releases/<UTC time>-<sha>/   blinkhub (static binary, 0755) and version.env
  test -> releases/…           the release blinkhub@test runs (created by the first deploy)
  prod -> releases/…           the release blinkhub@prod runs (created by the first promote)
/etc/blinkhub/{prod,test}.env  root:root 0600, secrets (database, providers); never in this repository
```

The service runs as the system user `blinkhub` (no shell, no home). It can read and execute a release but not
write it, and it cannot read the environment files (systemd reads them as root). The process writes nothing to
disk; logs go to the journal (`journalctl -u blinkhub@test -f`).

## Toolchain

The server's existing swiftly installation (the deploy user's toolchains), shared with the server's other Swift
service; blinkHub never installs, upgrades or switches it. The repository's `.swift-version` names the version and
must match the toolchain that service uses (6.4.2 as of 2026-12-01); `deploy.sh` refuses to build when swiftly does
not have it. Builds use `swift build -c release --static-swift-stdlib`, so the binary carries
the Swift runtime and needs nothing from a home directory at run time; `deploy.sh` refuses a binary that links a
`libswift*` library or anything under `/home`.

## One-time setup checklist

1. Service user: `sudo useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin blinkhub`
2. Layout:
   ```bash
   sudo install -d -o "$USER" -g "$USER" -m 755 /opt/blinkHub /opt/blinkHub/releases
   git init --bare --initial-branch=main /opt/blinkHub/repo.git
   git clone /opt/blinkHub/repo.git /opt/blinkHub/src      # empty until the first push
   ```
3. Environment files `/etc/blinkhub/prod.env` and `test.env` (`root:root`, `0600`, directory `0750`), from
   `.env.example`. `BLINKHUB_PORT` and `BLINKHUB_PUBLIC_BASE_URL` come from the instance drop-ins.
4. systemd: install the unit and both drop-ins, then
   ```bash
   sudo systemctl daemon-reload
   sudo systemd-analyze verify blinkhub@test.service    # before the first release it only reports the missing binary
   sudo systemctl enable blinkhub@test blinkhub@prod
   ```
   Until a release exists, `ConditionFileIsExecutable` skips the unit (no crash loop at boot).
5. Apache and certificate (DNS for `hub.blink.aero` must already point at the server):
   ```bash
   sudo install -d /var/www/empty
   sudo a2enmod brotli                                   # no global filter: compression is set in the vhost only
   # install apache-hub-http.conf, then:
   sudo a2ensite <nn>-hub.blink.aero && sudo apache2ctl configtest && sudo systemctl reload apache2
   sudo certbot certonly --apache -d hub.blink.aero --key-type ecdsa --non-interactive \
        --deploy-hook "systemctl reload apache2"
   # install apache-hub.conf, then:
   sudo a2ensite <nn>-hub.blink.aero-ssl && sudo apache2ctl configtest && sudo systemctl reload apache2
   sudo certbot renew --dry-run --cert-name hub.blink.aero
   ```
   `upgrade=websocket` is handled by `mod_proxy_http` (Apache 2.4.47 and later); `mod_proxy_wstunnel` is not needed.
6. On the Mac: `git remote add rbx rbx:/opt/blinkHub/repo.git && git push rbx main`.

## Deploying

```bash
# on the Mac
git push rbx main            # or a tag: git push rbx v1.2.3
# on the server
/opt/blinkHub/src/deploy/deploy.sh test main     # build, test, new release, switch test, check /health
/opt/blinkHub/src/deploy/deploy.sh promote       # prod runs the release test runs, check /health
/opt/blinkHub/src/deploy/deploy.sh status
```

For the very first deploy `src` has no `deploy.sh` yet: run `git -C /opt/blinkHub/src pull` first.
A release whose `/health` does not answer 200 within 30 s is switched back to the previous one. The last five
releases are kept (plus any an instance still runs). Migrations run in `ExecStartPre` and must stay compatible with
the previous release.

## APNs keys (push)

Push is off until an instance has a key and `APNS_ENABLED=true`. One `.p8` key (token-based, ES256) serves every
app of its team; a second team is one more key. The key never enters the repository, the database or an environment
file:

```bash
# 1. the key file, root only
sudo install -d -o root -g root -m 0700 /etc/blinkhub/apns
sudo install -o root -g root -m 0600 AuthKey_<KEYID>.p8 /etc/blinkhub/apns/<TEAMID>-<KEYID>.p8
# 2. the drop-in (from deploy/apns.conf.example), then reload
sudo install -m 0644 apns.conf /etc/systemd/system/blinkhub@test.service.d/apns.conf
sudo systemctl daemon-reload
# 3. the key row and the app that uses it
/opt/blinkHub/src/deploy/cli.sh test apns add-key --team-id <TEAMID> --key-id <KEYID>
/opt/blinkHub/src/deploy/cli.sh test apns app starlog --key <KEYID>       # topic defaults to the bundle id
sudo systemctl restart blinkhub@test
journalctl -u blinkhub@test | grep 'APNs keys loaded'                       # names key ids only
```

A device then registers its token with `PUT /v1/devices/{deviceID}`; `POST /v1/devices/{deviceID}/push-test` sends
one test alert. Rotation: replace the file (or add a key and point the app at it) and restart.

## Operator API (local tools)

Off unless switched on per instance. Apache proxies only `/v1/` and `/test/v1/`, so `/ops/v1` stays on the loopback
port; the application also refuses forwarded requests.

1. Add `OPS_API_ENABLED=true` to `/etc/blinkhub/<instance>.env` (keep a dated copy first), then
   `sudo systemctl restart blinkhub@<instance>`.
2. `deploy/cli.sh <instance> ops-token create --name <consumer> --scopes read,watch --note "<what uses it>"`: the
   token is printed once; hand it to the consumer's own credential store, never to a file in this repository.
3. Check: `curl -s -H @<file holding the Authorization line> http://127.0.0.1:<port>/ops/v1/status` answers `200`
   (never put the token on a command line); the same path through the public host name is not proxied.
4. Rotation: create a new token with the same `--name`, switch the consumer, then `ops-token revoke <old id>`.

## Rolling back by hand

```bash
ln -sfn /opt/blinkHub/releases/<older> /opt/blinkHub/.prod.new && mv -T /opt/blinkHub/.prod.new /opt/blinkHub/prod
sudo systemctl restart blinkhub@prod
```

## Backups

The server's nightly offsite job dumps every MariaDB database, so both instances are covered without a job of
their own. Only the app, device, token, watch-list, subscription and Telegram tables are irreplaceable; weather,
SIGMETs, advisories and NOTAMs are fetched again after a restore. Releases are rebuilt from git. To restore one
instance: stop it, load the chosen dump of its database into an empty database of the same name, then start the
release whose migrations match the dump (`deploy.sh status` names the running one).
