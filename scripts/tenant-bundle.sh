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
# copy labels the filesystem with the tenant's name (BNDLTEST) and adds one
# file; clear deletes setup bundles, the folders they were unzipped to and the
# files and index macOS writes beside them, removes the label, and nothing else.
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
