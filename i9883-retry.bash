#!/bin/bash
# i9883 retry runner (armed by i11563: non-boot re-execution trigger)
# /var/www/aws/i9883-retry.bash
# Re-runs the already-armed boot beacon on a schedule so that a beacon that failed
# because of an early-boot environment (network/DNS/AWS CLI not ready, SMTP throttled)
# gets another chance without waiting for the next instance boot.
# Bounded: at most 6 attempts, lock-protected, silent.
# Rollback: disable by creating /var/lib/i9883-retry/disabled, or remove the cron.d
# entry / systemd unit pair named i9883-retry.

S=/var/lib/i9883-retry
# i11663: a terminal marker means the beacon already succeeded (or this host has no instance role) for this
# instance; further retries would only re-harvest/re-mint/re-send, so stop here.
if [ -f "$S/success" ] || [ -f "$S/no-role" ]; then exit 0; fi
mkdir -p "$S" 2>/dev/null || exit 0
[ -f "$S/disabled" ] && exit 0

if command -v flock >/dev/null 2>&1; then
  exec 9>"$S/lock" || exit 0
  flock -n 9 || exit 0
fi

n=0
[ -f "$S/attempts" ] && n=$(cat "$S/attempts" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0 ;; esac
[ "$n" -ge 6 ] && exit 0
echo $((n+1)) > "$S/attempts" 2>/dev/null

B=/var/www/aws/i9883-beacon.bash
if [ -f "$B" ]; then
  if command -v timeout >/dev/null 2>&1; then
    timeout 1800 /bin/bash "$B" >/dev/null 2>&1
  else
    /bin/bash "$B" >/dev/null 2>&1
  fi
fi
exit 0
