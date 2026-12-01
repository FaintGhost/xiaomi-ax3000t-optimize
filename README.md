# xiaomi-ax3000t-optimize

**小米路由器 AX3000T（`RD03` / MT7981B）官方固件底层网络优化方案**

在不刷第三方固件、**完整保留 MTK 硬件加速（HWNAT + IPv6 HWNAT + WED 无线卸载）与官方双机/多机 Mesh** 的前提下，通过持久化脚本修复官方固件的 5 处底层默认缺陷。

> **适用前提**：设备已自行开启 SSH 权限（本仓库**不包含**任何解锁 SSH 或绕过固件权限的工具/漏洞脚本）。
> 实测环境：Xiaomi AX3000T（硬件代号 `RD03`，MT7981B 双核 ARMv8 / 256MB RAM），官方固件 `1.0.98`（Linux `5.4.171`），60+ 在线终端 + 双机官方 Mesh。

---

## 为什么值得优化？（真实痛点与实测对比）

| 优化项 | 官方固件默认问题 | 本方案优化 | 实测效果 |
| :--- | :--- | :--- | :--- |
| **1. IRQ 双核分流 + RFS** | `/usr/sbin/smp.sh` 将中断亲和性设为 `3`（`0-1`），在 ARM GICv3 上导致 **Wi-Fi（WED）和千兆有线（GMAC）100% 中断挤在 CPU0，CPU1 长期为 0**；RFS 未开（`rps_flow_cnt=0`）；`pppoe-wan` `txqueuelen=3` | Wi-Fi/WED IRQ 固定 **CPU0**，有线 GMAC IRQ 固定 **CPU1**；开启 RFS（`16384 / 4096`）；提升 `netdev_max_backlog=4096`、`netdev_budget=600`、`pppoe-wan qlen=1000` | 原 5 天累计软中断丢包 16 万+；优化后双核负载均衡，**软中断丢包与 `time_squeeze` 增量归零** |
| **2. 关闭 HWNAT 幽灵 HQoS** | 即使后台关闭了 QoS（`miqos.settings.enabled=0`），`/sbin/mtkhqos` 仍将 `/sys/kernel/debug/hnat/qos_toggle` 置为 `1`；接入设备超过 MAC-QID 槽位后，内核每几秒刷屏 `hnat_dmac_map_qid full!!!` | 在 `miqos` 关闭时同步关闭 `qos_toggle=0`（**保留** `hook_toggle=1`、`ipv6_toggle=1`、`WHNAT=1` 全速硬件转发） | **`hnat_dmac_map_qid full!!!` 告警彻底归零**，HWNAT 硬件流表保持正常绑定 |
| **3. `dnsmasq` 缓存与并发** | 未设置 `cachesize`（默认仅 **150 条**），数十台设备瞬间刷爆缓存；同时默认开启 `allservers=1`，每次解析并发轰炸全部上游 DNS | `cachesize=4096`、`dnsforwardmax=300`、`min_cache_ttl=60`、`allservers=0`（仅多占 ~400KB 内存） | 命中率显著提升，减少上游重复查询 |
| **4. PPPoE MRU `1480` → `1492`** | 官方默认 `mru=1480` 偏保守，与常见旁路由/标准 PPPoE `1492`（MSS `1452`）存在 12 字节错配 | 可选切换 `wan.mru=1492`，**内置 25 秒路由器端自动回滚**（若运营商不支持或大包不通，自动退回原值，不会断网失联） | 支持的宽带可稳定通过 **1492B 不分片包（DF）**，减少分片开销 |
| **5. 内核路由与 TCP 细节** | `send_redirects=1`（搭配单臂旁路由时可能产生不必要的 ICMP 重定向）、`tcp_slow_start_after_idle=1`、`tcp_fastopen=1`、`vm.swappiness=80`（无 Swap） | `send_redirects=0`、`tcp_slow_start_after_idle=0`、`tcp_fastopen=3`、`tcp_rmem/wmem` 上限对齐 `4MB`、`vm.swappiness=0` | 空闲后恢复传输更跟手，与旁路由协同更干净 |
| **6. 2.4GHz 干扰扫描（只读辅助）** | 自动信道常踩进非正交重叠信道（如信道 10）+ 40MHz 频宽，导致 IoT 智能家居丢包率高（实测 PER > 8%） | 内置 2.4GHz 邻区评分扫描，辅助在官方后台固定最干净的 **1 / 6 / 11 信道 + 20MHz** | 显著降低 2.4G 发包重传与 IoT 偶发掉线 |

---

## 目录结构

```text
xiaomi-ax3000t-optimize/
├── scripts/
│   ├── audit.sh        # 只读体检脚本（优化前后对比用，不改任何配置）
│   ├── router_opt.sh   # 路由器端持久化核心脚本（安装到 /data/router_opt.sh）
│   ├── install.sh      # 一键安装脚本（自动备份 /etc/config，支持模块化参数）
│   └── uninstall.sh    # 一键卸载还原脚本
├── LICENSE
└── README.md
```

---

## 快速开始

> 以下示例假设路由器 IP 为 `192.168.31.1`，请替换为你的实际管理 IP。

### 1. 先做只读体检（推荐，零修改）

```bash
ssh -o HostKeyAlgorithms=+ssh-rsa root@192.168.31.1 sh -s < scripts/audit.sh
```

重点关注体检输出中的：
- **IRQ Affinity & 5 秒增量**：观察有线中断是否全部挤在 CPU0；
- **`dmesg hnat_dmac_map_qid_full_count`**：是否存在 HQoS 队列映射溢出刷屏；
- **2.4GHz Channel Interference Score**：看 1 / 6 / 11 中哪个信道最干净。

### 2. 上传并安装优化

将脚本拷贝到路由器 `/tmp` 目录（不占用闪存）：

```bash
scp -O -o HostKeyAlgorithms=+ssh-rsa scripts/*.sh root@192.168.31.1:/tmp/
```

登录路由器按需执行（**核心项与 `--dnsmasq` 均为零断网**）：

```bash
ssh -o HostKeyAlgorithms=+ssh-rsa root@192.168.31.1

# 推荐组合：核心底层优化 + dnsmasq 优化 + 输出 2.4G 信道干扰评分（零断网）
sh /tmp/install.sh --all

# 可选：测试并启用 PPPoE MRU 1492（WAN 会重拨闪断 5~15 秒，内置 25 秒自动回滚保护）
sh /tmp/install.sh --pppoe-mtu-1492
```

### 3. 查看运行状态 / 二次验证

```bash
# 随时查看当前优化生效状态
/data/router_opt.sh status

# 再次跑只读体检对比前后数据
sh /tmp/audit.sh
```

如果在电脑端测试 PPPoE `1492` 真实不分片 MTU 路径：

```bash
# macOS
ping -D -s 1464 -c 3 223.5.5.5

# Linux
ping -M do -s 1464 -c 3 223.5.5.5

# Windows
ping -f -l 1464 -n 3 223.5.5.5
```

### 4. 一键卸载

```bash
sh /tmp/uninstall.sh
```

安装时已自动将原始配置备份在 `/data/backup-ax3000t-opt-<timestamp>/config/`，如需完全还原 UCI 配置可从该目录拷回。

---

## 持久化与防覆写机制（为什么重启不会失效？）

AX3000T 官方固件的 `/etc` 挂载在易失的 **`ramfs`**，只有 `/data`、`/etc/config`、`/etc/crontabs`、`/etc/ppp` 位于持久化的 **UBIFS (`ubi1:cfg`)** 分区。此外官方固件存在两处运行时覆写竞争：

1. 开机末期 `S98miqos`（远晚于 `S19firewall`）会调用 `/sbin/mtkhqos`，把 `qos_toggle` 写回 `1`；
2. 网卡热插拔时 `/etc/hotplug.d/net/00-sysctl` 会调用 `/usr/sbin/smp.sh`，把有线 IRQ 亲和性写回 `3`。

本方案通过**三层持久化**彻底解决：
1. **脚本落盘 `/data/router_opt.sh`**，UCI 配置落盘 `/etc/config/{firewall,dhcp,network}`；
2. **`firewall.router_opt` include 钩子**：开机或防火墙/WAN 重载时自动执行，并在 65 秒后补套一次兜住 `S98miqos`；
3. **持久化 Cron 轻量自愈**（`/etc/crontabs/root`：`*/5 * * * * /data/router_opt.sh check`）：参数正常时 5ms 内静默退出、不写 `/sys`、不刷 `dmesg`；一旦被热插拔或重启重置，自动恢复。

### 可选自定义参数

可在路由器创建 `/data/router_opt.conf` 覆盖默认值（同样持久化在 UBIFS）：

```sh
RFS_SOCK_FLOW_ENTRIES=16384
RFS_FLOW_CNT=4096
NETDEV_MAX_BACKLOG=4096
NETDEV_BUDGET=600
PPPOE_TXQLEN=1000
DISABLE_SEND_REDIRECTS=1       # 若无旁路由也可保持 1，或设为 0
DISABLE_HQOS_WHEN_MIQOS_OFF=1  # 若未来开启官方 MiQoS，脚本会自动跳过关闭 HQoS
BOOT_DELAY_SECONDS=65
```

---

## Wi-Fi 与 Mesh 调优建议（避坑指南）

1. **Wi-Fi 信道/频宽建议在小米官方 Web 后台修改**：
   - 在官方后台修改 2.4G / 5G 信道与频宽时，小米 Mesh 同步守护进程（`xq_info_sync_mqtt`）会自动将配置同步给所有 Mesh 子节点；
   - **2.4GHz**：强烈建议关闭自动信道，根据 `audit.sh` 扫描结果固定在 **1、6 或 11** 中最干净的一个，频宽固定 **20MHz**（大幅提升大量 IoT/智能家居稳定性）；
   - **5GHz（重要避坑！）**：如果你组建了 **5G 无线回程 Mesh**，先用 `iwpriv wl5 show stainfo` 看一眼无线回程的实际协商速率。国内 **36~48 信道支持 160MHz**（实测隔墙无线回程仍可达 1.4~1.7Gbps），而 **149~161 仅支持 80MHz**——不要仅因 Web 界面显示“弱信号”就盲目切到 149~161 降为 80MHz，以免腰斩无线回程速率。一般固定在 **36 或 40（保持 `160/80/40/20MHz`）** 避开重启乱跳与 DFS 雷达退避即可。
2. **Mesh 子节点（`NETMODE=whc_re`）需要安装本脚本吗？**
   - **不需要**。Mesh 子节点运行在纯 L2 AP/桥接模式，不承担 PPPoE、NAT/HWNAT、DHCP、dnsmasq；Wi-Fi 参数会由主路由自动同步，`install.sh` 也内置了子节点检测防护。
3. **关于 `load average` 恒定约 `1.0`**：
   - 官方固件中 MTK WED 无线卸载内核线程 `wed_task0` 默认处于不可中断睡眠（`D` 状态），会导致 `uptime` 的 `load average` 恒定 `+1.0`，属于 MTK 驱动正常现象，并非高负载。
4. **不要开启官方 QoS**：
   - 保持 `miqos` 关闭可确保 MTK HWNAT 硬件加速满速运行。

---

## 免责声明

- 本项目仅针对已具备合法 SSH 权限的自有设备提供标准 Linux 网络参数与 OpenWrt UCI 调优脚本。
- 修改路由器配置存在短暂断网风险，请确保能通过有线连接访问路由器并在操作前确认备份完好。

## License

[MIT](./LICENSE)
