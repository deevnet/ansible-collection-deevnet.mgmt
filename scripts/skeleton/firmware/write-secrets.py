"""Writes a device's settings from your tenant, for `make flash`.

Reads `terraform output -json flash` on stdin and writes, into the firmware
folder, secrets.py (the device's Wi-Fi and broker login; secret, gitignored)
and deevnet-root-ca.der (the Deevnet Root CA, in the DER form MicroPython reads).

    python3 write-secrets.py <tenant> <device> <root-ca.pem> <firmware-dir>
"""
import json
import os
import ssl
import sys

tenant, device, ca_pem, out = sys.argv[1:5]
flash = json.load(sys.stdin)
accounts = flash["mqtt"]
if device not in accounts:
    sys.exit(f"no device {device!r} in your tenant; it has: {', '.join(sorted(accounts))}."
             " Pick one with DEVICE=, or add yours to devices in infra/ and make tenant.")

account = accounts[device]
lines = [
    "# Written by `make flash` from your tenant. Secret: keep it out of git.",
    f"TENANT = {tenant!r}",
    f"DEVICE = {device!r}",
    f"SSID = {flash['wifi']['ssid']!r}",
    f"PSK = {flash['wifi']['psk']!r}",
    f"USER = {account['user']!r}",
    f"PASS = {account['pass']!r}",
    "BROKER = 'mqtt.mobile.deevnet.net'",
]
path = os.path.join(out, "secrets.py")
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write("\n".join(lines) + "\n")

with open(ca_pem) as f:
    der = ssl.PEM_cert_to_DER_cert(f.read())
with open(os.path.join(out, "deevnet-root-ca.der"), "wb") as f:
    f.write(der)

print(f"firmware: secrets.py for {device} on {flash['wifi']['ssid']}, and deevnet-root-ca.der")
