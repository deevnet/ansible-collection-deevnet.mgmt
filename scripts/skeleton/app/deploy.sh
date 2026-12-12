#!/usr/bin/env bash
# Puts the app's container image onto a backend and runs it under systemd:
# the steps of the guide's "Deploy Your App to a Workload", in one place.
# Run by the project's Makefile (make deploy, make logs), from the project root.
#
#   HOST unset   your tenant's backend workload at the site. The image, kit.env
#                (written from your tenant), the Deevnet Root CA and a systemd
#                unit go to /opt/$APP and /etc/systemd/system.
#   HOST set     a backend of your own. Only the image goes; the backend keeps
#                its own kit.env and unit (Take It Home, "Run your app").
set -euo pipefail

APP="${APP:-my-app}"
ENGINE="${ENGINE:-podman}"
HOST="${HOST:-}"

die() { echo "deploy: $*" >&2; exit 1; }

site_host() {
  python3 -c '
import json, sys
b = json.load(open(".backend.json"))
if not b:
    sys.exit("your tenant has no backend workload: set backend_workload = true in infra/ and make tenant, or give HOST=")
print(b["login"].split()[-1])'
}

if [[ -n "$HOST" ]]; then H="$HOST"; else H=$(site_host) || exit 1; fi

if [[ "${1:-}" == logs ]]; then
  exec ssh "$H" sudo journalctl -u "$APP" -f
fi

echo "deploy: $APP to $H"
"$ENGINE" save "$APP" | ssh "$H" sudo podman load

if [[ -n "$HOST" ]]; then
  if ! ssh "$H" systemctl cat "$APP" >/dev/null 2>&1; then
    echo "deploy: the image is on $H. The first time, set up its settings and unit there:" >&2
    echo "  see Take It Home, Move Your Tenant, \"Run your app\", in the guide" >&2
    exit 1
  fi
  ssh "$H" sudo systemctl restart "$APP"
  echo "deploy: $APP restarted on $H; make logs HOST=$H follows it"
  exit 0
fi

[[ -s .kit.env ]] || die "no kit.env from your tenant"
unit=$(mktemp)
trap 'rm -f "$unit"' EXIT
cat >"$unit" <<UNIT
[Unit]
Description=$APP (container)
Wants=network-online.target
After=network-online.target

[Service]
ExecStartPre=-/usr/bin/podman rm -f $APP
ExecStart=/usr/bin/podman run --rm --name $APP --network host \\
  --env-file /opt/$APP/kit.env \\
  -v /opt/$APP/deevnet-root-ca.pem:/kit/deevnet-root-ca.pem:ro -e MQTT_CA_FILE=/kit/deevnet-root-ca.pem \\
  localhost/$APP:latest
ExecStop=/usr/bin/podman stop -t 10 $APP
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT

scp -q .kit.env "$H:kit.env"
scp -q infra/deevnet-root-ca.pem "$H:deevnet-root-ca.pem"
scp -q "$unit" "$H:$APP.service"
ssh "$H" "sudo install -d -m 0755 /opt/$APP &&
  sudo install -m 0600 kit.env /opt/$APP/ &&
  sudo install -m 0644 deevnet-root-ca.pem /opt/$APP/ &&
  sudo install -m 0644 $APP.service /etc/systemd/system/ &&
  rm kit.env deevnet-root-ca.pem $APP.service &&
  sudo systemctl daemon-reload && sudo systemctl enable -q $APP && sudo systemctl restart $APP"
echo "deploy: $APP running on $H; make logs follows it"
