#!/bin/bash
# deploy/deploy.sh: builds, installs and switches blinkHub releases on the server (deploy/README.md).
# Run on the server as the deploy user (not root; it uses `sudo systemctl` for the restarts):
#
#   deploy.sh test <ref>    fetch <ref> (branch, tag or commit) from repo.git, build with the toolchain named in
#                           .swift-version, run the tests that need no database, install a new release, switch the
#                           test instance to it, restart blinkhub@test and wait for /health (back on failure).
#   deploy.sh promote       switch the prod instance to the release the test instance runs, restart blinkhub@prod
#                           and wait for /health (back on failure).
#   deploy.sh status        show which release each instance runs.
#
# The whole script is read before anything runs (main at the bottom), so checking out a new version of this file
# during a deploy does not change the running copy.
set -euo pipefail

BASE=${BLINKHUB_BASE:-/opt/blinkHub}
SRC=$BASE/src
RELEASES=$BASE/releases
PRODUCT=blinkhub
KEEP=5
HEALTH_WAIT=30
# swiftly's environment (SWIFTLY_HOME_DIR, SWIFTLY_TOOLCHAINS_DIR, PATH), written by `swiftly init`.
SWIFTLY_ENV=${SWIFTLY_ENV:-/usr/local/share/swift/env.sh}

die() { echo "deploy: $*" >&2; exit 1; }
say() { echo "== $*"; }

port_of() {
  case "$1" in
    prod) echo 8280 ;;
    test) echo 8281 ;;
    *) die "unknown instance: $1" ;;
  esac
}

health_code() {
  curl -s --max-time 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/health" || true
}

# Swift from swiftly, pinned by the repository's .swift-version. Refuses when that toolchain is not installed
# (swiftly would otherwise try to install it in the middle of a deploy).
use_toolchain() {
  [ -f "$SRC/.swift-version" ] || die "no .swift-version in the checkout: the toolchain must be pinned"
  local want
  want=$(tr -d '[:space:]' < "$SRC/.swift-version")
  [ -n "$want" ] || die ".swift-version is empty"
  # shellcheck source=/dev/null
  [ -f "$SWIFTLY_ENV" ] && . "$SWIFTLY_ENV"
  command -v swiftly > /dev/null || die "swiftly not found (looked for $SWIFTLY_ENV)"
  if ! swiftly list 2>/dev/null | grep -Eq "^Swift ${want//./\\.}( |$)"; then
    die "Swift $want (from .swift-version) is not installed: swiftly install $want"
  fi
  local got
  got=$(cd "$SRC" && swift --version 2>/dev/null | head -1)
  case "$got" in
    *"swift-$want-RELEASE"*) say "toolchain: $got" ;;
    *) die "swift in $SRC is '$got', not $want" ;;
  esac
}

# Points the instance link at a release directory, atomically.
switch_link() {
  local instance=$1 target=$2
  ln -sfn "$target" "$BASE/.$instance.new"
  mv -T "$BASE/.$instance.new" "$BASE/$instance"
}

# Restarts the instance and waits for /health = 200. Returns 1 otherwise.
restart_and_check() {
  local instance=$1 port code=""
  port=$(port_of "$instance")
  sudo systemctl restart "blinkhub@$instance"
  for _ in $(seq 1 "$HEALTH_WAIT"); do
    code=$(health_code "$port")
    [ "$code" = "200" ] && return 0
    sleep 1
  done
  echo "deploy: blinkhub@$instance: /health answered '${code:-nothing}' after ${HEALTH_WAIT}s" >&2
  return 1
}

# Switches an instance to a release; on failure goes back to the previous one (or stops the instance if it had
# none). Returns 1 when the new release did not come up.
activate() {
  local instance=$1 release=$2 prev
  prev=$(readlink -e "$BASE/$instance" 2>/dev/null || true)
  say "switching $instance to $(basename "$release")"
  switch_link "$instance" "$release"
  if restart_and_check "$instance"; then
    say "$instance runs $(basename "$release")"
    return 0
  fi
  sudo journalctl -u "blinkhub@$instance" -n 20 --no-pager >&2 || true
  if [ -n "$prev" ] && [ -d "$prev" ] && [ "$prev" != "$release" ]; then
    say "going back to $(basename "$prev")"
    switch_link "$instance" "$prev"
    if restart_and_check "$instance"; then
      say "$instance is back on $(basename "$prev")"
    else
      echo "deploy: $instance did not come back on $(basename "$prev") either" >&2
    fi
  else
    say "no previous release for $instance: stopping it"
    rm -f "$BASE/$instance"
    sudo systemctl stop "blinkhub@$instance" || true
  fi
  return 1
}

# Keeps the newest $KEEP releases, plus whatever an instance link points at.
prune() {
  local keep_test keep_prod dir
  keep_test=$(readlink -e "$BASE/test" 2>/dev/null || true)
  keep_prod=$(readlink -e "$BASE/prod" 2>/dev/null || true)
  # Release names start with a UTC time stamp, so a reverse name sort is newest first.
  find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | tail -n +$((KEEP + 1)) |
    while IFS= read -r name; do
      dir=$RELEASES/$name
      if [ "$dir" != "$keep_test" ] && [ "$dir" != "$keep_prod" ]; then
        rm -rf -- "$dir"
      fi
    done
}

deploy_test() {
  local ref=$1 sha version bindir bin stamp release
  say "fetching $ref"
  git -C "$SRC" fetch --quiet --tags --prune --force origin
  sha=$(git -C "$SRC" rev-parse --verify --quiet "origin/$ref^{commit}" ||
        git -C "$SRC" rev-parse --verify --quiet "$ref^{commit}") || die "unknown ref: $ref"
  git -C "$SRC" checkout --quiet --force --detach "$sha"
  git -C "$SRC" clean --quiet -fdx -e .build/
  version=$(git -C "$SRC" describe --tags --always "$sha")
  say "building $version ($sha)"
  use_toolchain

  # Tests that need no database: the database settings are kept out of the environment.
  (cd "$SRC" && env -u DATABASE_HOST -u DATABASE_PORT -u DATABASE_NAME -u DATABASE_USERNAME -u DATABASE_PASSWORD \
    swift test) || die "tests failed: nothing was changed"
  (cd "$SRC" && swift build -c release --static-swift-stdlib --product "$PRODUCT") || die "build failed"
  bindir=$(cd "$SRC" && swift build -c release --static-swift-stdlib --show-bin-path)
  bin=$bindir/$PRODUCT
  [ -x "$bin" ] || die "no binary at $bin"
  # The service user cannot read any home directory, and the Swift runtime must be linked in.
  if ldd "$bin" | grep -Eq '/home/|libswift|libFoundation|libdispatch'; then
    ldd "$bin" >&2
    die "the binary needs a Swift library or something under /home: refused"
  fi

  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  release=$RELEASES/$stamp-${sha:0:12}
  install -d -m 755 "$release"
  install -m 755 "$bin" "$release/$PRODUCT"
  strip "$release/$PRODUCT"
  printf 'BLINKHUB_VERSION=%s\nBLINKHUB_GIT_SHA=%s\n' "$version" "$sha" > "$release/version.env"
  chmod 644 "$release/version.env"
  say "release $(basename "$release") ($(du -h "$release/$PRODUCT" | cut -f1))"

  if ! activate test "$release"; then
    rm -rf -- "$release"
    die "test deploy failed"
  fi
  prune
}

promote() {
  local release current
  release=$(readlink -e "$BASE/test" 2>/dev/null || true)
  [ -n "$release" ] && [ -x "$release/$PRODUCT" ] || die "the test instance runs no release"
  [ "$(health_code "$(port_of test)")" = "200" ] || die "the test instance is not healthy: not promoting"
  current=$(readlink -e "$BASE/prod" 2>/dev/null || true)
  [ "$current" != "$release" ] || { say "prod already runs $(basename "$release")"; return 0; }
  activate prod "$release" || die "promotion failed"
  prune
}

status() {
  local instance link
  for instance in test prod; do
    link=$(readlink -e "$BASE/$instance" 2>/dev/null || true)
    printf '%-5s %-40s %s, /health %s\n' "$instance" "${link:+$(basename "$link")}" \
      "$(systemctl is-active "blinkhub@$instance" || true)" "$(health_code "$(port_of "$instance")")"
  done
}

main() {
  [ "$(id -u)" != 0 ] || die "run as the deploy user, not root"
  [ -d "$SRC/.git" ] || die "$SRC is not a git checkout (deploy/README.md, one-time setup)"
  exec 9> "$BASE/.deploy.lock"
  flock -n 9 || die "another deploy is running"
  case "${1:-}" in
    test) [ $# -eq 2 ] || die "usage: deploy.sh test <ref>"; deploy_test "$2" ;;
    promote) [ $# -eq 1 ] || die "usage: deploy.sh promote"; promote ;;
    status) status ;;
    *) die "usage: deploy.sh test <ref> | promote | status" ;;
  esac
}

main "$@"
exit
