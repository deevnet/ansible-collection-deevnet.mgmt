# timecheck

Stand-alone scripts that show a host's time sync at a glance: the current local
and UTC time, the NTP sources it syncs to, its offset from them, and a one-shot
offset check against NIST (`time.nist.gov`). Every offset is in milliseconds,
and `+` means the host's clock is ahead.

| Script | For | Needs |
|---|---|---|
| `timecheck.sh` | hosts running chrony (Fedora) | bash, `chronyc`, sudo for `chronyd -Q` |
| `timecheck-ntpq.sh` | hosts running ntpd (e.g. OPNsense) | POSIX sh, `ntpq`, one of `ntpdig`/`sntp`/`ntpdate` |

Neither script changes the clock.

**Status: not integrated.** No role or playbook uses these yet. `timecheck.sh`
has been run on a chrony host; `timecheck-ntpq.sh` has only been tested against
sample `ntpq`/`sntp` output, not a live ntpd.
