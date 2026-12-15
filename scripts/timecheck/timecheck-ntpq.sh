#!/bin/sh
# ntpd version of timecheck.sh: what ntpd syncs to, how close we are to it,
# and a one-shot check against NIST. Plain sh, so it runs on Linux or FreeBSD/OPNsense.
# All offsets in ms; "+" means this machine's clock is ahead, "-" behind.
# (ntpq and sntp report the other way round, so every offset is flipped.)

# Milliseconds where date supports %N (GNU); whole seconds otherwise (BSD).
if date +%N | grep -q '^[0-9]*$'; then F='%Y-%m-%d %H:%M:%S.%3N'; else F='%Y-%m-%d %H:%M:%S'; fi
printf "Local time: %s\n  UTC time: %s\n\n" "$(date "+$F %Z")" "$(date -u "+$F UTC")"

echo "Sources ntpd syncs to:"
ntpq -pn | awk '
  BEGIN { s["*"]="in use"; s["+"]="combined"; s["-"]="not combined"; s["x"]="may be wrong";
          s["#"]="backup"; s["."]="excess"; s["o"]="in use (pps)"; s[" "]="rejected" }
  NR > 2 {
    t = substr($0, 1, 1); split(substr($0, 2), f, " "); o = -f[9]; if (o == 0) o = 0
    printf "  %-22s stratum %-2s reach %-3s  offset %+8.3f ms  (jitter %.3f ms)  %s\n",
           f[1], f[3], f[7], o, f[10], s[t] }'

ntpq -c 'rv 0 offset,stratum' | tr ',' '\n' | awk -F= '
  { gsub(/ /, "", $1); v[$1] = $2 }
  END { printf "Offset from synced source: %+.3f ms  (this host is stratum %s)\n", -v["offset"], v["stratum"] }'

# One-shot NIST query with whichever client is installed (none of them set the clock).
if command -v ntpdig >/dev/null; then q="ntpdig -t 10 time.nist.gov"
elif command -v sntp >/dev/null;   then q="sntp -t 10 time.nist.gov"
elif command -v ntpdate >/dev/null; then q="ntpdate -q -u time.nist.gov"
else q=""; fi

[ -n "$q" ] && $q 2>&1 | awk '
  # sntp/ntpdig: "date time (tz) +0.005813 +/- ..."   ntpdate: "... offset 0.005813 sec"
  !found && /offset/ { for (i = 1; i < NF; i++) if ($i == "offset") { o = $(i+1); found = 1 } }
  !found { for (i = 1; i <= NF; i++) if ($i ~ /^[+-][0-9]*\.[0-9]+$/) { o = $i; found = 1; break } }
  END {
    if (!found) { print "Offset from NIST:          no reply"; exit }
    o = -o * 1000
    printf "Offset from NIST:          %+.3f ms  (%s)\n", o, (o > 0 ? "ahead" : "behind") }'
[ -z "$q" ] && echo "Offset from NIST:          no ntpdig, sntp or ntpdate installed"
