#!/bin/sh
# Installer for xiaomi-ax3000t-optimize
# Run on the Xiaomi AX3000T (RD03) router via SSH.
#
# Usage:
#   sh install.sh                    # Core only (IRQ split, RFS, sysctl, HQoS fix, cron watchdog) - zero downtime
#   sh install.sh --dnsmasq          # Core + dnsmasq cache/concurrency tuning - zero downtime
#   sh install.sh --all              # Core + --dnsmasq + 2.4GHz interference scan - zero downtime
#   sh install.sh --pppoe-mtu-1492   # Also test PPPoE MRU 1492 with 25s auto-rollback (5-15s WAN blip)
#   sh install.sh --force            # Skip hardware/mode guard checks

set -e

DO_DNSMASQ=0
DO_PPPOE=0
DO_WIFISCAN=0
FORCE=0
RAW_BASE="https://raw.githubusercontent.com/FaintGhost/xiaomi-ax3000t-optimize/main/scripts"

for arg in "$@"; do
  case "$arg" in
    --dnsmasq)        DO_DNSMASQ=1 ;;
    --pppoe-mtu-1492) DO_PPPOE=1 ;;
    --wifi-scan)      DO_WIFISCAN=1 ;;
    --all)            DO_DNSMASQ=1; DO_WIFISCAN=1 ;;
    --force)          FORCE=1 ;;
    -h|--help)
      sed -n '2,10p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

# 1. Pre-flight checks
HW=$(awk -F"'" '/option HARDWARE/{print $2}' /usr/share/xiaoqiang/xiaoqiang_version 2>/dev/null || echo "unknown")
NETMODE=$(uci -q get xiaoqiang.common.NETMODE 2>/dev/null || echo "unknown")
echo "[*] Detected hardware=$HW, netmode=$NETMODE"

if [ "$HW" != "RD03" ] && [ "$FORCE" -ne 1 ]; then
  echo "[!] Expected hardware RD03 (Xiaomi AX3000T), found '$HW'."
  echo "    Re-run with --force if you have verified MT7981B compatibility."
  exit 1
fi

if [ "$NETMODE" = "whc_re" ] && [ "$FORCE" -ne 1 ]; then
  echo "[!] This device is a Mesh satellite/leaf node (NETMODE=whc_re)."
  echo "    Mesh leaves do not run PPPoE/HWNAT/DHCP/dnsmasq; Wi-Fi channels sync from the main router."
  echo "    Usually no tuning is needed here. Pass --force to install anyway."
  exit 1
fi

if [ ! -d /data ] || [ ! -w /data ]; then
  echo "[!] Persistent /data directory is not writable. Aborting." >&2
  exit 1
fi

# 2. Backup /etc/config before any changes
TS=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo "backup")
BK="/data/backup-ax3000t-opt-$TS"
mkdir -p "$BK"
cp -a /etc/config "$BK/config"
echo "[+] Backed up /etc/config to $BK/config"

# 3. Install /data/router_opt.sh
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd || echo ".")
if [ -r "$SCRIPT_DIR/router_opt.sh" ]; then
  cp "$SCRIPT_DIR/router_opt.sh" /data/router_opt.sh
  echo "[+] Installed /data/router_opt.sh from local directory"
else
  echo "[*] Downloading router_opt.sh from GitHub..."
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$RAW_BASE/router_opt.sh" -o /data/router_opt.sh
  elif command -v wget >/dev/null 2>&1; then
    wget -qO /data/router_opt.sh "$RAW_BASE/router_opt.sh"
  else
    echo "[!] Neither local router_opt.sh nor curl/wget available." >&2
    exit 1
  fi
fi
chmod 755 /data/router_opt.sh

# 4. Hook into persistent UCI firewall include
uci set firewall.router_opt=include
uci set firewall.router_opt.type='script'
uci set firewall.router_opt.path='/data/router_opt.sh'
uci set firewall.router_opt.enabled='1'
uci set firewall.router_opt.reload='1'
uci commit firewall
echo "[+] Registered UCI firewall.router_opt include"

# 5. Add persistent cron watchdog (guards against S98miqos & hotplug smp.sh resets)
CRON_FILE="/etc/crontabs/root"
touch "$CRON_FILE"
if ! grep -q '/data/router_opt.sh check' "$CRON_FILE" 2>/dev/null; then
  echo '*/5 * * * * /data/router_opt.sh check' >> "$CRON_FILE"
  /etc/init.d/cron reload 2>/dev/null || true
  echo "[+] Added 5-minute self-healing watchdog to $CRON_FILE"
else
  echo "[=] Cron watchdog already present in $CRON_FILE"
fi

# 6. Apply runtime optimizations immediately
/data/router_opt.sh apply
echo "[+] Applied IRQ affinity, RFS, queues, sysctl, and HWNAT HQoS tuning"

# 7. Optional: dnsmasq tuning
if [ "$DO_DNSMASQ" -eq 1 ]; then
  uci set dhcp.@dnsmasq[0].cachesize='4096'
  uci set dhcp.@dnsmasq[0].dnsforwardmax='300'
  uci set dhcp.@dnsmasq[0].min_cache_ttl='60'
  uci set dhcp.@dnsmasq[0].allservers='0'
  uci commit dhcp
  /etc/init.d/dnsmasq reload 2>/dev/null || /etc/init.d/dnsmasq restart
  echo "[+] Applied dnsmasq tuning (cachesize=4096, dnsforwardmax=300, min_cache_ttl=60, allservers=0)"
fi

# 8. Optional: 2.4GHz neighbor scan
if [ "$DO_WIFISCAN" -eq 1 ]; then
  echo ""
  echo "=== 2.4GHz Channel Interference Score (pick cleanest of 1, 6, or 11 @ 20MHz in Web UI) ==="
  iwpriv wl1 get_site_survey 2>/dev/null | awk '
    NR > 2 && $2 ~ /^[0-9]+$/ {
      sig = 0
      for (i = 4; i <= NF; i++) {
        if ($i ~ /^[0-9]+$/ && $(i+1) ~ /^11/) { sig = $i + 0; break }
      }
      cnt[$2]++
      sum[$2] += sig
      if (sig > max[$2]) max[$2] = sig
    }
    END {
      for (c = 1; c <= 13; c++) {
        mark = (c == 1 || c == 6 || c == 11) ? " *" : ""
        printf "Ch %2d: APs=%2d  sum_sig=%4d  max_sig=%3d%%%s\n", c, cnt[c]+0, sum[c]+0, max[c]+0, mark
      }
    }'
fi

# 9. Optional: PPPoE MRU 1492 with automatic 25s self-rollback
if [ "$DO_PPPOE" -eq 1 ]; then
  WAN_PROTO=$(uci -q get network.wan.proto || echo "")
  if [ "$WAN_PROTO" != "pppoe" ]; then
    echo "[=] WAN proto is '$WAN_PROTO' (not pppoe); skipping --pppoe-mtu-1492"
  else
    OLD_MRU=$(uci -q get network.wan.mru || echo "1480")
    echo "[*] Testing PPPoE MRU=1492 (auto-rollback to $OLD_MRU if connectivity fails)..."
    trap '' HUP
    uci set network.wan.mru='1492'
    uci commit network
    ifup wan

    UP=0
    for i in $(seq 1 25); do
      if ip -4 addr show dev pppoe-wan 2>/dev/null | grep -q 'inet '; then
        UP=1
        break
      fi
      sleep 1
    done

    OK=0
    if [ "$UP" -eq 1 ]; then
      MTU=$(ip link show pppoe-wan 2>/dev/null | awk '/mtu/{for(k=1;k<=NF;k++) if($k=="mtu") print $(k+1)}')
      sleep 2
      if [ "$MTU" = "1492" ] && ping -c 2 -W 3 223.5.5.5 >/dev/null 2>&1 && ping -c 2 -W 3 -s 1464 223.5.5.5 >/dev/null 2>&1; then
        OK=1
        echo "[+] PPPoE MTU=1492 verified! (pppoe-wan up in ${i}s)"
      fi
    fi

    if [ "$OK" -ne 1 ]; then
      echo "[!] PPPoE 1492 test failed; rolling back to mru=$OLD_MRU..."
      uci set network.wan.mru="$OLD_MRU"
      uci commit network
      ifup wan
      for j in $(seq 1 25); do
        ip -4 addr show dev pppoe-wan 2>/dev/null | grep -q 'inet ' && break
        sleep 1
      done
      echo "[+] Rolled back to mru=$OLD_MRU"
    fi
    /data/router_opt.sh apply
  fi
fi

echo ""
echo "=== Current Status ==="
/data/router_opt.sh status
echo ""
echo "[Done] All selected optimizations installed. Backup saved at: $BK/config"
