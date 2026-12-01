#!/bin/sh
# Uninstaller for xiaomi-ax3000t-optimize
# Removes persistent hooks, cron watchdog, and /data/router_opt.sh, and restores stock IRQ/HQoS behavior.

set -e

echo "[*] Removing UCI firewall.router_opt include..."
uci -q delete firewall.router_opt || true
uci commit firewall

echo "[*] Removing cron watchdog..."
CRON_FILE="/etc/crontabs/root"
if [ -f "$CRON_FILE" ]; then
  grep -v '/data/router_opt.sh' "$CRON_FILE" > "${CRON_FILE}.tmp" || true
  mv "${CRON_FILE}.tmp" "$CRON_FILE"
  /etc/init.d/cron reload 2>/dev/null || true
fi

echo "[*] Removing /data/router_opt.sh and runtime marker..."
rm -f /data/router_opt.sh /tmp/.router_opt_settled

echo "[*] Restoring stock IRQ affinity and HWNAT HQoS defaults..."
[ -x /usr/sbin/smp.sh ] && /usr/sbin/smp.sh 2>/dev/null || true
[ -x /sbin/mtkhqos ] && /sbin/mtkhqos disable 2>/dev/null || true

echo ""
echo "[Done] Runtime optimizations removed."
echo "Note: UCI changes to dnsmasq / PPPoE MRU (if applied) remain until reverted or restored from backup."
echo "Available backups under /data:"
ls -ld /data/backup-ax3000t-opt-* 2>/dev/null || echo "  (none found)"
