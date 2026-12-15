#!/usr/bin/env bash
# Show what chrony syncs to, how close we are to it, and a one-shot check against NIST.
# All offsets in ms; "+" means this machine's clock is ahead, "-" behind.

printf "Local time: %s\n  UTC time: %s\n\n" "$(date "+%Y-%m-%d %H:%M:%S.%3N %Z")" "$(date -u "+%Y-%m-%d %H:%M:%S.%3N UTC")"
echo "Sources chrony syncs to:"
chronyc -c sources | awk -F, '
  BEGIN { s["*"]="in use"; s["+"]="combined"; s["-"]="not combined"; s["?"]="unreachable"; s["x"]="may be wrong"; s["~"]="too variable" }
  { printf "  %-22s stratum %-2s reach %-3s  offset %+8.3f ms  (+/- %.1f ms)  %s\n",
           $3, $4, $6, $8*1000, $10*1000, s[$2] }'

# CSV field 5 is positive when the clock is slow, so flip it to "+ = ahead".
chronyc -c tracking | awk -F, '{ printf "Offset from synced source: %+.3f ms  (this host is stratum %s)\n", -$5*1000, $3 }'

# chronyd -Q prints negative when the clock is ahead, so flip that too.
sudo chronyd -Q -t 10 'server time.nist.gov iburst' 2>&1 | awk '
  /wrong by/ { o=-$(NF-2)*1000; printf "Offset from NIST:          %+.3f ms  (%s)\n", o, (o>0 ? "ahead" : "behind") ; found=1 }
  END { if (!found) print "Offset from NIST:          no reply" }'
