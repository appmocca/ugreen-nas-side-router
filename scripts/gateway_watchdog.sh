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
