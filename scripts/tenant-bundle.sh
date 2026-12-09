#!/usr/bin/env bash
# Put a tenant's setup bundle on a removable card or stick, or clear one.
#
#   tenant-bundle.sh copy  NAME [DEV]
#   tenant-bundle.sh clear [DEV]
#
# The bundle is ~/NAME-setup-bundle.zip, written by `make admit`. The card or
# stick is one plugged into this machine: a removable disk with one FAT or
# exFAT filesystem. With one such disk plugged in, DEV can be left out;
# otherwise name it (sdb, or sdb1). Nothing is ever formatted or partitioned:
# copy labels the filesystem with the tenant's name (BNDLTEST), adds the zip,
# and keeps a tools/ folder beside it current (TOOLS=0 skips it): Terraform,
# the deevnet provider and its install scripts, for every platform, from the
# tenant downloads tree. Not the grafana provider: it is for dashboards as
# code, not a first apply, and the install scripts skip it when it is absent. clear deletes setup bundles, the
# folders they were unzipped to and the files and index macOS writes beside
# them, removes the label, and leaves tools/ for the next tenant.
set -euo pipefail

die() { echo "$*" >&2; exit 2; }

cmd="${1:-}"
case "$cmd" in
  copy)  name="${2:-}"; dev="${3:-}" ;;
  clear) name=""; dev="${2:-}" ;;
  *)     die "usage: $0 copy NAME [DEV] | clear [DEV]" ;;
esac

if [[ "$cmd" == copy ]]; then
  [[ "$name" =~ ^[a-z][a-z0-9]{0,7}$ ]] ||
    die "'$name' is not a tenant name: 1-8 lowercase letters or digits, starting with a letter"
  zip="$HOME/$name-setup-bundle.zip"
  [[ -r "$zip" ]] || die "no setup bundle at $zip: run make admit NAME=$name first"
fi

# The tools: the versions the tenant downloads serve, from the Builder's tree.
# The provider version is the one its install script installs; Terraform is
# the newest there. tools/ is laid out like the downloads site, so the install
# scripts read it with DEEVNET_DOWNLOADS=file://...
TREE="${DEEVNET_TENANT_TREE:-/srv/deevnet-http/tenant}"
tools=""
if [[ "$cmd" == copy && "${TOOLS:-1}" != 0 ]]; then
  [[ -r "$TREE/scripts/install-provider.sh" ]] ||
    die "no tenant downloads tree at $TREE; TOOLS=0 copies the bundle alone"
  # A script from before provider 0.13.1 fails without grafana beside it.
  grep -q 'skipped grafana' "$TREE/scripts/install-provider.sh" ||
    die "the staged install-provider.sh cannot skip grafana: stage provider 0.13.1 or later (make stage in terraform-provider-deevnet), or TOOLS=0"
  prov_v=$(sed -n 's/^VERSION="\${DEEVNET_PROVIDER_VERSION:-\(.*\)}"$/\1/p' "$TREE/scripts/install-provider.sh")
  tf_v=$(ls "$TREE/terraform" | sort -V | tail -1)
  for d in "provider/$prov_v" "terraform/$tf_v"; do
    [[ -n "${d##*/}" && -d "$TREE/$d" ]] || die "no $TREE/$d: the tools tree is incomplete"
  done
  tools="Terraform $tf_v, deevnet provider $prov_v"
fi

# Candidate filesystems: FAT or exFAT, on a disk that is removable or
# hot-plugged (a card reader or USB stick), and not over 256 GB, so a USB
# backup drive or a system disk is never one.
candidates() {
  lsblk -J -b -o PATH,PKNAME,TYPE,FSTYPE,LABEL,SIZE,RM,HOTPLUG,TRAN,MODEL,MOUNTPOINTS |
  python3 -c '
import json, sys
# With PKNAME asked for, lsblk lists every device flat: a partition finds its
# disk through PKNAME, and the disk is what is judged.
devs = json.load(sys.stdin)["blockdevices"]
byname = {d["path"].rsplit("/", 1)[-1]: d for d in devs}
def disk_of(d):
    while d.get("pkname") and d["pkname"] in byname:
        d = byname[d["pkname"]]
    return d
for d in devs:
    top = disk_of(d)
    if d["fstype"] not in ("vfat", "exfat"):
        continue
    if not (top["rm"] or top["hotplug"] or top["tran"] == "usb"):
        continue
    if int(top["size"] or 0) > 256 * 10**9:
        continue
    mounts = ",".join(m for m in (d.get("mountpoints") or []) if m)
    print("\t".join([d["path"], top["path"], d["fstype"], d["label"] or "-",
                     str(round(int(top["size"]) / 10**9, 1)) + " GB",
                     (top["model"] or "").strip() or "-", mounts or "-"]))
'
}

mapfile -t rows < <(candidates)
if [[ -n "$dev" ]]; then
  dev="/dev/${dev#/dev/}"
  mapfile -t rows < <(printf '%s\n' "${rows[@]}" | awk -F'\t' -v d="$dev" '$1 == d || $2 == d')
fi
case "${#rows[@]}" in
  0) die "no removable FAT or exFAT card or stick${dev:+ at $dev} (removable or USB, 256 GB at most)" ;;
  1) ;;
  *) echo "More than one card or stick fits; name one with DEV=:" >&2
     printf '  %s\n' "${rows[@]}" >&2
     exit 2 ;;
esac

IFS=$'\t' read -r part disk fstype label size model mounts <<<"${rows[0]}"
[[ "$mounts" == - ]] || die "$part is mounted at $mounts: unmount it first"

echo "Card or stick:  $part on $disk  ($model, $size, $fstype, label $label)"
if [[ "$cmd" == copy ]]; then
  echo "Label:          ${name^^}"
  echo "Copy:           $zip"
  echo "Tools:          ${tools:-none (TOOLS=0)}"
else
  echo "Delete:         every setup bundle on it, zipped or unzipped, and its label"
fi
if [[ -z "${YES:-}" ]]; then
  read -r -p "Go ahead? [y/N] " ok
  [[ "$ok" == [yY] ]] || die "nothing done"
fi

# The label is written while the filesystem is unmounted. FAT labels are
# upper case by convention, and a tenant name (8 characters at most) fits the
# 11 a FAT label allows.
setlabel() {
  case "$fstype" in
    vfat)  command -v fatlabel >/dev/null || die "fatlabel not found: install dosfstools"
           if [[ -n "$1" ]]; then sudo fatlabel "$part" "$1"; else sudo fatlabel -r "$part"; fi ;;
    exfat) command -v exfatlabel >/dev/null || die "exfatlabel not found: install exfatprogs"
           sudo exfatlabel "$part" "$1" ;;
  esac
}
if [[ "$cmd" == copy ]]; then setlabel "${name^^}"; else setlabel ""; fi

# tools/ on the card, made the same as a staging tree of the chosen versions:
# only what changed is written, older versions are removed, and every file is
# then checked against its SHA256SUMS on the card.
copy_tools() {
  local stage need have avail
  stage="$(mktemp -d)"
  mkdir -p "$stage/provider" "$stage/terraform"
  ln -s "$TREE/provider/$prov_v" "$stage/provider/$prov_v"
  ln -s "$TREE/terraform/$tf_v" "$stage/terraform/$tf_v"
  ln -s "$TREE/scripts" "$stage/scripts"
  tools_readme >"$stage/README.txt"
  need=$(du -sbL "$stage" | cut -f1)
  have=$(du -sb "$mnt/tools" 2>/dev/null | cut -f1 || echo 0)
  avail=$(df --output=avail -B1 "$mnt" | tail -1)
  if (( need > avail + ${have:-0} )); then
    rm -rf "$stage"
    die "tools need $((need / 1000000)) MB and the card has $(( (avail + ${have:-0}) / 1000000 )) MB: TOOLS=0 copies the bundle alone"
  fi
  echo "tools: $tools ($((need / 1000000)) MB) ..."
  rsync -rtL --modify-window=2 --delete "$stage/" "$mnt/tools/"
  rm -rf "$stage"
  sync
  ( cd "$mnt/tools/provider/$prov_v" && sha256sum --quiet -c SHA256SUMS ) &&
  ( cd "$mnt/tools/terraform/$tf_v" && sha256sum --quiet -c --ignore-missing ./*SHA256SUMS ) ||
    die "the tools on $part do not match their SHA256SUMS"
  echo "tools: current and checked"
}

tools_readme() {
  cat <<TOOLS
Deevnet tenant tools, for macOS, Linux and Windows, on Intel/AMD (amd64) or
ARM (arm64):

  $tools

Not secret: they are the same files the site's tenant downloads serve, so
nothing needs downloading.

Pick the files for your computer: Apple silicon Mac darwin_arm64, Intel Mac
darwin_amd64, Linux linux_amd64 or linux_arm64, Windows windows_amd64 or
windows_arm64.


TERRAFORM

Unzip terraform/$tf_v/terraform_${tf_v}_<yours>.zip and put the terraform
program it holds on your PATH (on macOS or Linux, for example, in
/usr/local/bin or ~/.local/bin). Its checksums are in terraform_${tf_v}_SHA256SUMS.


THE DEEVNET PROVIDER

The install script puts the deevnet provider where Terraform finds it, and
checks it against its SHA256SUMS. It says it skipped grafana: that provider is
only for dashboards as code, and terraform init fetches it if you use it.
From this tools folder:

  macOS or Linux:

    DEEVNET_DOWNLOADS="file://\$PWD" bash scripts/install-provider.sh

  Windows, in PowerShell:

    \$env:DEEVNET_DOWNLOADS = "file:///" + (\$PWD.Path -replace '\\\\','/')
    powershell -ExecutionPolicy Bypass -File scripts\\install-provider.ps1
TOOLS
}

mnt="$(mktemp -d)"
cleanup() {
  if mountpoint -q "$mnt"; then sudo umount "$mnt"; fi
  rmdir "$mnt"
}
trap cleanup EXIT
sudo mount -o "uid=$(id -u),gid=$(id -g),umask=077" "$part" "$mnt"

if [[ "$cmd" == copy ]]; then
  cp "$zip" "$mnt/"
  sync
  [[ "$(sha256sum <"$zip")" == "$(sha256sum <"$mnt/$(basename "$zip")")" ]] ||
    die "the copy on $part does not match $zip"
  if [[ -n "$tools" ]]; then
    copy_tools
  fi
  sudo umount "$mnt"
  echo "labelled $part ${name^^}, copied $(basename "$zip") to it, checked, and unmounted: it can come out"
  echo "Delete $zip once it is handed over."
else
  # A bundle unzipped on the card leaves a folder holding the tenant's
  # credentials; macOS leaves a ._ file beside each file it touched, and its
  # Spotlight index can hold the walkthrough's text. The macOS folders are
  # only the system's own working files, rebuilt when the card is next used.
  shopt -s nullglob dotglob
  # With dotglob, *-setup-bundle* also matches macOS's ._ files.
  bundles=("$mnt"/*-setup-bundle.zip "$mnt"/*-setup-bundle)
  for d in .Spotlight-V100 .fseventsd .TemporaryItems; do
    [[ -e "$mnt/$d" ]] && bundles+=("$mnt/$d")
  done
  if ((${#bundles[@]} == 0)); then
    echo "no setup bundle on $part"
  else
    rm -rf -- "${bundles[@]}"
    sync
    echo "deleted from $part: ${bundles[*]##*/}"
  fi
  sudo umount "$mnt"
  echo "$part label removed and unmounted: it can come out"
fi
