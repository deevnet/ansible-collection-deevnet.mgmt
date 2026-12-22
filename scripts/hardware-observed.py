#!/usr/bin/env python3
"""Hardware discovery: what each drive and board reports, for the Hardware Register.

playbooks/discover.yml reads every physical host's board (dmidecode, or the
device tree on a Pi) and every drive's SMART data (smartctl -j), and hands the
raw output here on stdin, as JSON: {"hosts": {name: {"status", "stdout"}}}.
This script turns it into the register's discovered data
(deevnet-docs data/hardware_observed.yaml, ADR-0056), and, with --pr, opens a
pull request against deevnet-docs when something that matters has changed.

    hardware-observed.py --date YYYY-MM-DD --site mobile --out OUT.yaml \
        --docs DEEVNET_DOCS_REPO [--pr]   < raw.json

Serial numbers. A drive's serial number is read only to name the drive: its ID
is "d-" + the first ten hex digits of HMAC-SHA256 over "model\\nserial", keyed
with HWID_KEY from the environment (the vault's vault_hardware_id_key). The
serial number itself is never written anywhere, and this script refuses to run
without the key rather than fall back to anything weaker.

What counts as a change worth a pull request (Hardware Lifecycle v2):
  - a drive that is new, missing, or moved to another host;
  - a drive that crosses into due on its own wear (Hardware Service Life,
    Signs of wear: an SSD at 90% of its rated endurance, a hard drive with any
    reallocated or pending sector);
  - the last values on main being more than 30 days old (a monthly refresh).
Otherwise it writes OUT.yaml and opens nothing.
"""
import argparse
import datetime
import hashlib
import hmac
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

OBSERVED_PATH = "data/hardware_observed.yaml"
REGISTER_PATH = "data/hardware_register.yaml"
BRANCH = "hardware-discovery"
# What firmware says when a field was never filled in.
PLACEHOLDERS = {"default string", "to be filled by o.e.m.", "not specified",
                "not applicable", "none", "unknown", "system product name", "0123456789"}
SSD_DUE_PERCENT = 90          # Hardware Service Life, Signs of wear
REFRESH_DAYS = 30

# SATA SSD attributes whose normalized value is the life left, by maker.
LIFE_LEFT_ATTRS = {
    177: "Wear_Leveling_Count",       # Samsung, SK hynix
    202: "Percent_Lifetime_Remain",   # Crucial, Micron
    169: "Remaining_Lifetime_Perc",   # some SK hynix, Toshiba
    231: "SSD_Life_Left",             # SandForce-based, Kingston
    233: "Media_Wearout_Indicator",   # Intel
}

HEADER = """\
# Written by hardware discovery (deevnet.mgmt playbooks/discover.yml, ADR-0056).
# Do not edit by hand: the next run rewrites it. The Hardware Register joins
# each drive here to its row in hardware_register.yaml by `drive:`.
#
# A drive's id is a keyed hash of its model and serial number. No serial number
# is ever written here.
"""


def drive_id(key, model, serial):
    mac = hmac.new(key, f"{model}\n{serial}".encode(), hashlib.sha256).hexdigest()
    return "d-" + mac[:10]


def sections(stdout):
    """Split a host's output into ("board", text) and ("disk /dev/x", text)."""
    out, name, buf = [], None, []
    for line in stdout.splitlines():
        if line.startswith("### "):
            if name:
                out.append((name, "\n".join(buf)))
            name, buf = line[4:].strip(), []
        else:
            buf.append(line)
    if name:
        out.append((name, "\n".join(buf)))
    return out


def parse_board(text):
    kv = dict(l.split("=", 1) for l in text.splitlines() if "=" in l)
    board = {k: v.strip() for k, v in kv.items()
             if k in ("vendor", "model", "board", "revision", "bios_date")
             and v.strip() and v.strip().lower() not in PLACEHOLDERS}
    return board


def attr(smart, num):
    for a in (smart.get("ata_smart_attributes") or {}).get("table", []):
        if a.get("id") == num:
            return a
    return None


def parse_disk(device, text, key):
    try:
        smart = json.loads(text)
    except json.JSONDecodeError:
        return None, f"{device}: smartctl gave no JSON"
    model = smart.get("model_name") or smart.get("scsi_model_name") or ""
    serial = smart.get("serial_number") or ""
    if not model:
        return None, f"{device}: no model reported"
    nvme = (smart.get("device") or {}).get("type") == "nvme" or "nvme_smart_health_information_log" in smart
    rotation = smart.get("rotation_rate")
    kind = "hdd" if (not nvme and isinstance(rotation, int) and rotation > 0) else "ssd"
    d = {
        "model": model,
        "kind": kind,
        "device": device,
        "hours": (smart.get("power_on_time") or {}).get("hours"),
    }
    if serial:
        d["id"] = drive_id(key, model, serial)
    else:
        d["id"] = None
        d["note"] = "Reports no serial number, so it cannot be recognised if it moves"

    if kind == "ssd":
        used = (smart.get("endurance_used") or {}).get("current_percent")
        if used is None and nvme:
            used = (smart.get("nvme_smart_health_information_log") or {}).get("percentage_used")
        if used is None:
            for num in LIFE_LEFT_ATTRS:
                a = attr(smart, num)
                if a and isinstance(a.get("value"), int) and 0 <= a["value"] <= 100:
                    used = 100 - a["value"]
                    break
        d["endurance_used"] = used
    else:
        for key_name, num in (("reallocated", 5), ("pending", 197), ("start_stop", 4)):
            a = attr(smart, num)
            d[key_name] = (a.get("raw") or {}).get("value") if a else None

    # Counters that cannot be trusted: an SSD reporting 0 hours has never
    # counted them (it has been powered on to answer this).
    if d["hours"] in (None, 0):
        d["trusted"] = False
        d["note"] = (d.get("note", "") + " " if d.get("note") else "") + \
            "Reports no power-on hours, so its counters cannot be trusted"
    else:
        d["trusted"] = True

    if not d["trusted"]:
        d["wear_due"] = False
        d.pop("endurance_used", None)
    elif kind == "ssd":
        d["wear_due"] = d["endurance_used"] is not None and d["endurance_used"] >= SSD_DUE_PERCENT
    else:
        d["wear_due"] = bool(d.get("reallocated")) or bool(d.get("pending"))
    return d, None


def observe(raw, key, date):
    drives, boards, problems, read, unread = {}, {}, [], set(), set()
    for host, h in sorted(raw["hosts"].items()):
        if h.get("status") != "ok":
            problems.append(f"{host}: {h.get('status')}")
            continue
        secs = sections(h.get("stdout", ""))
        # With no smartctl, none of the host's drives was read: it counts as a
        # host not read, so its drives are carried over rather than missing.
        if not any(name == "nosmart" for name, _ in secs):
            read.add(host)
        for name, text in secs:
            if name == "board":
                boards[host] = parse_board(text)
            elif name == "nosmart":
                problems.append(f"{host}: smartctl is not installed")
            elif name.startswith("disk "):
                d, err = parse_disk(name[5:], text, key)
                if err:
                    problems.append(f"{host}: {err}")
                    unread.add((host, name[5:]))
                    continue
                d["host"] = host
                d["read"] = date
                ident = d.pop("id") or f"{host}:{d['device']}"
                drives[ident] = d
    return {"drives": drives, "boards": boards}, problems, read, unread


def carry_over(observed, old, read, unread=frozenset()):
    """A host not read this run keeps what was last read from it, with its old
    date, so a host that is down never makes its drives look missing. So does a
    drive whose read failed this run on a host that answered (smartctl gave no
    model or no JSON): matched by the host and the device it was last read on,
    so a device that never reads, such as a USB stick, hides only itself."""
    if not old:
        return
    for i, d in (old.get("drives") or {}).items():
        if i in observed["drives"]:
            continue
        if d.get("host") not in read or (d.get("host"), d.get("device")) in unread:
            observed["drives"][i] = d
    for host, b in (old.get("boards") or {}).items():
        if host not in read and host not in observed["boards"]:
            observed["boards"][host] = b


def on_main(docs):
    """What data/hardware_observed.yaml says on deevnet-docs' main, or None."""
    git(docs, "fetch", "--quiet", "origin", "main")
    try:
        return yaml.safe_load(git(docs, "show", f"origin/main:{OBSERVED_PATH}", capture=True))
    except subprocess.CalledProcessError:
        return None


def dump(observed):
    body = yaml.safe_dump(observed, sort_keys=True, allow_unicode=True, width=100)
    return HEADER + "\n" + body


# ---------- comparing with what is on main ----------

def changes(old, new):
    """What matters: new, missing, moved, newly due on wear, or stale."""
    o, n = (old or {}).get("drives", {}), new["drives"]
    found = []
    for i in sorted(set(n) - set(o)):
        found.append(("new", i, f"new drive {i}: {n[i]['model']} in {n[i]['host']} ({n[i]['device']})"))
    for i in sorted(set(o) - set(n)):
        found.append(("missing", i, f"missing drive {i}: {o[i]['model']}, last in {o[i]['host']}"))
    for i in sorted(set(o) & set(n)):
        if o[i]["host"] != n[i]["host"]:
            found.append(("moved", i, f"moved drive {i}: {n[i]['model']}, {o[i]['host']} → {n[i]['host']}"))
        if n[i].get("wear_due") and not o[i].get("wear_due"):
            found.append(("due", i, f"due on wear {i}: {n[i]['model']} in {n[i]['host']}"))
    if not old:
        found.append(("first", None, "first hardware discovery"))
    else:
        reads = [d.get("read") for d in o.values() if d.get("read")]
        last = max(reads) if reads else None
        newest = max((d["read"] for d in n.values() if d.get("read")), default=None)
        if last and newest and (datetime.date.fromisoformat(newest)
                                - datetime.date.fromisoformat(last)).days > REFRESH_DAYS:
            found.append(("refresh", None, f"monthly refresh: the values on main are from {last}"))
    return found


def register_edits(text, new, found, site, date):
    """Propose rows for new drives and update `in:` for moved ones, as text,
    so the hand-written file keeps its comments and layout."""
    linked = set(re.findall(r"^\s+drive:\s*(d-[0-9a-f]+)\s*$", text, re.M))
    add = []
    for kind, i, _ in found:
        d = new["drives"].get(i) if i else None
        if kind == "new" and i and i.startswith("d-") and i not in linked:
            cls = "hdd" if d["kind"] == "hdd" else "ssd"
            add.append(
                f"  - id: {d['host']}-{d['device'].rsplit('/', 1)[-1]}\n"
                f"    site: {site}\n"
                f"    in: {d['host']}\n"
                f"    drive: {i}\n"
                f"    model: {json.dumps(d['model'])}\n"
                f"    class: {cls}\n"
                f"    role: Not yet recorded\n"
                f"    status: in service\n"
                f"    notes: \"Found by hardware discovery on {date}; its role and dates are to be recorded\"\n")
        if kind == "moved" and i in linked:
            # The unit block holding `drive: i`: change its `in:` line.
            pat = re.compile(r"(^  - id:.*?)(?=^  - id:|\Z)", re.M | re.S)
            def fix(m):
                block = m.group(1)
                if re.search(rf"^\s+drive:\s*{re.escape(i)}\s*$", block, re.M):
                    block = re.sub(r"^(\s+in:\s*).*$", rf"\g<1>{d['host']}", block, count=1, flags=re.M)
                return block
            text = pat.sub(fix, text)
    if add:
        if not text.endswith("\n"):
            text += "\n"
        text += "\n  # --- proposed by hardware discovery: fill in role and dates ---\n" + "".join(add)
    return text


def git(repo, *args, capture=False):
    r = subprocess.run(["git", "-C", repo, *args], check=True, text=True,
                       capture_output=capture)
    return r.stdout.strip() if capture else None


def open_pr(docs, old, new_text, problems, site, date):
    new = yaml.safe_load(new_text)
    found = changes(old, new)
    if not found:
        print("hardware: nothing that matters changed; no pull request")
        return
    tmp = tempfile.mkdtemp(prefix="hw-discovery-")
    wt = os.path.join(tmp, "docs")
    try:
        git(docs, "worktree", "add", "--quiet", "-B", BRANCH, wt, "origin/main")
        with open(os.path.join(wt, OBSERVED_PATH), "w") as f:
            f.write(new_text)
        reg = os.path.join(wt, REGISTER_PATH)
        with open(reg) as f:
            reg_text = f.read()
        edited = register_edits(reg_text, new, found, site, date)
        if edited != reg_text:
            with open(reg, "w") as f:
                f.write(edited)
        git(wt, "add", OBSERVED_PATH, REGISTER_PATH)
        lines = [f"- {msg}" for _, _, msg in found]
        body = ("Hardware discovery found a change that matters "
                "([Hardware Lifecycle](https://deevnet.github.io/deevnet-docs/docs/roadmap/infrastructure/substrate/hardware-lifecycle/) v2, ADR-0056):\n\n"
                + "\n".join(lines))
        if any(k == "new" for k, _, _ in found):
            body += "\n\nNew drives are proposed as rows at the end of the register: fill in their role and dates."
        if any(k == "missing" for k, _, _ in found):
            body += "\n\nA missing drive keeps its row: retire it, or say where it went."
        if problems:
            body += "\n\nNot read:\n\n" + "\n".join(f"- {p}" for p in problems)
        body += "\n\nNo serial numbers are written; drives are named by a keyed hash.\n"
        git(wt, "commit", "--quiet", "-m", f"Hardware discovery {date}\n\n" + "\n".join(lines))
        git(wt, "push", "--quiet", "--force", "origin", BRANCH)
        pr = subprocess.run(["gh", "pr", "list", "--head", BRANCH, "--state", "open",
                             "--json", "url", "-q", ".[0].url"],
                            cwd=wt, text=True, capture_output=True, check=True).stdout.strip()
        if pr:
            subprocess.run(["gh", "pr", "edit", pr, "--body", body], cwd=wt, check=True,
                           capture_output=True)
            print(f"hardware: updated the open pull request {pr}")
        else:
            url = subprocess.run(["gh", "pr", "create", "--head", BRANCH, "--base", "main",
                                  "--title", f"Hardware discovery {date}", "--body", body],
                                 cwd=wt, text=True, capture_output=True, check=True).stdout.strip()
            print(f"hardware: opened {url}")
    finally:
        subprocess.run(["git", "-C", docs, "worktree", "remove", "--force", wt],
                       capture_output=True)
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--date", required=True)
    ap.add_argument("--site", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--docs", required=True)
    ap.add_argument("--pr", action=argparse.BooleanOptionalAction, default=False)
    a = ap.parse_args()

    key = os.environ.get("HWID_KEY", "")
    if len(key) < 32:
        sys.exit("hardware: HWID_KEY is missing or too short (vault_hardware_id_key); refusing to name drives")
    raw = json.load(sys.stdin)
    observed, problems, read, unread = observe(raw, key.encode(), a.date)
    old = on_main(a.docs)
    carry_over(observed, old, read, unread)
    text = dump(observed)
    with open(a.out, "w") as f:
        f.write(text)
    os.chmod(a.out, 0o640)
    print(f"hardware: {len(observed['drives'])} drives, {len(observed['boards'])} boards → {a.out}")
    for p in problems:
        print(f"hardware: not read: {p}")
    if a.pr:
        open_pr(a.docs, old, text, problems, a.site, a.date)


if __name__ == "__main__":
    main()
