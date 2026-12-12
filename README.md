# 旁路由网关高可用部署方案（绿联 x86 NAS + OpenWrt / iStoreOS）

> **方案核心思路与亮点**  
> 1. **宿主机永不自锁**：NAS 自身网关与 DNS 永远直连主路由（绝不指向旁路由），保证旁路由崩溃、维护或重启时 NAS、Docker 与远程管理始终在线。  
> 2. **LinuxBridge 替代默认 MACVLAN**：启用绿联虚拟网桥（`VBR`）并切为 LinuxBridge，彻底解决宿主机与虚拟机二层隔离及 DHCP 广播异常（附带修好切换网桥后 Mac Finder 找不到 NAS 的 mDNS 问题）。  
> 3. **全屋保留公网 IPv6 + 按 MAC 自动分流**：仍由 OpenWrt 统一接管全屋 IPv4 DHCP（单 DHCP 防冲突），**默认全屋设备直连主路由**，仅对打上 `proxy` 标签的指定设备 MAC 下发旁路由网关，兼顾全屋稳定性、游戏主机/智能家居直连与主路由 IPv6 DDNS。  
> 4. **防死锁 + 防双重 Fake-IP 冲突 + Watchdog 自愈**：本地持久化 GeoIP/GeoSite 规则防断网重启死锁；将旁路由 Fake-IP 错开到 `198.19.0.0/16` 并过滤 `geosite:cn` 避免与手机 Surge 撞车；配合巡检脚本在主路由重启、PPPoE 重拨或代理内核假死时自动恢复。

> **🤖 喂给 AI Agent 一键部署指引（Claude Code / Cursor / Antigravity / OpenClaw）**  
> 本方案及配套模板已全部整理在本仓库（`configs/`、`scripts/`、`surge/`）。你可以直接把本仓库地址丢给 AI Agent，再补充以下 4 项你自家的实际信息，让 Agent 一步步帮你检查、落盘并跑通验收测试：  
> 1. **主路由网段与管理信息**（如 `192.168.31.1`、型号、是否需要保留公网 IPv6）  
> 2. **绿联 NAS 信息**（静态 IP、SSD 存储池路径、SSH 账号密码或已登录的后台页面）  
> 3. **你的订阅链接 / 自建节点参数**  
> 4. **需要走旁路由的设备 MAC 地址清单**（不在清单里的家人手机、电视、智能家居会默认直连主路由）

---

## 一、 网络地址规划（以 `192.168.31.0/24` 网段为例，按自家网段替换）

| 角色 / 设备 | IPv4 地址 | 网关 / DNS | 说明 |
| :--- | :--- | :--- | :--- |
| **主路由器** | `192.168.31.1` | 光猫桥接，主路由拨号 | 切换完成后**关闭 IPv4 DHCP**；若需外网 IPv6 DDNS，可**保留 Native 公网 IPv6**（不开 NAT6） |
| **绿联 NAS 宿主机** | `192.168.31.10` | 网关 `192.168.31.1`<br>DNS `223.5.5.5` | **严禁将 NAS 网关指向旁路由**；保持公网 IPv6 自动获取 |
| **OpenWrt / iStoreOS 旁路由 VM** | `192.168.31.2` | 网关 `192.168.31.1`<br>DNS `223.5.5.5` / `119.29.29.29` | 接管全屋 IPv4 DHCP，按 MAC 标签分流网关 |
| **旁路由 DHCP 地址池** | `192.168.31.100 ~ 219` | 租期 `12h` | 避开 `.1`、`.2`、`.10` 及静态设备；`start=100, limit=120` |
| **Mesh 子路由 / 智能家居 / 访客设备** | 自动分配或静态固定 | `192.168.31.1` | 不打 `proxy` 标签，自动直连主路由 |
| **独立代理终端（如装了本地 Surge/Clash 的电脑）** | 手动固定网关 `192.168.31.1` | `192.168.31.1` | 如要走旁路由则关闭本机代理软件，避免双重代理套娃 |

---

## 二、 NAS 宿主机网络桥接与虚拟机创建

> **重要**：网桥配置与虚拟机创建/自启必须在 **绿联 UGOS Pro Web 后台** 中完成，确保 NAS 系统升级后配置持久保留。

### 1. 开启 NAS 虚拟网桥（LinuxBridge）与固定 IP
1. **在局域网内操作**（切换网桥时 NAS 网络会闪断 5~15 秒）。
2. 进入绿联 **「控制面板 -> 网络设置 -> 网络连接 -> 网络桥接 -> 虚拟桥接」**，勾选启用虚拟网络桥接，绑定当前连接主路由的在用物理网口（如 `LAN1` / `LAN2`），应用后生成 `VBR` 开头的虚拟桥接网卡。
3. 将该 `VBR` 网卡的 IPv4 改为 **手动（静态）**：
   * IPv4 地址：`192.168.31.10`（若 NAS 已有固定 IP，建议直接沿用原 IP，零破坏）
   * 子网掩码：`255.255.255.0`
   * 默认网关：`192.168.31.1`
   * DNS：`223.5.5.5`
   * IPv6：保持自动获取。
4. 进入 **「虚拟机 -> 管理 -> 网络」**，将虚拟子网模式修改为 **「桥接模式 - LinuxBridge」**（绑定刚生成的 `VBR` 网卡）。
5. 切完网桥后顺手核查宿主机上的 Docker 容器与远程服务是否恢复在线。
6. **修复开启虚拟网桥后 Mac Finder「网络」找不到 NAS（Bonjour/mDNS 失联）**：  
   绿联启用虚拟桥接后，NAS 宿主机 IP 会从物理网卡（如 `eth1`）迁移到虚拟网桥 `bridge0`，但系统里的 `/etc/avahi/avahi-daemon.conf` 可能仍写着 `allow-interfaces=eth1,docker0`，导致 SMB Bonjour 广播与 Docker mDNS 反射中断。SSH 登录绿联 NAS 宿主机执行以下修复即可立刻恢复：
   ```sh
   sudo cp /etc/avahi/avahi-daemon.conf /etc/avahi/avahi-daemon.conf.bak
   sudo sed -i 's/^allow-interfaces=eth1,docker0$/allow-interfaces=bridge0,eth1,docker0/' /etc/avahi/avahi-daemon.conf
   sudo systemctl restart avahi-daemon
   # Mac 端验证：应能立即看到你的 NAS 实例名
   # dns-sd -B _smb._tcp local.
   ```

### 2. 导入镜像并创建虚拟机（务必放 SSD 存储池）
* **镜像选择**：下载官方 x86_64 EFI 镜像（如 iStoreOS `*-x86-64-squashfs-combined-efi.img.gz` 或 OpenWrt `ext4-combined-efi.img.gz`），解压出 `.img` 后上传到 NAS 目录（例如 `/home/<user>/istoreos/`）。
* **存储位置**：务必选择 **SSD 存储池**（避免机械硬盘 24 小时无法休眠，且防止大文件读写 IO 拖卡全屋网络）。
* **计算与磁盘规格**：
  * CPU：**2 核**
  * 内存：**1GB**（对 8GB 内存且跑多个 Docker 的 NAS 既够用又防宿主 OOM；内存充裕可给 1~2GB）
  * 磁盘：**6GB**（在虚拟机磁盘设置中扩容至 4~8GB，防止规则与内核撑爆小分区），总线选 **`Virtio` 或 `SATA`**
  * 引导方式：**UEFI**（若固件有 Secure Boot 选项则关闭）
* **网卡设置**：网络连接模式选 **LinuxBridge (`vnet-bridge`)**，虚拟网卡型号选 **`Virtio`**。

### 3. 电源、UPS 联动与开机自启
1. 进入绿联 **「控制面板 -> 硬件与电源」**：
   * 开启 **「来电自启」**，关闭整机休眠。
   * 若接有 **UPS**，确认 USB 通信与低电量自动安全关机已开启（防止异常断电损坏虚拟机文件系统导致重启卡 `fsck`）。
2. 进入绿联 **「虚拟机 -> 软路由虚拟机设置」**：
   * 开启 **「开机自启动」**，确保 NAS 系统升级或重启后自动拉起软路由。

---

## 三、 软路由基础网络、防火墙与依赖准备

### 1. 配置 LAN 口静态 IP 与后台密码
1. 启动虚拟机，在虚拟机 **VNC 控制台** 回车进入命令行，将 `lan` 口改为静态 `192.168.31.2`（注意部分新版固件默认 `proto` 为 `dhcp`，需显式设为 `static`）：
   ```sh
   uci set network.lan.proto='static'
   uci set network.lan.ipaddr='192.168.31.2'
   uci set network.lan.netmask='255.255.255.0'
   uci set network.lan.gateway='192.168.31.1'
   uci delete network.lan.dns 2>/dev/null
   uci add_list network.lan.dns='223.5.5.5'
   uci add_list network.lan.dns='119.29.29.29'
   uci set network.lan.delegate='0'
   uci commit network
   /etc/init.d/network restart
   ```
2. 随后设置 `root` 密码（`passwd root`），浏览器访问 `http://192.168.31.2` 登录后台核对。

### 2. 禁用软路由自身 IPv6 下发（避免与主路由公网 IPv6 冲突）
进入 **「网络 -> 接口 -> LAN -> DHCP 服务器 -> IPv6 设置」**：
* 路由通告服务（RA）：`已禁用`
* DHCPv6 服务：`已禁用`
* NDP 代理：`已禁用`

### 3. 配置旁路由防火墙（防非对称路由丢包断流）
进入 **「网络 -> 防火墙 -> 常规设置」**：
* 取消勾选 **「丢弃无效数据包 (Drop invalid packets)」**。
* 关闭 **「SYN-flood 防御」**。
* 确认 **「软件流量分载 (Software Flow Offloading)」保持关闭**（防止流量绕过 TProxy/TUN 导致分流失效或随机断流）。
* 勾选 `lan` 区域的 **「IP 动态伪装 (Masquerade)」**，保存并应用。

### 4. 检查根分区空间 & 安装 `conntrack`
* 确认 `/`（或 `/overlay`）可用空间 **大于 1~2GB**。
* 安装 `conntrack`（供 Watchdog 在主路由重拨后清理陈旧连接）：
  ```sh
  # OpenWrt 25.12 / iStoreOS 25.12+ 使用 apk：
  apk update && apk add conntrack
  # 旧版 OpenWrt 24.10 及以下使用 opkg：
  # opkg update && opkg install conntrack
  ```

---

## 四、 ShellCrash + Mihomo 部署与单机灰度测试

> 也可换用 OpenClash，核心原则相同：**Meta (Mihomo) 内核 + Mix/TUN 模式 + Fake-IP + 禁 AAAA + 本地持久化规则 + 延迟启动**。

1. **安装 ShellCrash 与 Mihomo 内核**：
   * 在软路由 SSH 中安装 ShellCrash（选 `/etc/ShellCrash`、`crash` 别名），选择 **Meta (Mihomo)** 内核、本地 Web 面板（如 `meta_xd`），并提前把 `Country.mmdb`、`GeoSite.dat` 及下方的去广告规则集预缓存到本地 `/etc/ShellCrash/ruleset/`（**不要每次启动在线拉取规则，防止重启断网死锁**）。
   * 关键参数（`/etc/ShellCrash/configs/ShellCrash.cfg`）：
     * `firewall_mod=nftables`（OpenWrt 23+/24+/25+ `fw4`）
     * `redir_mod=Mix`（TCP Redirect + UDP TUN 混合模式）
     * `dns_mod=fake-ip`、`ipv6_redir=OFF`、`ipv6_dns=OFF`（拦截 IPv6 AAAA，防泄漏）
     * `start_delay=15`（开机延迟 15 秒启动）、`sniffer=ON`、`cn_ip_route=ON`、`proxies_bypass=ON`
     * `dns_nameserver='223.5.5.5, 119.29.29.29'`、`dns_resolver='223.5.5.5, 119.29.29.29'`、`dns_proxy_server='223.5.5.5, 119.29.29.29'`
   * **订阅、微信防误杀直连与 14.9 万条去广告配置（`/etc/ShellCrash/yamls/config.yaml` 示例）**：
     ```yaml
     proxies:
       - name: "Primary-Direct-Node"
         type: vless
         server: <节点服务器IP>
         port: 8443
         uuid: <你的UUID>
         network: tcp
         tls: true
         udp: true
         flow: xtls-rprx-vision
         servername: www.apple.com
         client-fingerprint: chrome
         reality-opts:
           public-key: <Reality公钥>
           short-id: <ShortID>

     proxy-providers:
       my-sub:
         type: http
         url: "https://your-sub.example.com/sub/<token>"
         interval: 86400
         path: ./providers/my-sub.yaml
         health-check:
           enable: true
           url: https://www.gstatic.com/generate_204
           interval: 600

     proxy-groups:
       - name: PROXY
         type: select
         proxies:
           - "Primary-Direct-Node"
           - DIRECT
         use:
           - my-sub

     rule-providers:
       awavenue:
         type: http
         behavior: domain
         format: mrs
         path: ./ruleset/awavenue.mrs
         interval: 86400
         url: "https://fastly.jsdelivr.net/gh/TG-Twilight/AWAvenue-Ads-Rule@main/Filters/AWAvenue-Ads-Rule-Clash.mrs"
       sukka-reject:
         type: http
         behavior: domain
         format: text
         path: ./ruleset/sukka_reject.txt
         interval: 86400
         url: "https://ruleset.skk.moe/Clash/domainset/reject.txt"

     rules:
       - DOMAIN-SUFFIX,lan,DIRECT
       - DOMAIN-SUFFIX,local,DIRECT
       - DOMAIN,your-sub.example.com,DIRECT
       - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
       - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
       - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
       - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
       - GEOIP,private,DIRECT,no-resolve
       - GEOSITE,private,DIRECT
       - DOMAIN-SUFFIX,wechat.com,DIRECT
       - DOMAIN-SUFFIX,weixin.com,DIRECT
       - DOMAIN-SUFFIX,weixin.qq.com,DIRECT
       - DOMAIN-SUFFIX,wx.qq.com,DIRECT
       - DOMAIN-SUFFIX,servicewechat.com,DIRECT
       - DOMAIN-SUFFIX,weixinbridge.com,DIRECT
       - DOMAIN-SUFFIX,wechatpay.cn,DIRECT
       - DOMAIN-SUFFIX,qpic.cn,DIRECT
       - DOMAIN-SUFFIX,qlogo.cn,DIRECT
       - RULE-SET,awavenue,REJECT
       - RULE-SET,sukka-reject,REJECT
       - GEOSITE,cn,DIRECT
       - GEOIP,CN,DIRECT
       - MATCH,PROXY
     ```
   * **实测资源开销参考**：在 1GB 内存 / 2 核 VM 下，加载上述近 15 万条去广告规则后，`CrashCore` 常驻内存仅约 **74 MB**（整机可用内存仍余 **600+ MB**）；4K 流媒体播放时 NAS 宿主机 CPU 波动约 **1% ~ 3%**（解码在播放端完成，旁路由仅转发）。
   * **重要避坑：解决与终端 Surge/Clash 的「双重 Fake-IP 网段冲突」（防回家国内 App 刷不出来）**：  
     如果你手机/Mac 开了 Surge（其内置 VIF 虚拟网卡也占用 `198.18.0.0/16`），回家连上旁路由后若旁路由 Mihomo 给国内 App（如小红书）返回了默认的 `198.18.x.x`，Surge 会因网段撞车直接拦截连接，导致微信/网页正常但个别国内 App 转圈打不开。  
     通过 ShellCrash 原生覆写文件 `/etc/ShellCrash/yamls/user.yaml` 两步即可根治（完整模板见本仓库 `configs/shellcrash-user.yaml`）：
     1. 将旁路由 `fake-ip-range` 错开为 **`198.19.0.0/16`**（仍在 ShellCrash `nftables` 放行的 `198.18.0.0/15` 范围内，且与 Surge `198.18.0.0/16` 零重叠）；
     2. 在 `fake-ip-filter` 顶部加入 **`geosite:cn`** 及国内常用域名（如 `+.xiaohongshu.com`、`+.xhscdn.com`、`+.xhslink.com`），使所有国内 App 直接拿到真实国内 IP，不进 Fake-IP 池。
     ```sh
     # 写入 /etc/ShellCrash/yamls/user.yaml 后清缓存并重启：
     rm -f /tmp/ShellCrash/cache.db /etc/ShellCrash/cache.db
     /etc/init.d/shellcrash restart
     /tmp/ShellCrash/CrashCore -t -d /etc/ShellCrash -f /tmp/ShellCrash/config.yaml
     ```
   * 启用开机自启：`/etc/init.d/shellcrash enable && /etc/init.d/shellcrash restart`。
2. **先灰度测通再切全屋 DHCP**：
   * 验证命令：`curl -x http://127.0.0.1:7890 -sI https://www.google.com/generate_204` 返回 `204`；`dig @192.168.31.2 edith.xiaohongshu.com A +short` 返回真实国内 IP；`dig @192.168.31.2 www.google.com A +short` 返回 **`198.19.x.y`**、`AAAA` 返回空；并拿一台测试手机手动填网关/DNS `192.168.31.2` 确认微信、小红书、直连与外网正常。

---

## 五、 OpenWrt 接管全屋 DHCP（MAC 标签自动分流）

> **策略**：全屋仍只保留 **1 个 DHCP 服务器**（由 OpenWrt 提供）。未打标签的设备默认拿主路由网关 `192.168.31.1` 直连上网；仅打上 `proxy` 标签的指定 MAC 设备拿旁路由网关 `192.168.31.2` 自动分流。

### 1. 主路由器（`192.168.31.1`）侧修改
1. **关闭主路由器的 IPv4 DHCP 服务**。
2. **IPv6 处理方式（二选一）**：
   * 若无需公网 IPv6：直接关闭主路由 IPv6，最省心零泄漏。
   * 若需保留公网 IPv6（如给 NAS 做外网 IPv6 DDNS）：保留主路由 **Native 公网 IPv6**（**不要开 NAT6**），再按下方终端要点防止翻墙手机被 IPv6 DNS 抢答即可。

### 2. OpenWrt 侧 `/etc/config/dhcp` 配置

```uci
# 默认池：未打 proxy 标签的设备全部拿主路由网关 192.168.31.1（含 Mesh 子路由、智能家居、访客设备）
config dhcp 'lan'
	option interface 'lan'
	option start '100'
	option limit '120'
	option leasetime '12h'
	option force '1'
	option dhcpv4 'server'
	option ra 'disabled'
	option dhcpv6 'disabled'
	option ndp 'disabled'
	list dhcp_option 'tag:!proxy,3,192.168.31.1'
	list dhcp_option 'tag:!proxy,6,192.168.31.1'

# 翻墙标签：只给带 proxy 标签的设备下发旁路由网关与 DNS
config tag 'proxy'
	list dhcp_option '3,192.168.31.2'
	list dhcp_option '6,192.168.31.2'

# 示例 1：需要直连主路由的静态设备（不加 tag，走 192.168.31.1）
config host
	option name 'Console-Direct'
	option mac 'AA:BB:CC:DD:EE:01'
	option ip '192.168.31.150'

# 示例 2：需要走软路由自动翻墙的设备（加 option tag 'proxy'，IP 避开 100~219 池）
config host
	option name 'Laptop-LAN'
	option mac 'AA:BB:CC:DD:EE:11'
	option ip '192.168.31.51'
	option tag 'proxy'

config host
	option name 'Phone-1'
	option mac 'AA:BB:CC:DD:EE:12'
	option ip '192.168.31.52'
	option tag 'proxy'
```

应用并校验规则：
```sh
/etc/init.d/dnsmasq restart
dnsmasq --test -C /tmp/etc/dnsmasq.conf.*
grep -E "dhcp-range|dhcp-option|dhcp-host" /tmp/etc/dnsmasq.conf.*
```

> **手机/平板端必查的两件事（仅针对 `proxy` 组设备）**：  
> 1. **关闭随机 MAC**：在手机/平板连接家里 Wi-Fi 的设置中，务必将 **「私有无线局域网地址 / 随机 MAC」** 设为 **「固定」或「关闭」**（避免轮换 MAC 导致脱出 `proxy` 标签）。  
> 2. **防 IPv6 DNS 抢答**（保留公网 IPv6 时）：终端重连 Wi-Fi 后查看 DNS 列表，如果除了 `192.168.31.2` 还出现了主路由下发的 IPv6 DNS（`fe80::...` 或运营商 IPv6 DNS），在该设备的当前 Wi-Fi 设置中将 DNS 改为「手动」并**只保留 `192.168.31.2`**（设置一次永久生效，同时完全不影响 NAS 公网 IPv6 DDNS）。另外若开启了 DoH/DoT 或 iCloud 专用代理，按需关闭。

---

## 六、 主路由重启与网络异常自动自愈（Watchdog 守护脚本）

解决并发重入、开机 180 秒宽限期、主路由恢复后等待 PPPoE 拨通、双目标公网探测、本地 DNS + 内核假死检测，以及无 RTC 下的每日限 1 次安全重启防死循环。

### 1. 写入 `/usr/bin/gateway_watchdog.sh`

```sh
cat << 'EOF' > /usr/bin/gateway_watchdog.sh
#!/bin/sh
MAIN_ROUTER="192.168.31.1"
CN_IP1="223.5.5.5"
CN_IP2="119.29.29.29"
LOCKDIR="/tmp/watchdog.lock"
STATE_FILE="/tmp/watchdog_fail_count"
DNS_FAIL_FILE="/tmp/watchdog_dns_fail"
GW_DOWN_FLAG="/tmp/main_router_was_down"
REBOOT_RECORD="/root/watchdog_state/last_reboot"
LOG_TAG="gateway-watchdog"

# 0. 开机 180 秒内跳过，避免与代理开机延迟启动冲突
UPTIME=$(cut -d. -f1 /proc/uptime)
[ "${UPTIME:-0}" -lt 180 ] && exit 0

# 1. 防并发重入锁（自动清理异常残留锁）
if ! mkdir "$LOCKDIR" 2>/dev/null; then
    OLD_PID=$(cat "$LOCKDIR/pid" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        exit 0
    fi
    rm -rf "$LOCKDIR"
    mkdir "$LOCKDIR" 2>/dev/null || exit 0
fi
echo $$ > "$LOCKDIR/pid"
trap 'rm -rf "$LOCKDIR"' EXIT INT TERM

[ -f "$STATE_FILE" ] || echo 0 > "$STATE_FILE"
[ -f "$DNS_FAIL_FILE" ] || echo 0 > "$DNS_FAIL_FILE"

wan_ok() {
    ping -c 2 -W 2 "$CN_IP1" >/dev/null 2>&1 || ping -c 2 -W 2 "$CN_IP2" >/dev/null 2>&1
}

proxy_alive() {
    [ -n "$(pidof CrashCore)" ] && curl -sf --max-time 3 http://127.0.0.1:9999/version >/dev/null 2>&1
}

reload_proxy() {
    if [ -x /etc/init.d/shellcrash ] && [ -f /etc/ShellCrash/yamls/config.yaml ]; then
        logger -t "$LOG_TAG" "Reloading ShellCrash..."
        /etc/init.d/shellcrash restart
    elif [ -x /etc/init.d/openclash ] && [ "$(uci -q get openclash.config.enable)" = "1" ]; then
        logger -t "$LOG_TAG" "Reloading OpenClash..."
        /etc/init.d/openclash restart
    fi
}

# 2. 检测主路由是否在线：离线时仅标记等待，不盲目重启自身
if ! ping -c 2 -W 2 "$MAIN_ROUTER" >/dev/null 2>&1; then
    logger -t "$LOG_TAG" "Main router ($MAIN_ROUTER) unreachable, waiting..."
    touch "$GW_DOWN_FLAG"
    exit 0
fi

# 3. 主路由刚恢复上线：最多等待 60 秒待 PPPoE 拨通后再清连接表与重载服务
if [ -f "$GW_DOWN_FLAG" ]; then
    logger -t "$LOG_TAG" "Main router back online, waiting for WAN PPPoE..."
    i=0
    while [ "$i" -lt 12 ]; do
        wan_ok && break
        sleep 5
        i=$((i + 1))
    done
    rm -f "$GW_DOWN_FLAG"
    conntrack -F 2>/dev/null
    /etc/init.d/dnsmasq restart
    reload_proxy
    echo 0 > "$STATE_FILE"
    echo 0 > "$DNS_FAIL_FILE"
    exit 0
fi

# 4. 上游公网通畅时，检测本地 DNS 与代理内核是否假死
if wan_ok; then
    echo 0 > "$STATE_FILE"
    if nslookup baidu.com 127.0.0.1 >/dev/null 2>&1 && proxy_alive; then
        echo 0 > "$DNS_FAIL_FILE"
        exit 0
    fi
    DFAILS=$(($(cat "$DNS_FAIL_FILE") + 1))
    echo "$DFAILS" > "$DNS_FAIL_FILE"
    logger -t "$LOG_TAG" "Local DNS or proxy check failed ($DFAILS consecutive times)."
    if [ "$DFAILS" -ge 2 ]; then
        /etc/init.d/dnsmasq restart
        reload_proxy
        echo 0 > "$DNS_FAIL_FILE"
    fi
    exit 0
fi

# 5. 主路由在线但公网不通（宽带或接口异常）
FAILS=$(($(cat "$STATE_FILE") + 1))
echo "$FAILS" > "$STATE_FILE"
logger -t "$LOG_TAG" "Upstream check failed ($FAILS consecutive times)."

if [ "$FAILS" -eq 2 ]; then
    /etc/init.d/network reload
    sleep 5
    reload_proxy
elif [ "$FAILS" -ge 5 ]; then
    YEAR=$(date +%Y)
    if [ "${YEAR:-0}" -ge 2026 ]; then
        mkdir -p /root/watchdog_state
        TODAY=$(date +%Y%m%d)
        LAST_REBOOT=$(cat "$REBOOT_RECORD" 2>/dev/null)
        if [ "$LAST_REBOOT" != "$TODAY" ]; then
            echo "$TODAY" > "$REBOOT_RECORD"
            logger -t "$LOG_TAG" "Threshold reached, executing daily safeguard reboot."
            sync && reboot
        fi
    fi
fi
EOF
```

### 2. 赋权并启用每 2 分钟 Cron 巡检

```sh
chmod +x /usr/bin/gateway_watchdog.sh
(crontab -l 2>/dev/null | grep -v "gateway_watchdog.sh"; echo "*/2 * * * * /usr/bin/gateway_watchdog.sh") | crontab -
/etc/init.d/cron enable && /etc/init.d/cron restart
```

---

## 七、 验收清单、快照备份与 30 秒应急预案

* [ ] **直连组 & 宿主机独立性验证**：未打 `proxy` 标签设备拿到网关 `192.168.31.1`；关停软路由 VM 后，NAS（`192.168.31.10`）及直连设备正常上网。
* [ ] **翻墙组验证**：打 `proxy` 标签设备重连 Wi-Fi 后拿到 `192.168.31.2`，国内外分流正常、无 IPv6 DNS 抢答。
* [ ] **主路由 & NAS 重启自愈验证**：分别重启主路由和 NAS，3 分钟内全屋及代理自动恢复。
* [ ] **打快照与配置备份**：全部验证稳定后，在绿联虚拟机后台创建 **VM 快照**（注意：绿联 UEFI 虚拟机需先正常关机才能创建快照，打完再开机），并在软路由后台导出 `.tar.gz` 配置备份。

> **30 秒应急逃生预案**  
> 万一 NAS 升级或虚拟机故障导致无法下发 DHCP：  
> 1. 手机/电脑手动将 Wi-Fi 设为静态 IPv4（IP `192.168.31.50`、掩码 `255.255.255.0`、网关 `192.168.31.1`、DNS `223.5.5.5`）。  
> 2. 浏览器进 `http://192.168.31.1` 重新开启主路由 **DHCP 服务**，全屋立刻恢复直连上网。  
> 3. 人在外地可通过 NAS 宿主机上的 Tailscale（`<Tailscale内网IP>`）SSH 进宿主机排障或拉起虚拟机。

---

## 八、 终端防双重代理与模组搭配思路（以 Surge 为例）

如果笔记本/手机装了 Surge，出门需要走本机代理，回到家里又要避免“本机代理 + 旁路由”双重套娃（特别是**有多套房、Wi-Fi 名字还一模一样**时），推荐在 iCloud Drive（`~/Library/Mobile Documents/iCloud~com~nssurge~inc/Documents/`）下按顺序搭配以下模组（基础模组模板见 `surge/` 目录）：

1. **微信直连模组（`WeChatDirect.sgmodule`，推荐放第 1 位）**：  
   结合 `PROCESS-NAME,WeChat,DIRECT`（Mac）+ 社区维护的 `blackmatrix7/WeChat.list`（每日自动更新，iOS/Mac 通用免手动维护），防止任何规则误杀微信发图/传文件。
2. **回家走旁路由模组（`Home_SideRouter_Direct.sgmodule`，推荐放第 2 位）**：  
   精准匹配「Wi-Fi 名 / 有线」+「旁路由网关 `192.168.31.2`」才走 `DIRECT`，把流量与 DNS 交由 NAS 旁路由接管：
   ```ini
   #!name=Home Side-Router Direct
   #!desc=Match exact SSID/Wired + Gateway 192.168.31.2 to avoid double proxy
   #!category=家庭网络

   [SSID Setting]
   ROUTER:192.168.31.2 dns-server=system,encrypted-dns-server=off

   [Rule]
   AND,((SUBNET,SSID:<你的WiFi名>),(SUBNET,ROUTER:192.168.31.2)),DIRECT
   AND,((SUBNET,TYPE:WIRED),(SUBNET,ROUTER:192.168.31.2)),DIRECT
   ```
   > **为什么不用 `suspend=true`**：`[SSID Setting]` 单行不支持 `AND` 组合条件，无法同时区分“同名不同网关的另一套房子”；另外若 iOS Surge 开启了 `include-all-networks`，`suspend=true` 会导致断网，用 `[Rule] AND` + `dns-server=system` 最稳妥。  
   > **搭配前面 `198.19.0.0/16` Fake-IP 错开 + `geosite:cn` 过滤后**：不仅回家不会与 Surge iOS 冲突断流，还可以让手机在家里和出门同时享受下面的 MITM 模组。
3. **免证书去广告模组（`AdBlock.sgmodule`，推荐放第 3 位）**：  
   引用 `AWAvenue-Ads-Rule-Surge.list` + `ruleset.skk.moe/List/domainset/reject.conf`，出门在外时提供与家里旁路由一致的域名级去广告（在杭州家已由旁路由接管并命中时，不重复消耗）。
4. **按需选装 MITM 增强模组（如 `StartUpAds` 国产 App 去开屏 + `iRingo: WeatherKit`）**：  
   * **为什么值得装**：由于回家走的是 `[Rule] DIRECT` 而非 `suspend=true`，哪怕连着家里旁路由，App 去开屏和 WeatherKit 原生天气数据源补全在 Mac/iPhone 上依然**全程生效**。
   * **Mac / iOS 同步提示**：不要用 `#!include` 联动托管配置同步 MITM 证书（部分机场带 10 分钟订阅获取锁时会导致 iOS 拉取失败报 `(null)`、从而无法出现 Mac 生成的 CA 证书）；建议把完整节点与 Mac 生成的 `[MITM] ca-p12` 合并为独立 `.conf` 存入 iCloud Drive，再到 iPhone 的 Surge 安装并信任描述文件（`设置 -> 通用 -> 关于本机 -> 证书信任设置` 开启完全信任）。
   * **排查参考**：若出现刚开启的本地去开屏或天气模组已生效但网银类 App 异常，检查 `[MITM]` 的 `hostname` 切勿填写 `*`，仅保留各模组自带的 `%APPEND%` 精确域名即可。
