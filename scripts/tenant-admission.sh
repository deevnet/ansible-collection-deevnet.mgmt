#!/usr/bin/env bash
# Admit a tenant name, or revoke an admission that was never used.
#
#   tenant-admission.sh admit   NAME [MAC]
#   tenant-admission.sh unadmit NAME
#
# The operator token is read from the running API container on the
# provisioning VM, over SSH, into this process only: it is never printed and
# never written to disk. An admission's secrets go to ~/NAME-admission.txt
# (mode 0600), written for the person handing them over, not for a program,
# and into ~/NAME-setup-bundle.zip (mode 0600), for the tenant: the same
# details in setup-walkthrough.txt with the first steps, and the Deevnet Root
# CA. `make bundle-copy` puts it on a card or stick.
set -euo pipefail

. "$(dirname "$0")/lib/deevnet-api.sh"

cmd="${1:-}"; name="${2:-}"; mac="${3:-}"
[[ "$cmd" == admit || "$cmd" == unadmit ]] || die "usage: $0 admit NAME [MAC] | unadmit NAME"
check_name "$name"
[[ -z "$mac" || "$mac" =~ ^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$ ]] ||
  die "'$mac' is not a MAC address (AA-BB-CC-00-11-22)"
out="$HOME/$name-admission.txt"
bundle="$HOME/$name-setup-bundle.zip"
DOCS="${DEEVNET_DOCS:-https://deevnet.github.io/deevnet-docs}"
# The reference tenant, the bundle's starting point for infra/. A checkout
# beside this collection; its origin/main is what goes in.
TDEMO="${DEEVNET_TDEMO:-$(cd "$(dirname "$0")/../.." && pwd)/deevnet-tenant-tdemo}"

if [[ "$cmd" == admit ]]; then
  git -C "$TDEMO" fetch -q origin 2>/dev/null ||
    echo "note: could not fetch $TDEMO; the bundle takes its last fetched main" >&2
  git -C "$TDEMO" rev-parse -q --verify origin/main >/dev/null ||
    die "no reference tenant at $TDEMO (origin/main): the setup bundle starts from it"
fi

load_operator_token

if [[ "$cmd" == unadmit ]]; then
  code=$(api DELETE "/v1/admissions/$name" /dev/null)
  unset TOKEN
  case "$code" in
    2??) echo "revoked the admission for $name: its Wi-Fi key no longer works"
         rm -f "$out" "$bundle" ;;
    404) die "no pending admission for $name: never admitted, already spent, or already revoked" ;;
    *)   die "HTTP $code revoking the admission for $name" ;;
  esac
  exit 0
fi

# Admitting a name again issues a new Wi-Fi key and kills the one handed over
# before, so an existing file is a reason to stop and look.
if [[ -e "$out" && -z "${FORCE:-}" ]]; then
  die "$out already exists. Admitting $name again replaces the key handed over before;
rerun with FORCE=1 if that is what you want."
fi

body="{\"name\":\"$name\"${mac:+,\"mac\":\"$mac\"}}"
resp="$(mktemp)"; trap 'rm -f "$resp"' EXIT; chmod 600 "$resp"
code=$(api POST /v1/admissions "$resp" -H 'Content-Type: application/json' -d "$body")
unset TOKEN
if [[ "$code" != 201 ]]; then
  # An error body carries no secret.
  echo "HTTP $code admitting $name: $(cat "$resp")" >&2
  [[ "$code" == 409 ]] && echo "The name is already a tenant: it uses its own token, not a new admission." >&2
  exit 1
fi

fingerprint=$(openssl x509 -in "$CA" -noout -fingerprint -sha256 | cut -d= -f2)

umask 077
python3 - "$resp" "$out" "$API_URL" "$SITE_CA_URL" "$fingerprint" <<'EOF'
import json, sys
resp, out, api, ca_url, fingerprint = sys.argv[1:]
d = json.load(open(resp))
w = d.get("wifi") or {}
lines = [
    f"Deevnet tenant admission: {d['name']}",
    "",
    "SECRET: this holds a single-use enrollment token and a Wi-Fi password.",
    "Hand it over on a channel you would trust with a password, then delete it.",
    "",
    f"Enrollment token   {d['enrollment_token']}",
    f"  expires          {d['expires_at']}  (single use, bound to the name '{d['name']}')",
    f"API endpoint       {api}",
    f"Wi-Fi network      {w.get('ssid', '')}",
    f"Wi-Fi password     {w.get('psk', '')}",
]
if w.get("mac"):
    lines.append(f"  works only for   {w['mac']}")
lines += [
    f"Site root CA       {ca_url}",
    f"  SHA-256          {fingerprint}",
    "",
    "For the tenant:",
    f"  1. Join {w.get('ssid', 'the network')} with the password above.",
    "  2. Download the Deevnet Root CA (keep its name, deevnet-root-ca.pem) and",
    "     check its SHA-256 fingerprint matches the one above.",
    "  3. Set DEEVNET_API_ENDPOINT, DEEVNET_API_CACERT and DEEVNET_API_TOKEN (the",
    "     enrollment token), then terraform init, terraform plan, terraform apply.",
    "     The first apply spends the token and the Wi-Fi key becomes the tenant's own.",
]
with open(out, "w") as f:
    f.write("\n".join(lines) + "\n")
print(f"admitted {d['name']}: expires {d['expires_at']}, Wi-Fi {w.get('ssid', '')}"
      + (f" (bound to {w['mac']})" if w.get("mac") else ""))
EOF
echo "handover details: $out (mode 0600)"

# The setup bundle: one walkthrough holding the tenant's details and first
# steps, and the Root CA, so the first download on site is already verified.
ssid=$(sed -n 's/^Wi-Fi network *//p' "$out")
work="$(mktemp -d)"; trap 'rm -f "$resp"; rm -rf "$work"' EXIT
dir="$work/$name-setup-bundle"; mkdir "$dir"
cp "$CA" "$dir/deevnet-root-ca.pem"

# The tenant's project, laid out as the docs suggest (First Apply): infra/ is
# tdemo made theirs, as `make new NAME=` would, with the root beside it.
proj="$dir/$name"; mkdir -p "$proj/infra" "$proj/firmware" "$proj/app"
tdemo_ref=$(git -C "$TDEMO" rev-parse --short origin/main)
git -C "$TDEMO" archive origin/main | tar -x -C "$proj/infra" --exclude=.github
printf '# This tenant. `make new NAME=<name>` rewrites this file for a copy.\ntenant_name = "%s"\n' \
  "$name" >"$proj/infra/terraform.tfvars"
rm -f "$proj/infra/backend.tf"
cp "$CA" "$proj/infra/deevnet-root-ca.pem"
cat >"$proj/README.md" <<PROJ
# $name

Your project, with your device's firmware, the app it hands its heavier work
to, and your Deevnet tenant side by side in one folder, so a feature that
touches all three can be one commit and one pull request. It is a suggestion:
rename, rearrange or split it into several repositories as suits you. Nothing
depends on these names.

- \`firmware/\`: what runs on your device
- \`app/\`: the service your device talks to
- \`infra/\`: your tenant, in Terraform. It starts as a copy of Deevnet's
  reference tenant, tdemo (commit $tdemo_ref), already set to the name
  \`$name\`, with the Deevnet Root CA beside it. Its README walks through it,
  and setup-walkthrough.txt, beside this folder, has your first apply.

To make it a git repository, run \`git init\` here. \`infra/.gitignore\` keeps
your Terraform state and secrets out of it.

The full guide: $DOCS/docs/runbook/tenant/
PROJ
cat >"$proj/firmware/README.md" <<FW
# firmware

What runs on your device: a Pico W, an ESP32 or similar. Putting it on your
tenant's Wi-Fi and connecting it to the broker:

- $DOCS/docs/runbook/tenant/connect-a-device/
- $DOCS/docs/runbook/tenant/walkthrough-mqtt-device/
FW
cat >"$proj/app/README.md" <<APP
# app

The service your device hands its heavier work to. It runs on a workload your
tenant declares in \`infra/\`, and talks to your devices over MQTT:

- $DOCS/docs/runbook/tenant/deploy-your-app/
APP
{
cat <<WALK_HEAD
Welcome to Deevnet, $name.

This walkthrough gets your tenant running at the site: your details first,
then the steps. Beside it are deevnet-root-ca.pem, the Deevnet Root CA, which
every Deevnet service's TLS certificate chains to, and $name/, a starting point
for your project, with your tenant in $name/infra/. The full guide is at
$DOCS/docs/runbook/tenant/
and the steps below follow its Getting Started.


YOUR DETAILS

SECRET: the token and Wi-Fi password below are yours alone. Keep this file to
yourself, and delete it once your first apply has run (step 6).

WALK_HEAD
# The handover's details, from the token to the root's fingerprint.
sed -n '/^Enrollment token/,/^  SHA-256/p' "$out"
cat <<WALK_STEPS


STEPS

1. Check the Root CA. Its SHA-256 fingerprint must be the one above, and the
   one in the docs:

     openssl x509 -in deevnet-root-ca.pem -noout -fingerprint -sha256

2. Join the ${ssid:-tenant dev} Wi-Fi with the password above.

3. Install Terraform and the Deevnet provider
   ($DOCS/docs/runbook/tenant/getting-started/before-you-start/).

   If your card or stick has a tools/ folder beside the zip, everything is
   there, for macOS, Linux and Windows: follow tools/README.txt, with nothing
   to download.

   Otherwise, download them on site, with no -k, because you already hold
   the root:

     curl -fsSL --cacert deevnet-root-ca.pem -O $DOWNLOADS/scripts/install-provider.sh
     bash install-provider.sh

   (Windows: install-provider.ps1, run with powershell -ExecutionPolicy Bypass -File.)

4. Copy the $name folder to wherever you keep your code, and make your first
   apply from $name/infra/, which already holds deevnet-root-ca.pem
   ($DOCS/docs/runbook/tenant/getting-started/first-apply/):

     export DEEVNET_API_ENDPOINT=$API_URL
     export DEEVNET_API_CACERT=\$PWD/deevnet-root-ca.pem
     export DEEVNET_API_TOKEN=<the enrollment token above>
     terraform init
     terraform plan
     terraform apply

   On Windows, set the same three in PowerShell as \$env:DEEVNET_API_ENDPOINT
   and so on; the guide shows them.

   The first apply spends the token, which works once, and only for the name
   '$name', and the Wi-Fi key becomes your tenant's own.

5. Decide where your Terraform state lives. The first apply always leaves it
   on your computer, in terraform.tfstate: the state store's credentials
   belong to your tenant, so they exist only once it does. Either:

   - keep it yourself. It holds every credential your tenant was issued,
     often the only copy, so never commit it and keep a backup; or
   - move it into the Deevnet state store, a private place only your
     tenant's credentials reach
     ($DOCS/docs/runbook/tenant/services/state-store/).

   Once your tenant matters to you, the state store is the safer choice.
   You can move into it at any time.

6. Delete this file from the card or stick, and any copy of it, once you
   have applied. Your Wi-Fi password lives on in your Terraform state.
WALK_STEPS
} >"$dir/setup-walkthrough.txt"
rm -f "$bundle"
(cd "$work" && zip -q -r "$bundle" "$name-setup-bundle")
echo "setup bundle:     $bundle (mode 0600); make bundle-copy NAME=$name puts it on a card or stick"
