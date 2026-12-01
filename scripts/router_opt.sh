#!/bin/sh
# Xiaomi AX3000T (RD03 / MT7981B) Stock Firmware Persistent Network Optimizer
# Target path on router: /data/router_opt.sh
#
# Usage:
#   /data/router_opt.sh apply   # Apply all runtime optimizations immediately
#   /data/router_opt.sh fw      # Invoked by fw3 include (applies now + delayed re-apply after S98miqos)
#   /data/router_opt.sh check   # Fast idempotent watchdog for cron (exits silently if already tuned)
#   /data/router_opt.sh status  # Show live IRQ, softnet, RFS, HWNAT, PPPoE, and sysctl status

MODE="${1:-fw}"
CONF="/data/router_opt.conf"
SETTLED_MARK="/tmp/.router_opt_settled"

# Defaults (override in /data/router_opt.conf if needed)
RFS_SOCK_FLOW_ENTRIES=16384
RFS_FLOW_CNT=4096
NETDEV_MAX_BACKLOG=4096
NETDEV_BUDGET=600
PPPOE_TXQLEN=1000
DISABLE_SEND_REDIRECTS=1
DISABLE_HQOS_WHEN_MIQOS_OFF=1
BOOT_DELAY_SECONDS=65

[ -r "$CONF" ] && . "$CONF"

# Discover IRQs dynamically from /proc/interrupts (avoids hardcoding across ROM versions)
find_irqs() {
  awk -v pat="$1" '$0 ~ pat { gsub(/:/, "", $1); if ($1 ~ /^[0-9]+$/) print $1 }' /proc/interrupts 2>/dev/null
}

get_eth_irqs() {
  find_irqs '15100000\.ethernet'
}

get_wifi_irqs() {
  find_irqs '0000:00:00\.0|ccif_wo_isr'
}

apply_irq_affinity() {
  # Pin Wi-Fi / WED IRQs to CPU0 (mask 1) and Ethernet GMAC IRQs to CPU1 (mask 2).
  # Stock /usr/sbin/smp.sh writes mask 3 (CPU0+CPU1), which on ARM GICv3 routes 100% of IRQs to CPU0.
  for irq in $(get_wifi_irqs); do
    [ -w "/proc/irq/$irq/smp_affinity" ] && echo 1 > "/proc/irq/$irq/smp_affinity" 2>/dev/null || true
  done
  for irq in $(get_eth_irqs); do
    [ -w "/proc/irq/$irq/smp_affinity" ] && echo 2 > "/proc/irq/$irq/smp_affinity" 2>/dev/null || true
  done
}

apply_rfs_and_queues() {
  sysctl -w "net.core.rps_sock_flow_entries=$RFS_SOCK_FLOW_ENTRIES" >/dev/null 2>&1 || true
  sysctl -w "net.core.netdev_max_backlog=$NETDEV_MAX_BACKLOG" >/dev/null 2>&1 || true
  sysctl -w "net.core.netdev_budget=$NETDEV_BUDGET" >/dev/null 2>&1 || true

  for dev in eth0 wl0 wl1 wl5; do
    f="/sys/class/net/$dev/queues/rx-0/rps_flow_cnt"
    [ -w "$f" ] && echo "$RFS_FLOW_CNT" > "$f" 2>/dev/null || true
  done

  if [ -d /sys/class/net/pppoe-wan ]; then
    ip link set dev pppoe-wan txqueuelen "$PPPOE_TXQLEN" 2>/dev/null || true
  fi
}

apply_sysctl() {
  if [ "$DISABLE_SEND_REDIRECTS" = "1" ]; then
    sysctl -w net.ipv4.conf.all.send_redirects=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.default.send_redirects=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.br-lan.send_redirects=0 >/dev/null 2>&1 || true
  fi
  sysctl -w net.ipv4.tcp_slow_start_after_idle=0 >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_rmem="4096 131072 4194304" >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_wmem="4096 16384 4194304" >/dev/null 2>&1 || true
  sysctl -w vm.swappiness=0 >/dev/null 2>&1 || true
}

apply_hnat_hqos() {
  # Keep MTK HWNAT + IPv6 HWNAT + WED fully enabled.
  # Only disable HQoS MAC-QID mapping when MiQoS is disabled, preventing "hnat_dmac_map_qid full!!!" spam
  # on LANs with >16-32 devices.
  if [ "$DISABLE_HQOS_WHEN_MIQOS_OFF" = "1" ] && [ "$(uci -q get miqos.settings.enabled)" = "0" ]; then
    [ -w /proc/sys/net/hwqos/enable ] && echo 0 > /proc/sys/net/hwqos/enable 2>/dev/null || true
    [ -w /sys/kernel/debug/hnat/qos_toggle ] && echo 0 > /sys/kernel/debug/hnat/qos_toggle 2>/dev/null || true
  fi
}

apply_all() {
  apply_irq_affinity
  apply_rfs_and_queues
  apply_sysctl
  apply_hnat_hqos

  UP_S=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
  [ "${UP_S:-0}" -ge 90 ] && touch "$SETTLED_MARK"
}

check_and_heal() {
  NEED=0

  for irq in $(get_eth_irqs); do
    if [ -r "/proc/irq/$irq/smp_affinity" ] && [ "$(cat "/proc/irq/$irq/smp_affinity" 2>/dev/null)" != "2" ]; then
      NEED=1
      break
    fi
  done

  if [ "$NEED" -eq 0 ] && [ -r /sys/class/net/eth0/queues/rx-0/rps_flow_cnt ]; then
    [ "$(cat /sys/class/net/eth0/queues/rx-0/rps_flow_cnt 2>/dev/null)" != "$RFS_FLOW_CNT" ] && NEED=1
  fi

  if [ "$NEED" -eq 0 ] && [ "$DISABLE_SEND_REDIRECTS" = "1" ]; then
    [ "$(sysctl -n net.ipv4.conf.br-lan.send_redirects 2>/dev/null)" != "0" ] && NEED=1
  fi

  if [ "$NEED" -eq 0 ] && [ -r /sys/class/net/pppoe-wan/tx_queue_len ]; then
    [ "$(cat /sys/class/net/pppoe-wan/tx_queue_len 2>/dev/null)" != "$PPPOE_TXQLEN" ] && NEED=1
  fi

  [ ! -f "$SETTLED_MARK" ] && NEED=1

  [ "$NEED" -eq 1 ] && apply_all
}

show_status() {
  echo "=== IRQ Affinity & Counters ==="
  for irq in $(get_wifi_irqs) $(get_eth_irqs); do
    aff=$(cat "/proc/irq/$irq/smp_affinity" 2>/dev/null)
    line=$(awk -v id="$irq:" '$1 == id { print }' /proc/interrupts)
    printf "mask=%-2s | %s\n" "${aff:-?}" "$line"
  done

  echo ""
  echo "=== RFS & Queues ==="
  sysctl net.core.rps_sock_flow_entries net.core.netdev_max_backlog net.core.netdev_budget 2>/dev/null
  for dev in eth0 wl0 wl1 wl5; do
    f="/sys/class/net/$dev/queues/rx-0/rps_flow_cnt"
    [ -r "$f" ] && printf "%s rps_flow_cnt=%s\n" "$dev" "$(cat "$f")"
  done
  if [ -d /sys/class/net/pppoe-wan ]; then
    ip link show pppoe-wan | head -n 2
  fi

  echo ""
  echo "=== Softnet Stat (col1=processed, col2=dropped, col3=time_squeeze) ==="
  cat /proc/net/softnet_stat

  echo ""
  echo "=== HWNAT & Sysctl ==="
  if [ -r /sys/kernel/debug/hnat/hook_toggle ]; then
    printf "hnat hook_toggle=%s\n" "$(cat /sys/kernel/debug/hnat/hook_toggle)"
    printf "hnat_entry_lines=%s\n" "$(wc -l < /sys/kernel/debug/hnat/hnat_entry 2>/dev/null)"
  fi
  sysctl net.ipv4.conf.br-lan.send_redirects net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_fastopen net.ipv4.tcp_rmem vm.swappiness 2>/dev/null
  printf "settled_marker=%s\n" "$([ -f "$SETTLED_MARK" ] && echo present || echo absent)"
}

case "$MODE" in
  check)
    check_and_heal
    ;;
  apply)
    apply_all
    ;;
  status)
    show_status
    ;;
  fw|*)
    apply_all
    # Re-apply after S98miqos and late boot hotplug events finish
    (sleep "$BOOT_DELAY_SECONDS"; /data/router_opt.sh apply) >/dev/null 2>&1 &
    ;;
esac

exit 0
