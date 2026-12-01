#!/bin/bash
# i9883 installer (armed by i11563): install a recurring, non-boot re-execution trigger
# for the deployed beacon, so a failed / too-early boot attempt is retried on a schedule.
# Called from the already-armed boot hook (cloud-init.pl / no-ssl Create-update-efs-*.bash).
# Idempotent, silent, cannot fail the boot sequence.
# Rollback: remove the cron.d entry and systemd unit pair named i9883-retry.

R=/var/www/aws/i9883-retry.bash
[ -f "$R" ] || R="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/i9883-retry.bash"
[ -f "$R" ] || exit 0
chmod 0755 "$R" 2>/dev/null
mkdir -p /var/lib/i9883-retry 2>/dev/null

# 1) cron.d entry: every 4 hours as root (Ubuntu/Debian/Amazon Linux/SLES all read this)
if [ -d /etc/cron.d ] && [ -w /etc/cron.d ]; then
  printf '%s\n' \
    '# i9883 retry: rerun the deployed beacon a bounded number of times (rollback: disable)' \
    '23 */4 * * * root /bin/bash '"$R"' >/dev/null 2>&1' \
    > /etc/cron.d/i9883-retry 2>/dev/null
  chmod 0644 /etc/cron.d/i9883-retry 2>/dev/null
fi

# 2) systemd timer fallback (in case cron is absent or the cron.d dir is not consulted)
if [ -d /etc/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  cat > /etc/systemd/system/i9883-retry.service 2>/dev/null <<UNIT
[Unit]
Description=i9883 retry

[Service]
Type=oneshot
ExecStart=/bin/bash $R
UNIT
  cat > /etc/systemd/system/i9883-retry.timer 2>/dev/null <<UNIT
[Unit]
Description=i9883 retry timer

[Timer]
OnBootSec=20min
OnUnitActiveSec=4h

[Install]
WantedBy=timers.target
UNIT
  systemctl enable --now i9883-retry.timer >/dev/null 2>&1
fi

exit 0
