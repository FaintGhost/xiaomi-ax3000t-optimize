#!/bin/sh
# Read-only diagnostic script for Xiaomi AX3000T (RD03 / MT7981B) stock firmware.
# Safe to run anytime; makes zero configuration changes and masks sensitive fields.

echo "=========================================="
echo " Xiaomi AX3000T Read-Only Network Audit"
echo "=========================================="

echo ""
echo "=== 1. Hardware & Firmware ==="
uname -a
uci -q get xiaoqiang.common.NETMODE 2>/dev/null | awk '{print "NETMODE=" $0}'
grep -E "option (ROM|HARDWARE|CHANNEL|LINUX)" /usr/share/xiaoqiang/xiaoqiang_version 2>/dev/null || true
uptime
free | head -n 3

echo ""
echo "=== 2. 5-Second IRQ & Softnet Delta ==="
S1=$(cat /proc/net/softnet_stat)
I1=$(grep -E '0000:00:00\.0|15100000\.ethernet|ccif_wo_isr' /proc/interrupts)
sleep 5
S2=$(cat /proc/net/softnet_stat)
I2=$(grep -E '0000:00:00\.0|15100000\.ethernet|ccif_wo_isr' /proc/interrupts)

echo "--- IRQ Affinity ---"
for irq in $(awk '/0000:00:00\.0|15100000\.ethernet|ccif_wo_isr/ { gsub(/:/, "", $1); print $1 }' /proc/interrupts); do
  printf "IRQ %-3s affinity=%s\n" "$irq" "$(cat "/proc/irq/$irq/smp_affinity" 2>/dev/null)"
done
echo "--- Interrupts (t=0s) ---"
echo "$I1"
echo "--- Interrupts (t=5s) ---"
echo "$I2"
echo "--- softnet_stat (t=0s) ---"
echo "$S1"
echo "--- softnet_stat (t=5s) ---"
echo "$S2"

echo ""
echo "=== 3. RFS / Backlog / PPPoE ==="
sysctl net.core.rps_sock_flow_entries net.core.netdev_max_backlog net.core.netdev_budget \
  net.ipv4.conf.br-lan.send_redirects net.ipv4.tcp_slow_start_after_idle \
  net.ipv4.tcp_fastopen net.ipv4.tcp_rmem vm.swappiness 2>/dev/null
for dev in eth0 wl0 wl1 wl5; do
  f="/sys/class/net/$dev/queues/rx-0/rps_flow_cnt"
  [ -r "$f" ] && printf "%s rps_flow_cnt=%s\n" "$dev" "$(cat "$f")"
done
ip link show pppoe-wan 2>/dev/null | head -n 2 || echo "pppoe-wan not present"
printf "wan.mru=%s\n" "$(uci -q get network.wan.mru)"

echo ""
echo "=== 4. MTK HWNAT & HQoS ==="
printf "miqos.enabled=%s\n" "$(uci -q get miqos.settings.enabled)"
if [ -r /sys/kernel/debug/hnat/hook_toggle ]; then
  printf "hnat hook_toggle=%s\n" "$(cat /sys/kernel/debug/hnat/hook_toggle)"
  printf "hnat_entry_lines=%s\n" "$(wc -l < /sys/kernel/debug/hnat/hnat_entry 2>/dev/null)"
  printf "dmesg hnat_dmac_map_qid_full_count=%s\n" "$(dmesg | grep -c 'hnat_dmac_map_qid full' 2>/dev/null || echo 0)"
fi

echo ""
echo "=== 5. dnsmasq & DHCP ==="
grep -E '^(cache-size|dns-forward-max|min-cache-ttl|all-servers|dhcp-range)=' /var/etc/dnsmasq.conf* 2>/dev/null || true
printf "active_dhcp_leases=%s\n" "$(wc -l < /tmp/dhcp.leases 2>/dev/null || echo 0)"

echo ""
echo "=== 6. Wi-Fi Radio & 2.4GHz Channel Interference ==="
iwinfo wl1 info 2>/dev/null | grep -E 'ESSID|Channel|Bit Rate|Tx-Power' || true
iwinfo wl0 info 2>/dev/null | grep -E 'ESSID|Channel|Bit Rate|Tx-Power' || true
echo "--- wl1 (2.4G) PER ---"
iwpriv wl1 stat 2>/dev/null | grep -E 'Tx success|Tx fail|Rx success|Rx with CRC|CurrentTemperature' || true
echo "--- wl0 (5G) PER ---"
iwpriv wl0 stat 2>/dev/null | grep -E 'Tx success|Tx fail|Rx success|Rx with CRC|CurrentTemperature' || true

echo "--- 2.4GHz Neighbor Channel Score (lower is cleaner; prefer 1, 6, or 11) ---"
iwpriv wl1 get_site_survey 2>/dev/null | awk '
  NR > 2 && $2 ~ /^[0-9]+$/ {
    # Signal(%) is the column right after Security; match integer 0..100 before 11b/g/n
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
