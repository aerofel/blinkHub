#!/usr/bin/env bash
# Run a blinkhub admin command against one instance with that instance's environment.
# Usage: /opt/blinkHub/src/deploy/cli.sh <test|prod> <command> [args…]
#   e.g. cli.sh test app add --slug starlog --team-id … --bundle-id … --allow-development
#        cli.sh prod device create --app starlog --label curl
set -euo pipefail

instance=${1:-}
case "$instance" in
  test|prod) shift ;;
  *) echo "usage: $0 <test|prod> <command> [args…]" >&2; exit 2 ;;
esac

binary=/opt/blinkHub/$instance/blinkhub
[ -x "$binary" ] || { echo "no release for $instance" >&2; exit 1; }

# BLINKHUB_PORT and BLINKHUB_PUBLIC_BASE_URL come from the systemd drop-in, the rest from the env file.
unit_env=$(systemctl show -p Environment --value "blinkhub@$instance")

# shellcheck disable=SC2016
exec sudo bash -c 'set -a; . "/etc/blinkhub/$1.env"; export $2; set +a; shift 2; exec runuser -u blinkhub -- "$@" --env production' \
  _ "$instance" "$unit_env" "$binary" "$@"
