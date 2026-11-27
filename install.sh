#!/bin/bash

# =========================================================
# Ultimate Network Optimizer
# Version 11.2 - Turbo RAM/CPU/TCP Optimizer + TCPMSS + Full Bugfix
# Author: Parham Pahlevan
# =========================================================

SCRIPT_NAME="Ultimate Network Optimizer"
SCRIPT_VERSION="11.2"
AUTHOR="Parham Pahlevan"

CONFIG_FILE="/etc/network_optimizer.conf"
TCPMSS_CONF="/etc/netopt-tcpmss.conf"
TCPMSS_SCRIPT="/usr/local/sbin/netopt-tcpmss.sh"
TCPMSS_SERVICE="/etc/systemd/system/netopt-tcpmss.service"
TURBO_SCRIPT="/usr/local/sbin/netopt-turbo.sh"
TURBO_SERVICE="/etc/systemd/system/netopt-turbo.service"
SYSTEMD_LIMITS_DROPIN="/etc/systemd/system.conf.d/90-netopt-limits.conf"
LOG_FILE="/var/log/network_optimizer.log"
SYSCTL_D_DIR="/etc/sysctl.d"
RESOLVED_D_DIR="/etc/systemd/resolved.conf.d"
RESOLVED_DROPIN="${RESOLVED_D_DIR}/90-netopt-dns.conf"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'
BOLD='\033[1m'

DISTRO="unknown"
DISTRO_VERSION=""
NETWORK_INTERFACE=""
DEFAULT_MTU=1500
CURRENT_MTU=1500
DNS_SERVERS=("1.1.1.1" "1.0.0.1")

mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"

log_action() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

print_separator() {
    echo -e "${BLUE}------------------------------------------------------------${NC}"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}Error: This script must be run as root!${NC}"
        exit 1
    fi
}

check_requirements() {
    local missing=()
    for cmd in ip awk grep sed date sysctl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo -e "${RED}Missing required commands: ${missing[*]}${NC}"
        exit 1
    fi
}

confirm_action() {
    local message="$1"
    echo -e "${RED}WARNING: $message${NC}"
    read -r -p "Are you sure? (yes/no): " confirm
    [[ "$confirm" =~ ^([yY][eE][sS]|[yY])$ ]]
}

detect_distro() {
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        DISTRO="${ID:-unknown}"
        DISTRO_VERSION="${VERSION_ID:-}"
    elif command -v lsb_release >/dev/null 2>&1; then
        DISTRO=$(lsb_release -si | tr '[:upper:]' '[:lower:]')
        DISTRO_VERSION=$(lsb_release -sr)
    else
        DISTRO="unknown"
        DISTRO_VERSION=""
    fi
}

detect_interface() {
    local iface
    iface=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    if [[ -z "$iface" ]]; then
        iface=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    fi
    if [[ -z "$iface" ]]; then
        iface=$(ip -o link show up 2>/dev/null | awk -F': ' '$2 != "lo" {print $2; exit}' | cut -d'@' -f1)
    fi
    NETWORK_INTERFACE="$iface"
    if [[ -n "$NETWORK_INTERFACE" && -r "/sys/class/net/$NETWORK_INTERFACE/mtu" ]]; then
        DEFAULT_MTU=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo 1500)
        CURRENT_MTU="$DEFAULT_MTU"
    fi
}

_get_ram_mb() {
    awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 1024
}

_get_ram_pages() {
    local kb page_size
    kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 1048576)
    page_size=$(getconf PAGESIZE 2>/dev/null || echo 4096)
    echo $(( (kb * 1024) / page_size ))
}

_get_cpu_cores() {
    nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1
}

_detect_systemd_resolved() {
    command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null
}

_get_live_dns() {
    local dns=""
    if _detect_systemd_resolved; then
        if [[ -n "$NETWORK_INTERFACE" ]]; then
            dns=$(resolvectl dns "$NETWORK_INTERFACE" 2>/dev/null | sed -E 's/^.*:[[:space:]]*//' | xargs)
        fi
        if [[ -z "$dns" ]]; then
            dns=$(resolvectl status 2>/dev/null | awk '/Current DNS Server:|DNS Servers:/ {for(i=3;i<=NF;i++) printf "%s ", $i}' | xargs)
        fi
    fi
    if [[ -z "$dns" && -f /etc/resolv.conf ]]; then
        dns=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ {printf "%s ", $2}' /etc/resolv.conf | xargs)
    fi
    echo "${dns:-None}"
}

save_config() {
    cat > "$CONFIG_FILE" <<EOL
MTU=$CURRENT_MTU
DNS_SERVERS=(${DNS_SERVERS[*]})
NETWORK_INTERFACE="$NETWORK_INTERFACE"
DISTRO="$DISTRO"
DISTRO_VERSION="$DISTRO_VERSION"
EOL
}

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090
        . "$CONFIG_FILE"
        CURRENT_MTU="${MTU:-$CURRENT_MTU}"
    fi
    local live_if
    live_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [[ -n "$live_if" ]] && NETWORK_INTERFACE="$live_if"
}

# ==============================================================
# Ordered, idempotent sysctl.d drop-in helpers
# Priority order:
#   90 = swap | 91 = cpu | 92 = tcpmux | 93 = bbr / fqcodel
#   94 = udp  | 95 = noise | 96 = tfo  | 97 = turbo | 98 = ipv6-disable
# ==============================================================
sysctl_persist() {
    local prio="$1"
    local slug="$2"
    local content="$3"
    rm -f "${SYSCTL_D_DIR}/"*"-netopt-${slug}.conf"
    local file="${SYSCTL_D_DIR}/${prio}-netopt-${slug}.conf"
    {
        echo "# Managed by $SCRIPT_NAME v$SCRIPT_VERSION"
        echo "# Feature: $slug | Generated: $(date)"
        echo "$content"
    } > "$file"
    sysctl --system >/dev/null 2>&1
    log_action "Applied sysctl drop-in: $file"
}

sysctl_unpersist() {
    local slug="$1"
    rm -f "${SYSCTL_D_DIR}/"*"-netopt-${slug}.conf"
    log_action "Removed sysctl drop-in for: $slug"
}

sysctl_unpersist_all() {
    rm -f "${SYSCTL_D_DIR}/"*"-netopt-"*.conf
    if [[ -f /etc/sysctl.d/99-custom.conf ]]; then
        sed -i -E '/^[[:space:]]*net\.ipv4\.tcp_fastopen[[:space:]]*=/d' /etc/sysctl.d/99-custom.conf
        [[ ! -s /etc/sysctl.d/99-custom.conf ]] && rm -f /etc/sysctl.d/99-custom.conf
    fi
    sysctl --system >/dev/null 2>&1
    log_action "Removed all netopt sysctl drop-ins"
}

# ==============================================================
# Accurate Live Status Dashboard
# ==============================================================
show_header() {
    clear
    detect_distro
    detect_interface

    local kernel_ver cpu_cores cpu_gov ram_info swap_info live_mtu live_qdisc live_cc default_qd tfo_val
    local live_dns ipv4_addr ipv6_addr ipv6_sys fw_status icmp_status tcpmss_status tz_now active_profiles

    kernel_ver=$(uname -r)
    cpu_cores=$(_get_cpu_cores)
    cpu_gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "virtual")
    ram_info=$(free -h 2>/dev/null | awk '/^Mem:/ {print $3 " / " $2}')
    swap_info=$(free -h 2>/dev/null | awk '/^Swap:/ {print $3 " / " $2}')

    if [[ -n "$NETWORK_INTERFACE" ]]; then
        live_mtu=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo "unknown")
        CURRENT_MTU="${live_mtu:-$CURRENT_MTU}"
        live_qdisc=$(tc qdisc show dev "$NETWORK_INTERFACE" 2>/dev/null | awk 'NR==1 {print $2}')
        ipv4_addr=$(ip -4 -o addr show dev "$NETWORK_INTERFACE" scope global 2>/dev/null | awk '{print $4; exit}')
        ipv6_addr=$(ip -6 -o addr show dev "$NETWORK_INTERFACE" scope global 2>/dev/null | awk '{print $4; exit}')
    else
        live_mtu="unknown"
        live_qdisc="unknown"
    fi

    live_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    default_qd=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
    tfo_val=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo "0")
    live_dns=$(_get_live_dns)
    tz_now=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || date +%Z)

    # Live TCPMSS Clamping check
    if command -v iptables >/dev/null 2>&1; then
        local tcpmss_rule
        tcpmss_rule=$(iptables -t mangle -S 2>/dev/null | grep -F 'netopt-tcpmss' | head -n1)
        if [[ -n "$tcpmss_rule" ]]; then
            if echo "$tcpmss_rule" | grep -q -- '--clamp-mss-to-pmtu'; then
                tcpmss_status="${GREEN}Auto (PMTU)${NC}"
            else
                local mss_num
                mss_num=$(echo "$tcpmss_rule" | awk '{for(i=1;i<=NF;i++) if($i=="--set-mss"){print $(i+1); exit}}')
                tcpmss_status="${GREEN}Fixed (${mss_num:-?})${NC}"
            fi
        elif iptables -t mangle -S 2>/dev/null | grep -q -- '-j TCPMSS'; then
            tcpmss_status="${YELLOW}External Rule${NC}"
        else
            tcpmss_status="${YELLOW}Disabled${NC}"
        fi
    else
        tcpmss_status="${YELLOW}No iptables${NC}"
    fi

    # Accurate Firewall check
    if command -v ufw >/dev/null 2>&1; then
        local ufw_st
        ufw_st=$(ufw status 2>/dev/null | awk '/^Status:/ {print $2}')
        if [[ "$ufw_st" == "active" ]]; then
            fw_status="${GREEN}UFW Active${NC}"
        else
            fw_status="${YELLOW}UFW Inactive${NC}"
        fi
    elif command -v firewall-cmd >/dev/null 2>&1; then
        local fcmd_st
        fcmd_st=$(firewall-cmd --state 2>/dev/null || echo "not running")
        if [[ "$fcmd_st" == "running" ]]; then
            fw_status="${GREEN}Firewalld Running${NC}"
        else
            fw_status="${YELLOW}Firewalld Stopped${NC}"
        fi
    else
        fw_status="${YELLOW}Not Detected${NC}"
    fi

    # Accurate ICMP check
    local icmp_sys
    icmp_sys=$(sysctl -n net.ipv4.icmp_echo_ignore_all 2>/dev/null || echo 0)
    if [[ "$icmp_sys" == "1" ]] || iptables -L INPUT -n 2>/dev/null | grep -Eq 'icmp.*(DROP|REJECT)|(DROP|REJECT).*icmp'; then
        icmp_status="${RED}Blocked${NC}"
    else
        icmp_status="${GREEN}Allowed${NC}"
    fi

    # Accurate IPv6 check
    local ipv6_all ipv6_if
    ipv6_all=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo "1")
    ipv6_if="0"
    [[ -n "$NETWORK_INTERFACE" ]] && ipv6_if=$(sysctl -n "net.ipv6.conf.${NETWORK_INTERFACE}.disable_ipv6" 2>/dev/null || echo "$ipv6_all")
    if [[ "$ipv6_all" == "1" || "$ipv6_if" == "1" ]]; then
        ipv6_sys="${RED}Disabled${NC}"
    elif [[ -n "$ipv6_addr" ]]; then
        ipv6_sys="${GREEN}Enabled${NC} (${ipv6_addr})"
    else
        ipv6_sys="${YELLOW}Enabled (No Global Addr)${NC}"
    fi

    # Active netopt sysctl profiles
    shopt -s nullglob
    local prof_files=("${SYSCTL_D_DIR}/"*"-netopt-"*.conf)
    shopt -u nullglob
    if [ ${#prof_files[@]} -gt 0 ]; then
        active_profiles=$(for f in "${prof_files[@]}"; do basename "$f" .conf | sed -E 's/^[0-9]+-netopt-//'; done | paste -sd ', ' -)
    else
        active_profiles="None"
    fi

    echo -e "${BLUE}${BOLD}============================================================${NC}"
    echo -e "${CYAN}${BOLD}    ${SCRIPT_NAME} v${SCRIPT_VERSION} - ${AUTHOR}${NC}"
    echo -e "${BLUE}${BOLD}============================================================${NC}"
    echo -e "${YELLOW}OS / Kernel  :${NC} ${BOLD}${DISTRO} ${DISTRO_VERSION}${NC}  |  Kernel: ${BOLD}${kernel_ver}${NC}"
    echo -e "${YELLOW}CPU / RAM    :${NC} ${BOLD}${cpu_cores} Core (${cpu_gov})${NC}  |  RAM: ${BOLD}${ram_info:-?}${NC}  |  Swap: ${BOLD}${swap_info:-?}${NC}"
    echo -e "${YELLOW}Interface    :${NC} ${BOLD}${NETWORK_INTERFACE:-Not found}${NC} (${ipv4_addr:-no IPv4})  |  TZ: ${BOLD}${tz_now}${NC}"
    echo -e "${YELLOW}MTU / Qdisc  :${NC} MTU=${BOLD}${live_mtu}${NC}  |  Live Qdisc=${BOLD}${live_qdisc:-?}${NC} (Default: ${default_qd})"

    if [[ "$live_cc" == "bbr" ]]; then
        echo -e "${YELLOW}TCP Stack    :${NC} CC=${GREEN}${BOLD}bbr${NC}  |  TFO=${BOLD}${tfo_val}${NC}  |  TCPMSS: ${tcpmss_status}"
    else
        echo -e "${YELLOW}TCP Stack    :${NC} CC=${RED}${BOLD}${live_cc}${NC}  |  TFO=${BOLD}${tfo_val}${NC}  |  TCPMSS: ${tcpmss_status}"
    fi

    echo -e "${YELLOW}Live DNS     :${NC} ${BOLD}${live_dns}${NC}"
    echo -e "${YELLOW}IPv6 Status  :${NC} ${ipv6_sys}"
    echo -e "${YELLOW}Security     :${NC} Firewall: ${fw_status}  |  ICMP Ping: ${icmp_status}"
    echo -e "${YELLOW}Active Tuners:${NC} ${CYAN}${active_profiles}${NC}"

    if command -v haproxy >/dev/null 2>&1; then
        if systemctl is-active --quiet haproxy 2>/dev/null; then
            echo -e "${YELLOW}HAProxy      :${NC} ${GREEN}Active${NC}"
        else
            echo -e "${YELLOW}HAProxy      :${NC} ${YELLOW}Installed (Stopped)${NC}"
        fi
    fi
    echo -e "${BLUE}${BOLD}============================================================${NC}"
}

# ==============================================================
# Validation & Connectivity Helpers
# ==============================================================
validate_ip() {
    local ip="$1"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local IFS='.'
        local -a octets=($ip)
        for o in "${octets[@]}"; do
            (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
        done
        return 0
    fi
    if [[ "$ip" =~ ^([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}$ ]] || [[ "$ip" == "::" ]] || [[ "$ip" == "::1" ]]; then
        local stripped="${ip//::/}"
        if (( (${#ip} - ${#stripped}) <= 2 )); then
            return 0
        fi
    fi
    return 1
}

_test_connectivity() {
    ping -c 2 -W 3 1.1.1.1 >/dev/null 2>&1 || ping -c 2 -W 3 8.8.8.8 >/dev/null 2>&1
}

_dns_reachable() {
    local server="$1"
    if command -v dig >/dev/null 2>&1; then
        dig +time=2 +tries=1 @"$server" example.com >/dev/null 2>&1
        return $?
    fi
    if command -v nslookup >/dev/null 2>&1; then
        timeout 3 nslookup example.com "$server" >/dev/null 2>&1
        return $?
    fi
    if [[ "$server" != *:* ]]; then
        timeout 2 bash -c "exec 3<>/dev/tcp/${server}/53" 2>/dev/null
        return $?
    fi
    return 1
}

_remove_mtu_cron_and_service() {
    local target_if="$1"
    if command -v crontab >/dev/null 2>&1; then
        local current_cron
        current_cron=$(crontab -l 2>/dev/null || true)
        if echo "$current_cron" | grep -qE "link set.*mtu.*dev[[:space:]]+${target_if}|link set dev[[:space:]]+${target_if}.*mtu"; then
            echo "$current_cron" | grep -vE "link set.*mtu.*dev[[:space:]]+${target_if}|link set dev[[:space:]]+${target_if}.*mtu" | crontab - 2>/dev/null || true
        fi
    fi
    if [[ -f /etc/systemd/system/netopt-mtu.service ]]; then
        systemctl disable --now netopt-mtu.service 2>/dev/null || true
        rm -f /etc/systemd/system/netopt-mtu.service
        systemctl daemon-reload 2>/dev/null || true
    fi
}

# ==============================================================
# 1) Install BBR Optimization (BBR + fq, RAM-scaled)
# ==============================================================
install_bbr() {
    echo -e "\n${YELLOW}Installing BBR Optimization (BBR + fq, RAM-aware)...${NC}"
    print_separator

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}Kernel does not support BBR (tcp_bbr unavailable). Aborting.${NC}"
        return 1
    fi

    sysctl_unpersist "fqcodel"

    local ram_mb max_buf somax syn_bl netdev_bl tw_buckets
    ram_mb=$(_get_ram_mb)
    if (( ram_mb <= 1536 )); then
        max_buf=16777216; somax=16384; syn_bl=8192; netdev_bl=5000; tw_buckets=131072
    elif (( ram_mb <= 4096 )); then
        max_buf=33554432; somax=32768; syn_bl=16384; netdev_bl=16384; tw_buckets=262144
    else
        max_buf=67108864; somax=65535; syn_bl=32768; netdev_bl=32768; tw_buckets=524288
    fi

    local content
    content=$(cat <<EOT
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 6
net.core.somaxconn = ${somax}
net.ipv4.tcp_max_syn_backlog = ${syn_bl}
net.core.netdev_max_backlog = ${netdev_bl}
net.ipv4.tcp_max_tw_buckets = ${tw_buckets}
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_rmem = 4096 131072 ${max_buf}
net.ipv4.tcp_wmem = 4096 65536 ${max_buf}
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}
EOT
)
    sysctl_persist "93" "bbr" "$content"
    [[ -n "$NETWORK_INTERFACE" ]] && tc qdisc replace dev "$NETWORK_INTERFACE" root fq 2>/dev/null || true

    local cc qd
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    echo -e "${GREEN}BBR profile applied (RAM tier: ${ram_mb}MB | max_buf: $((max_buf/1048576))MB).${NC}"
    echo -e "${GREEN}Active: congestion_control=${cc} | default_qdisc=${qd}${NC}"
}

# ==============================================================
# 2) BBR + fq_codel (High-Throughput / Anti-Bufferbloat, RAM-aware)
# ==============================================================
bbr_fq_codel() {
    echo -e "\n${YELLOW}Applying BBR + fq_codel High-Throughput Profile (RAM-aware)...${NC}"
    print_separator

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq_codel 2>/dev/null || true
    modprobe nf_conntrack 2>/dev/null || true
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}Kernel does not support BBR. Aborting.${NC}"
        return 1
    fi

    sysctl_unpersist "bbr"

    local ram_mb pages max_buf ct_max ct_hash somax
    ram_mb=$(_get_ram_mb)
    pages=$(_get_ram_pages)

    local tcp_min=$(( pages * 10 / 100 ))
    local tcp_press=$(( pages * 18 / 100 ))
    local tcp_max=$(( pages * 25 / 100 ))

    if (( ram_mb <= 1536 )); then
        max_buf=16777216; ct_max=131072; ct_hash=32768; somax=16384
    elif (( ram_mb <= 4096 )); then
        max_buf=33554432; ct_max=262144; ct_hash=65536; somax=32768
    else
        max_buf=67108864; ct_max=524288; ct_hash=131072; somax=65535
    fi

    if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
        echo "$ct_hash" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
    fi

    local content
    content=$(cat <<EOT
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq_codel
net.ipv4.tcp_rmem = 4096 131072 ${max_buf}
net.ipv4.tcp_wmem = 4096 65536 ${max_buf}
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}
net.ipv4.tcp_mem = ${tcp_min} ${tcp_press} ${tcp_max}
net.netfilter.nf_conntrack_max = ${ct_max}
net.ipv4.ip_local_port_range = 10240 65535
net.core.somaxconn = ${somax}
net.ipv4.tcp_max_syn_backlog = ${somax}
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_mtu_probing = 1
fs.file-max = 2097152
EOT
)
    sysctl_persist "93" "fqcodel" "$content"
    [[ -n "$NETWORK_INTERFACE" ]] && tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null || true

    if ! grep -q "# netopt soft nofile" /etc/security/limits.conf 2>/dev/null; then
        cat >> /etc/security/limits.conf <<EOT
# netopt soft nofile - start
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
# netopt soft nofile - end
EOT
    fi
    echo -e "${GREEN}BBR + fq_codel applied (RAM tier: ${ram_mb}MB | conntrack_max=${ct_max} | max_buf=$((max_buf/1048576))MB).${NC}"
}

# ==============================================================
# 3) Uninstall BBR
# ==============================================================
uninstall_bbr() {
    echo -e "\n${YELLOW}Uninstalling BBR profiles and restoring cubic...${NC}"
    print_separator

    sysctl_unpersist "bbr"
    sysctl_unpersist "fqcodel"

    if grep -q "# BBR Optimization - Added by $SCRIPT_NAME" /etc/sysctl.conf 2>/dev/null; then
        sed -i "/# BBR Optimization - Added by $SCRIPT_NAME/,/net.core.wmem_max=/d" /etc/sysctl.conf
    fi
    sed -i '/# netopt soft nofile - start/,/# netopt soft nofile - end/d' /etc/security/limits.conf 2>/dev/null || true

    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 || true
    [[ -n "$NETWORK_INTERFACE" ]] && tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null || true
    sysctl --system >/dev/null 2>&1 || true

    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    echo -e "${GREEN}BBR removed. Current congestion control: ${cc}${NC}"
}

# ==============================================================
# 4) UDP Packet-Loss / Drop Optimizer (RAM-aware)
# ==============================================================
udp_optimizer() {
    echo -e "\n${YELLOW}UDP Packet-Loss / Drop Optimizer (RAM-aware)${NC}"
    print_separator
    echo -e "${BLUE}Tunes kernel UDP memory thresholds, socket buffers, NAPI budget, and NIC RX ring${NC}"
    echo -e "${BLUE}to reduce OS-level UDP packet drops (WireGuard / QUIC / Hysteria / UDP tunnels).${NC}"
    print_separator

    local ram_mb pages max_buf def_buf min_buf backlog
    ram_mb=$(_get_ram_mb)
    pages=$(_get_ram_pages)

    local udp_min=$(( pages * 8 / 100 ))
    local udp_press=$(( pages * 14 / 100 ))
    local udp_max=$(( pages * 20 / 100 ))

    if (( ram_mb <= 1536 )); then
        max_buf=16777216; def_buf=524288; min_buf=65536; backlog=32768
    elif (( ram_mb <= 4096 )); then
        max_buf=33554432; def_buf=1048576; min_buf=131072; backlog=100000
    else
        max_buf=67108864; def_buf=2097152; min_buf=131072; backlog=250000
    fi

    local content
    content=$(cat <<EOT
net.ipv4.udp_mem = ${udp_min} ${udp_press} ${udp_max}
net.ipv4.udp_rmem_min = ${min_buf}
net.ipv4.udp_wmem_min = ${min_buf}
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}
net.core.rmem_default = ${def_buf}
net.core.wmem_default = ${def_buf}
net.core.netdev_max_backlog = ${backlog}
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
EOT
)
    sysctl_persist "94" "udp" "$content"

    if [[ -n "$NETWORK_INTERFACE" ]] && command -v ethtool >/dev/null 2>&1; then
        local max_rx
        max_rx=$(ethtool -g "$NETWORK_INTERFACE" 2>/dev/null | awk '/Pre-set maximums:/{f=1; next} f && /^RX:/{print $2; exit}')
        if [[ -n "$max_rx" && "$max_rx" =~ ^[0-9]+$ && "$max_rx" -gt 0 ]]; then
            ethtool -G "$NETWORK_INTERFACE" rx "$max_rx" 2>/dev/null && \
                echo -e "${GREEN}RX ring buffer raised to driver max ($max_rx) on $NETWORK_INTERFACE.${NC}"
        fi
    fi

    echo -e "${GREEN}UDP optimizer applied (RAM tier: ${ram_mb}MB | max_buf=$((max_buf/1048576))MB | def_buf=$((def_buf/1024))KB).${NC}"
    local udp_stats
    udp_stats=$(awk '/^Udp:/ {line=$0} END{print line}' /proc/net/snmp 2>/dev/null)
    echo -e "${YELLOW}Current /proc/net/snmp baseline (check RcvbufErrors over time):${NC}"
    echo "  $udp_stats"
}

# ==============================================================
# 5) TCP Noise Fixer (Reordering / Jitter / RACK-TLP)
# ==============================================================
tcp_noise_fixer() {
    echo -e "\n${YELLOW}TCP Noise / Reordering / Jitter Fixer${NC}"
    echo -e "${BLUE}Enables RACK-TLP, F-RTO, DSACK, and higher reordering tolerance for noisy links/tunnels.${NC}"
    print_separator

    local content
    content=$(cat <<'EOT'
net.ipv4.tcp_reordering = 8
net.ipv4.tcp_max_reordering = 300
net.ipv4.tcp_recovery = 1
net.ipv4.tcp_frto = 2
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_retries2 = 10
net.ipv4.tcp_syn_retries = 5
net.ipv4.tcp_synack_retries = 4
net.ipv4.tcp_orphan_retries = 2
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_moderate_rcvbuf = 1
EOT
)
    sysctl_persist "95" "noise" "$content"
    echo -e "${GREEN}TCP noise & reordering profile applied and persisted.${NC}"
}

# ==============================================================
# 6) TCP Fast Open (Mode 3: Client + Server)
# ==============================================================
tcp_fastopen_enable() {
    echo -e "\n${YELLOW}Enabling TCP Fast Open (mode 3: client + server)...${NC}"
    print_separator

    sysctl_persist "96" "tfo" "net.ipv4.tcp_fastopen = 3"
    sysctl -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1 || true

    local live
    live=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null)
    if [[ "$live" == "3" ]]; then
        echo -e "${GREEN}TCP Fast Open is active: net.ipv4.tcp_fastopen = 3 (persisted).${NC}"
    else
        echo -e "${RED}TCP Fast Open did NOT apply - kernel reports: ${live:-unknown}${NC}"
        echo -e "${YELLOW}Some container kernels (e.g. OpenVZ) restrict TFO.${NC}"
    fi
}

# ==============================================================
# 7) TCP MUX Configuration (Enhanced + Low-Latency)
# ==============================================================
configure_tcp_mux() {
    echo -e "\n${YELLOW}Configuring TCP MUX with low-latency & stability tuning...${NC}"
    print_separator

    local mux_config="/etc/tcp_mux.conf"
    cat > "$mux_config" <<'EOT'
# TCP MUX Config - Enhanced
remote_addr = "0.0.0.0:3080"
transport = "tcpmux"
token = "your_token"
connection_pool = 8
keepalive_period = 45
dial_timeout = 10
retry_interval = 3
nodelay = true
mux_version = 1
mux_framesize = 32768
mux_recievebuffer = 4194304
mux_streambuffer = 65536
heartbeat = 30
channel_size = 2048
mux_con = 8
EOT

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true

    local cc="cubic"
    sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr && cc="bbr"

    local ram_mb max_buf
    ram_mb=$(_get_ram_mb)
    if (( ram_mb <= 1536 )); then max_buf=16777216; else max_buf=33554432; fi

    local content
    content=$(cat <<EOT
net.ipv4.tcp_congestion_control = ${cc}
net.core.default_qdisc = fq
net.ipv4.tcp_rmem = 4096 131072 ${max_buf}
net.ipv4.tcp_wmem = 4096 65536 ${max_buf}
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_max_syn_backlog = 16384
net.core.somaxconn = 32768
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_keepalive_time = 60
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 5
EOT
)
    sysctl_persist "92" "tcpmux" "$content"
    [[ -n "$NETWORK_INTERFACE" ]] && tc qdisc replace dev "$NETWORK_INTERFACE" root fq 2>/dev/null || true

    echo -e "${GREEN}TCP MUX config saved to $mux_config and kernel tuning persisted (CC=${cc}, autocorking=0, lowat=16KB).${NC}"
}

# ==============================================================
# 8) CPU & Network Optimizer Suite
# ==============================================================
cpu_optimizer() {
    _cpu_install_prereqs() {
        echo -e "${YELLOW}Installing prerequisites (ethtool, irqbalance, curl)...${NC}"
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y && apt-get install -y ethtool irqbalance curl
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y ethtool irqbalance curl
        elif command -v yum >/dev/null 2>&1; then
            yum install -y ethtool irqbalance curl
        fi
    }

    _cpu_persist_nic_service() {
        local IF="$NETWORK_INTERFACE"
        [[ -z "$IF" ]] && { echo -e "${RED}Interface not detected.${NC}"; return 1; }
        local ethtool_bin ip_bin
        ethtool_bin=$(command -v ethtool || echo /sbin/ethtool)
        ip_bin=$(command -v ip || echo /sbin/ip)

        cat > /usr/local/sbin/netopt-cpu-nic.sh <<EOF
#!/bin/bash
$ethtool_bin -K $IF gro on gso on tso on 2>/dev/null || true
$ip_bin link set dev $IF txqueuelen 2500 2>/dev/null || true
EOF
        chmod +x /usr/local/sbin/netopt-cpu-nic.sh

        cat > /etc/systemd/system/netopt-cpu.service <<'EOF'
[Unit]
Description=Ultimate Network Optimizer NIC Offload & Queue Tuning
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/netopt-cpu-nic.sh

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now netopt-cpu.service 2>/dev/null || /usr/local/sbin/netopt-cpu-nic.sh
        echo -e "${GREEN}NIC offloads (GRO/GSO/TSO ON for lower CPU load) & txqueuelen=2500 applied & persisted.${NC}"
    }

    _cpu_irqbalance() {
        if command -v irqbalance >/dev/null 2>&1; then
            systemctl enable --now irqbalance 2>/dev/null || true
            echo -e "${GREEN}irqbalance enabled and started.${NC}"
        else
            echo -e "${YELLOW}irqbalance not installed.${NC}"
        fi
    }

    _cpu_qdisc() {
        local IF="$NETWORK_INTERFACE"
        [[ -z "$IF" ]] && return 1
        modprobe sch_cake 2>/dev/null || true
        if tc qdisc replace dev "$IF" root cake besteffort nat 2>/dev/null; then
            echo -e "${GREEN}CAKE qdisc applied on $IF.${NC}"
        else
            tc qdisc replace dev "$IF" root fq_codel 2>/dev/null && \
                echo -e "${YELLOW}sch_cake unavailable on this kernel; applied fq_codel on $IF instead.${NC}"
        fi
    }

    _cpu_sysctl_core() {
        local ram_mb pages min_free max_buf cc="cubic"
        ram_mb=$(_get_ram_mb)
        pages=$(_get_ram_pages)
        modprobe tcp_bbr 2>/dev/null || true
        sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr && cc="bbr"

        if (( ram_mb <= 1536 )); then
            min_free=32768; max_buf=16777216
        elif (( ram_mb <= 4096 )); then
            min_free=65536; max_buf=33554432
        else
            min_free=131072; max_buf=67108864
        fi

        local t_min=$(( pages * 10 / 100 ))
        local t_pr=$(( pages * 18 / 100 ))
        local t_max=$(( pages * 25 / 100 ))

        local content
        content=$(cat <<EOT
fs.file-max = 2097152
fs.nr_open = 2097152
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288
vm.swappiness = 10
vm.dirty_ratio = 15
vm.dirty_background_ratio = 5
vm.min_free_kbytes = ${min_free}
vm.vfs_cache_pressure = 50
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 32768
net.core.dev_weight = 64
net.core.default_qdisc = fq
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}
net.core.optmem_max = 65536
net.ipv4.ip_forward = 1
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_mem = ${t_min} ${t_pr} ${t_max}
net.ipv4.udp_mem = ${t_min} ${t_pr} ${t_max}
net.ipv4.tcp_rmem = 4096 131072 ${max_buf}
net.ipv4.tcp_wmem = 4096 65536 ${max_buf}
net.ipv4.udp_rmem_min = 65536
net.ipv4.udp_wmem_min = 65536
net.ipv4.tcp_congestion_control = ${cc}
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_frto = 2
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_recovery = 1
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_keepalive_time = 180
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_keepalive_intvl = 20
net.ipv4.tcp_max_syn_backlog = 32768
net.ipv4.tcp_max_tw_buckets = 262144
net.ipv4.tcp_max_orphans = 32768
net.ipv4.tcp_retries1 = 3
net.ipv4.tcp_retries2 = 10
net.ipv4.tcp_syn_retries = 5
net.ipv4.tcp_synack_retries = 4
net.ipv4.tcp_orphan_retries = 2
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
EOT
)
        sysctl_persist "91" "cpu" "$content"
        echo -e "${GREEN}CPU & kernel sysctl optimization applied (CC=${cc}, RAM tier=${ram_mb}MB).${NC}"
    }

    _cpu_uninstall() {
        sysctl_unpersist "cpu"
        sysctl_unpersist "cpu-advanced"
        systemctl disable --now netopt-cpu.service 2>/dev/null || true
        rm -f /etc/systemd/system/netopt-cpu.service /usr/local/sbin/netopt-cpu-nic.sh
        systemctl daemon-reload 2>/dev/null || true
        if [[ -n "$NETWORK_INTERFACE" ]]; then
            tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null || true
            ip link set dev "$NETWORK_INTERFACE" txqueuelen 1000 2>/dev/null || true
        fi
        systemctl disable --now irqbalance 2>/dev/null || true
        sysctl --system >/dev/null 2>&1 || true
        echo -e "${GREEN}CPU Optimizer changes removed.${NC}"
    }

    while true; do
        clear
        echo -e "${BLUE}===========================================${NC}"
        echo -e "${GREEN}${BOLD}      CPU & Network Optimizer Suite${NC}"
        echo -e "${BLUE}===========================================${NC}"
        echo "1) Full CPU & Network Optimization (Recommended)"
        echo "2) Sysctl Tuning Only (RAM-aware)"
        echo "3) NIC Offloads + txqueuelen + irqbalance Only"
        echo "4) Apply CAKE / fq_codel Qdisc"
        echo "5) Uninstall CPU Optimizer Changes"
        echo "6) Back to Main Menu"
        echo -e "${BLUE}===========================================${NC}"
        read -r -p "Choose an option [1-6]: " c_choice
        case "$c_choice" in
            1)
                _cpu_install_prereqs
                _cpu_persist_nic_service
                _cpu_irqbalance
                _cpu_sysctl_core
                _cpu_qdisc
                read -r -p "Press [Enter] to continue..."
                ;;
            2) _cpu_sysctl_core; read -r -p "Press [Enter] to continue..." ;;
            3) _cpu_install_prereqs; _cpu_persist_nic_service; _cpu_irqbalance; read -r -p "Press [Enter] to continue..." ;;
            4) _cpu_qdisc; read -r -p "Press [Enter] to continue..." ;;
            5) _cpu_uninstall; read -r -p "Press [Enter] to continue..." ;;
            6) return 0 ;;
            *) echo -e "${RED}Invalid option.${NC}"; sleep 1 ;;
        esac
    done
}

# ==============================================================
# 9) NEW: Turbo RAM + CPU + TCP Optimizer (Max Speed, Low Ping, Zero-Loss)
# ==============================================================
_turbo_remove() {
    sysctl_unpersist "turbo"
    systemctl disable --now netopt-turbo.service 2>/dev/null || true
    rm -f "$TURBO_SERVICE" "$TURBO_SCRIPT" "$SYSTEMD_LIMITS_DROPIN"
    sed -i '/# netopt turbo limits - start/,/# netopt turbo limits - end/d' /etc/security/limits.conf 2>/dev/null || true

    if [[ -n "$NETWORK_INTERFACE" ]]; then
        local q
        for q in /sys/class/net/"$NETWORK_INTERFACE"/queues/rx-*/rps_cpus; do
            [[ -w "$q" ]] && echo 0 > "$q" 2>/dev/null || true
        done
        for q in /sys/class/net/"$NETWORK_INTERFACE"/queues/rx-*/rps_flow_cnt; do
            [[ -w "$q" ]] && echo 0 > "$q" 2>/dev/null || true
        done
        ip link set dev "$NETWORK_INTERFACE" txqueuelen 1000 2>/dev/null || true
    fi
    systemctl daemon-reload 2>/dev/null || true
    sysctl --system >/dev/null 2>&1 || true
    log_action "Turbo RAM+CPU+TCP profile removed"
}

_turbo_apply() {
    echo -e "\n${YELLOW}Applying Turbo RAM + CPU + TCP Optimizer (Max Speed, Zero-Loss, Low Ping)...${NC}"
    print_separator

    local ram_mb pages cpus cc="cubic"
    ram_mb=$(_get_ram_mb)
    pages=$(_get_ram_pages)
    cpus=$(_get_cpu_cores)

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    modprobe nf_conntrack 2>/dev/null || true
    sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr && cc="bbr"

    # Remove overlapping lower-priority base profiles so values stay unified
    sysctl_unpersist "bbr"
    sysctl_unpersist "fqcodel"
    sysctl_unpersist "cpu"

    local min_free max_buf def_buf somax syn_bl netdev_bl tw_buckets ct_max ct_hash busy_us=0 txq=2500
    if (( ram_mb <= 1536 )); then
        min_free=32768; max_buf=16777216; def_buf=262144
        somax=32768; syn_bl=16384; netdev_bl=16384; tw_buckets=131072
        ct_max=131072; ct_hash=32768; txq=2500
    elif (( ram_mb <= 4096 )); then
        min_free=65536; max_buf=33554432; def_buf=524288
        somax=65535; syn_bl=32768; netdev_bl=65535; tw_buckets=262144
        ct_max=262144; ct_hash=65536; txq=4096
    else
        min_free=131072; max_buf=67108864; def_buf=1048576
        somax=65535; syn_bl=65535; netdev_bl=250000; tw_buckets=524288
        ct_max=524288; ct_hash=131072; txq=4096
    fi

    # Enable low-latency busy polling only on multi-core servers
    if (( cpus >= 2 )); then
        busy_us=50
    fi

    local t_min=$(( pages * 10 / 100 ))
    local t_pr=$(( pages * 18 / 100 ))
    local t_max=$(( pages * 25 / 100 ))

    if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
        echo "$ct_hash" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
    fi

    local ct_block=""
    if [[ -e /proc/sys/net/netfilter/nf_conntrack_max ]]; then
        ct_block="net.netfilter.nf_conntrack_max = ${ct_max}
net.netfilter.nf_conntrack_tcp_timeout_established = 1800
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30"
    fi

    local content
    content=$(cat <<EOT
# --- RAM & Virtual Memory (Zero-Stall / Atomic sk_buff Safety) ---
vm.swappiness = 1
vm.dirty_background_ratio = 3
vm.dirty_ratio = 10
vm.vfs_cache_pressure = 50
vm.min_free_kbytes = ${min_free}
vm.zone_reclaim_mode = 0

# --- File Descriptors & System Capacity ---
fs.file-max = 2097152
fs.nr_open = 2097152
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288

# --- CPU / SoftIRQ / NIC Queue Processing ---
net.core.netdev_max_backlog = ${netdev_bl}
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
net.core.dev_weight = 64
net.core.busy_read = ${busy_us}
net.core.busy_poll = ${busy_us}
net.core.somaxconn = ${somax}
net.core.optmem_max = 65536
net.core.rmem_default = ${def_buf}
net.core.wmem_default = ${def_buf}
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}

# --- TCP Ultra-Throughput, Low-Ping & Zero-Loss Stack ---
net.ipv4.ip_forward = 1
net.ipv4.tcp_congestion_control = ${cc}
net.core.default_qdisc = fq
net.ipv4.tcp_rmem = 4096 131072 ${max_buf}
net.ipv4.tcp_wmem = 4096 65536 ${max_buf}
net.ipv4.tcp_mem = ${t_min} ${t_pr} ${t_max}
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_recovery = 1
net.ipv4.tcp_frto = 2
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_reordering = 8
net.ipv4.tcp_max_reordering = 300
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_max_syn_backlog = ${syn_bl}
net.ipv4.tcp_max_tw_buckets = ${tw_buckets}
net.ipv4.tcp_max_orphans = 65536
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_retries2 = 10
net.ipv4.tcp_syn_retries = 5
net.ipv4.tcp_synack_retries = 4
net.ipv4.tcp_orphan_retries = 2
${ct_block}
EOT
)
    sysctl_persist "97" "turbo" "$content"

    # System-wide FD limits (PAM + systemd services)
    if ! grep -q "# netopt turbo limits - start" /etc/security/limits.conf 2>/dev/null; then
        cat >> /etc/security/limits.conf <<'EOT'
# netopt turbo limits - start
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
# netopt turbo limits - end
EOT
    fi
    mkdir -p /etc/systemd/system.conf.d
    cat > "$SYSTEMD_LIMITS_DROPIN" <<'EOT'
[Manager]
DefaultLimitNOFILE=1048576
EOT

    # Hardware/NIC/CPU persistent runtime tuner (Governor + RPS/RFS + Ring Buffers + Offloads + fq)
    mkdir -p /usr/local/sbin
    cat > "$TURBO_SCRIPT" <<EOF
#!/bin/bash
set -u

IF="${NETWORK_INTERFACE}"
TXQ="${txq}"

# 1. CPU Performance Governor (eliminates frequency-ramp ping spikes)
for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [[ -w "\$gov" ]] && echo performance > "\$gov" 2>/dev/null || true
done

[[ -n "\$IF" && -d "/sys/class/net/\$IF" ]] || exit 0

# 2. Live fq qdisc & txqueuelen
tc qdisc replace dev "\$IF" root fq 2>/dev/null || true
ip link set dev "\$IF" txqueuelen "\$TXQ" 2>/dev/null || true

# 3. NIC Offloads & Maximum RX/TX Ring Buffers
if command -v ethtool >/dev/null 2>&1; then
    ethtool -K "\$IF" gro on gso on tso on rx on tx on 2>/dev/null || true
    max_rx=\$(ethtool -g "\$IF" 2>/dev/null | awk '/Pre-set maximums:/{f=1; next} f && /^RX:/{print \$2; exit}')
    max_tx=\$(ethtool -g "\$IF" 2>/dev/null | awk '/Pre-set maximums:/{f=1; next} f && /^TX:/{print \$2; exit}')
    [[ "\$max_rx" =~ ^[0-9]+\$ && "\$max_rx" -gt 0 ]] && ethtool -G "\$IF" rx "\$max_rx" 2>/dev/null || true
    [[ "\$max_tx" =~ ^[0-9]+\$ && "\$max_tx" -gt 0 ]] && ethtool -G "\$IF" tx "\$max_tx" 2>/dev/null || true
fi

# 4. Multi-Core RPS / RFS (spreads packet processing across all CPU cores)
cpus=\$(nproc 2>/dev/null || echo 1)
if (( cpus > 1 )); then
    build_mask() {
        local n="\$1" mask="" rem
        while (( n > 0 )); do
            if (( n >= 32 )); then
                mask="\${mask:+\${mask},}ffffffff"
                n=\$(( n - 32 ))
            else
                rem=\$(( (1 << n) - 1 ))
                mask="\$(printf '%x' "\$rem")\${mask:+,\${mask}}"
                n=0
            fi
        done
        echo "\${mask:-1}"
    }
    rps_mask=\$(build_mask "\$cpus")
    total_flows=32768
    [[ -w /proc/sys/net/core/rps_sock_flow_entries ]] && echo "\$total_flows" > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null || true

    rx_count=0
    for q in /sys/class/net/"\$IF"/queues/rx-*; do
        [[ -d "\$q" ]] && ((rx_count++))
    done
    (( rx_count > 0 )) || rx_count=1
    per_q=\$(( total_flows / rx_count ))

    for q in /sys/class/net/"\$IF"/queues/rx-*; do
        [[ -w "\$q/rps_cpus" ]] && echo "\$rps_mask" > "\$q/rps_cpus" 2>/dev/null || true
        [[ -w "\$q/rps_flow_cnt" ]] && echo "\$per_q" > "\$q/rps_flow_cnt" 2>/dev/null || true
    done
fi
EOF
    chmod +x "$TURBO_SCRIPT"

    cat > "$TURBO_SERVICE" <<EOF
[Unit]
Description=Ultimate Network Optimizer Turbo RAM/CPU/TCP Runtime Tuning
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${TURBO_SCRIPT}

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable --now netopt-turbo.service >/dev/null 2>&1 || "$TURBO_SCRIPT"

    if command -v irqbalance >/dev/null 2>&1; then
        systemctl enable --now irqbalance >/dev/null 2>&1 || true
    fi

    echo -e "${GREEN}${BOLD}Turbo RAM + CPU + TCP Optimizer applied & persisted!${NC}"
    _turbo_verify
}

_turbo_verify() {
    echo -e "\n${CYAN}${BOLD}--- Live Verification ---${NC}"
    local cc qd lowat cork swap_v min_f rps_v gov_v ring_rx
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qd=$(tc qdisc show dev "$NETWORK_INTERFACE" 2>/dev/null | awk 'NR==1 {print $2}')
    lowat=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null)
    cork=$(sysctl -n net.ipv4.tcp_autocorking 2>/dev/null)
    swap_v=$(sysctl -n vm.swappiness 2>/dev/null)
    min_f=$(sysctl -n vm.min_free_kbytes 2>/dev/null)
    gov_v=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "virtualized/N/A")
    rps_v=$(cat "/sys/class/net/${NETWORK_INTERFACE}/queues/rx-0/rps_cpus" 2>/dev/null || echo "N/A")
    ring_rx=$(command -v ethtool >/dev/null 2>&1 && ethtool -g "$NETWORK_INTERFACE" 2>/dev/null | awk '/Current hardware settings:/{f=1; next} f && /^RX:/{print $2; exit}' || echo "N/A")

    echo -e "  TCP Stack  : CC=${GREEN}${cc}${NC} | Live Qdisc=${GREEN}${qd:-?}${NC} | notsent_lowat=${BOLD}${lowat}${NC} | autocorking=${BOLD}${cork}${NC}"
    echo -e "  RAM Tuning : swappiness=${BOLD}${swap_v}${NC} | min_free_kbytes=${BOLD}${min_f}${NC} | max_buf=${BOLD}$(( $(sysctl -n net.core.rmem_max 2>/dev/null || echo 0) / 1048576 ))MB${NC}"
    echo -e "  CPU / NIC  : Cores=${BOLD}$(_get_cpu_cores)${NC} | Governor=${BOLD}${gov_v}${NC} | RPS Mask=${BOLD}${rps_v}${NC} | RX Ring=${BOLD}${ring_rx:-N/A}${NC}"
    echo -e "  Systemd    : netopt-turbo.service = ${GREEN}$(systemctl is-active netopt-turbo.service 2>/dev/null || echo inactive)${NC}"
}

turbo_ram_cpu_tcp() {
    while true; do
        clear
        echo -e "${BLUE}============================================================${NC}"
        echo -e "${GREEN}${BOLD}   Turbo RAM + CPU + TCP Optimizer (Zero-Loss & Low-Ping)${NC}"
        echo -e "${BLUE}============================================================${NC}"
        echo -e "${YELLOW}Hardware:${NC} $(_get_cpu_cores) CPU Core(s) | $(_get_ram_mb) MB RAM | NIC: ${NETWORK_INTERFACE:-?}"
        if [[ -f "${SYSCTL_D_DIR}/97-netopt-turbo.conf" ]]; then
            echo -e "${YELLOW}Status  :${NC} ${GREEN}ACTIVE (Persisted)${NC}"
        else
            echo -e "${YELLOW}Status  :${NC} ${YELLOW}Not Applied${NC}"
        fi
        print_separator
        echo "1) Apply Turbo RAM + CPU + TCP Profile (Recommended)"
        echo "2) Verify Live RAM / CPU / TCP / NIC Metrics"
        echo "3) Remove Turbo Profile & Restore Defaults"
        echo "4) Back to Main Menu"
        print_separator

        read -r -p "Choose an option [1-4]: " t_choice
        case "$t_choice" in
            1) _turbo_apply; read -r -p "Press [Enter] to continue..." ;;
            2) _turbo_verify; read -r -p "Press [Enter] to continue..." ;;
            3)
                _turbo_remove
                echo -e "${GREEN}Turbo profile removed.${NC}"
                read -r -p "Press [Enter] to continue..."
                ;;
            4) return 0 ;;
            *) echo -e "${RED}Invalid option.${NC}"; sleep 1 ;;
        esac
    done
}

# ==============================================================
# 10) Configure Custom MTU (Safe Netplan / NM / Interfaces)
# ==============================================================
configure_mtu() {
    local new_mtu="$1"
    if [[ -z "$NETWORK_INTERFACE" ]]; then
        echo -e "${RED}No active network interface detected.${NC}"
        return 1
    fi
    local old_mtu
    old_mtu=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo "$DEFAULT_MTU")
    if [[ ! "$new_mtu" =~ ^[0-9]+$ ]] || (( new_mtu < 576 || new_mtu > 9000 )); then
        echo -e "${RED}Invalid MTU (must be 576-9000).${NC}"
        return 1
    fi

    if ! ip link set dev "$NETWORK_INTERFACE" mtu "$new_mtu"; then
        echo -e "${RED}Failed to apply runtime MTU!${NC}"
        return 1
    fi
    if ! _test_connectivity; then
        echo -e "${RED}Connectivity check failed at MTU=$new_mtu! Rolling back to $old_mtu...${NC}"
        ip link set dev "$NETWORK_INTERFACE" mtu "$old_mtu"
        return 1
    fi

    _remove_mtu_cron_and_service "$NETWORK_INTERFACE"

    local config_applied=false

    if [[ -d /etc/netplan ]] && command -v netplan >/dev/null 2>&1; then
        local f
        f=$(grep -rl "$NETWORK_INTERFACE:" /etc/netplan/*.yaml 2>/dev/null | head -n1)
        if [[ -f "$f" ]]; then
            local bak="${f}.netopt.bak"
            cp "$f" "$bak"
            awk -v iface="$NETWORK_INTERFACE" -v mtu="$new_mtu" '
            BEGIN { in_if=0; done_mtu=0; indent="" }
            {
                if ($0 ~ "^[[:space:]]*" iface ":") {
                    in_if=1
                    match($0, /^[[:space:]]*/)
                    base_len=RLENGTH
                    indent=substr($0, 1, base_len) "  "
                    print
                    next
                }
                if (in_if) {
                    match($0, /^[[:space:]]*/)
                    if ($0 !~ /^[[:space:]]*$/ && $0 !~ /^[[:space:]]*#/ && RLENGTH <= base_len) {
                        if (!done_mtu) { print indent "mtu: " mtu; done_mtu=1 }
                        in_if=0
                    } else if ($0 ~ /^[[:space:]]*mtu:[[:space:]]*/) {
                        sub(/mtu:[[:space:]]*[0-9]+/, "mtu: " mtu)
                        done_mtu=1
                        print
                        next
                    }
                }
                print
            }
            END { if (in_if && !done_mtu) print indent "mtu: " mtu }
            ' "$bak" > "$f"

            if netplan generate >/dev/null 2>&1 && netplan apply >/dev/null 2>&1; then
                rm -f "$bak"
                config_applied=true
            else
                echo -e "${YELLOW}Netplan validation failed; restoring original YAML.${NC}"
                mv "$bak" "$f"
            fi
        fi
    fi

    if [[ "$config_applied" == false ]] && command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        local con_name
        con_name=$(nmcli -g GENERAL.CONNECTION dev show "$NETWORK_INTERFACE" 2>/dev/null | head -n1)
        if [[ -n "$con_name" && "$con_name" != "--" ]]; then
            if nmcli con mod "$con_name" 802-3-ethernet.mtu "$new_mtu" 2>/dev/null; then
                nmcli con up "$con_name" >/dev/null 2>&1 || true
                config_applied=true
            fi
        fi
    fi

    if [[ "$config_applied" == false && -f /etc/network/interfaces ]]; then
        if grep -qE "^[[:space:]]*iface[[:space:]]+${NETWORK_INTERFACE}[[:space:]]+inet" /etc/network/interfaces; then
            local bak="/etc/network/interfaces.netopt.bak"
            cp /etc/network/interfaces "$bak"
            awk -v iface="$NETWORK_INTERFACE" -v mtu="$new_mtu" '
            BEGIN { in_if=0; done_mtu=0 }
            /^[[:space:]]*(iface|auto|allow-|mapping|source)/ {
                if (in_if && !done_mtu) { print "    mtu " mtu; done_mtu=1 }
                in_if=0
            }
            $1=="iface" && $2==iface && $3=="inet" { in_if=1; print; next }
            in_if && $1=="mtu" { print "    mtu " mtu; done_mtu=1; next }
            { print }
            END { if (in_if && !done_mtu) print "    mtu " mtu }
            ' "$bak" > /etc/network/interfaces
            rm -f "$bak"
            config_applied=true
        fi
    fi

    if [[ "$config_applied" == false ]]; then
        echo -e "${YELLOW}Applied at runtime only (could not detect Netplan/NM/interfaces config).${NC}"
    else
        echo -e "${GREEN}MTU=$new_mtu applied and persisted cleanly.${NC}"
    fi

    CURRENT_MTU="$new_mtu"
    save_config
}

# ==============================================================
# 11) Find Best Path MTU (Binary PMTU Discovery)
# ==============================================================
find_best_mtu() {
    echo -e "\n${YELLOW}Discovering Maximum Non-Fragmented Path MTU (1280 - 1500)...${NC}"
    print_separator
    read -r -p "Target host to probe [default: 1.1.1.1]: " target
    target=${target:-1.1.1.1}

    local low=1280 high=1500 best=0 best_rtt=""
    if ! ping -M do -s $((low - 28)) -c 2 -W 2 "$target" >/dev/null 2>&1; then
        echo -e "${RED}Target $target did not respond even at MTU 1280 (ICMP blocked or unreachable).${NC}"
        return 1
    fi
    best=$low

    while (( low <= high )); do
        local mid=$(( (low + high) / 2 ))
        local payload=$(( mid - 28 ))
        local out rtt
        if out=$(ping -M do -s "$payload" -c 2 -W 2 "$target" 2>/dev/null); then
            rtt=$(echo "$out" | awk -F'/' '/min\/avg\/max/ {print $5}')
            echo -e "  MTU ${BOLD}${mid}${NC} (payload ${payload}): ${GREEN}OK${NC} (${rtt:-?} ms)"
            best=$mid
            best_rtt="$rtt"
            low=$(( mid + 1 ))
        else
            echo -e "  MTU ${BOLD}${mid}${NC} (payload ${payload}): ${RED}Fragmented / Dropped${NC}"
            high=$(( mid - 1 ))
        fi
    done

    print_separator
    echo -e "${GREEN}${BOLD}Maximum Working Path MTU to ${target}: ${best} bytes${NC} (avg RTT: ${best_rtt:-?} ms)"
    echo -e "${YELLOW}Tip: Recommended IPv4 TCPMSS for this MTU is $((best - 40)) (or 1240 for nested tunnels).${NC}"
    read -r -p "Apply MTU $best to $NETWORK_INTERFACE now? (y/n): " ans
    [[ "$ans" =~ ^[Yy]$ ]] && configure_mtu "$best"
}

# ==============================================================
# 12) Ping MTU Size Test
# ==============================================================
ping_mtu() {
    read -r -p "Enter MTU size to test (e.g., 1420, 1476, 1500): " test_mtu
    read -r -p "Target IP/host [default: 1.1.1.1]: " target
    target=${target:-1.1.1.1}
    if [[ "$test_mtu" =~ ^[0-9]+$ ]] && (( test_mtu >= 576 && test_mtu <= 9000 )); then
        local payload=$(( test_mtu - 28 ))
        echo -e "${YELLOW}Probing $target with MTU=$test_mtu (ICMP payload=$payload bytes, DF=1)...${NC}"
        ping -M do -s "$payload" -c 4 -W 2 "$target"
    else
        echo -e "${RED}Invalid MTU value (576-9000).${NC}"
    fi
}

# ==============================================================
# 13) Hetzner MTU Fixer (Reset MTU to 1500)
# ==============================================================
hetzner_mtu_fixer() {
    local target_if="eth0"
    if ! ip link show "$target_if" >/dev/null 2>&1; then
        echo -e "${YELLOW}Interface eth0 not found; using default interface: $NETWORK_INTERFACE${NC}"
        target_if="$NETWORK_INTERFACE"
    fi

    _remove_mtu_cron_and_service "$target_if"

    echo -e "${YELLOW}Running: ip link set dev $target_if mtu 1500${NC}"
    if ip link set dev "$target_if" mtu 1500; then
        echo -e "${GREEN}MTU reset to 1500 on $target_if.${NC}"
    else
        echo -e "${RED}Failed to set MTU on $target_if.${NC}"
        return 1
    fi

    if [[ "$target_if" == "$NETWORK_INTERFACE" ]]; then
        CURRENT_MTU=1500
        save_config
    fi

    read -r -p "Persist MTU 1500 across reboots? (y/n): " p
    if [[ "$p" =~ ^[Yy]$ ]]; then
        local saved_if="$NETWORK_INTERFACE"
        NETWORK_INTERFACE="$target_if"
        configure_mtu 1500
        NETWORK_INTERFACE="$saved_if"
    fi
}

# ==============================================================
# 14) Set MTU 1476 (Persisted via @reboot Cron or Systemd fallback)
# ==============================================================
set_mtu_1476() {
    local target_if="eth0"
    if ! ip link show "$target_if" >/dev/null 2>&1; then
        echo -e "${YELLOW}Interface eth0 not found; using default interface: $NETWORK_INTERFACE${NC}"
        target_if="$NETWORK_INTERFACE"
    fi

    echo -e "${YELLOW}Running: ip link set dev $target_if mtu 1476${NC}"
    if ! ip link set dev "$target_if" mtu 1476; then
        echo -e "${RED}Failed to set MTU 1476 on $target_if.${NC}"
        return 1
    fi

    local live
    live=$(cat "/sys/class/net/$target_if/mtu" 2>/dev/null)
    echo -e "${GREEN}Verified live MTU on $target_if: ${live}${NC}"

    _remove_mtu_cron_and_service "$target_if"

    local ip_bin
    ip_bin=$(command -v ip || echo /sbin/ip)
    local cron_line="@reboot $ip_bin link set dev $target_if mtu 1476"

    if command -v crontab >/dev/null 2>&1; then
        (crontab -l 2>/dev/null || true; echo "$cron_line") | crontab -
        echo -e "${GREEN}Persisted via @reboot crontab: $cron_line${NC}"
    else
        cat > /etc/systemd/system/netopt-mtu.service <<EOF
[Unit]
Description=Set MTU 1476 on $target_if
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$ip_bin link set dev $target_if mtu 1476

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable netopt-mtu.service 2>/dev/null || true
        echo -e "${GREEN}crontab not installed; persisted via systemd service (netopt-mtu.service).${NC}"
    fi

    if [[ "$target_if" == "$NETWORK_INTERFACE" ]]; then
        CURRENT_MTU=1476
        save_config
    fi
}

# ==============================================================
# 15) TCPMSS Clamping (1240 / Auto PMTU / Custom, Systemd-Persisted)
# ==============================================================
_tcpmss_install_runner() {
    mkdir -p /usr/local/sbin
    cat > "$TCPMSS_SCRIPT" <<'EOF'
#!/bin/bash
set -u

CONF="/etc/netopt-tcpmss.conf"
TAG="netopt-tcpmss"

clear_chain() {
    local bin="$1" chain="$2"
    command -v "$bin" >/dev/null 2>&1 || return 0
    local nums n
    nums=$("$bin" -t mangle -L "$chain" --line-numbers -n 2>/dev/null | awk -v t="$TAG" '$0 ~ t {print $1}' | sort -rn)
    for n in $nums; do
        "$bin" -t mangle -D "$chain" "$n" 2>/dev/null || true
    done
}

stop_rules() {
    clear_chain iptables FORWARD
    clear_chain iptables OUTPUT
    clear_chain ip6tables FORWARD
    clear_chain ip6tables OUTPUT
}

start_rules() {
    stop_rules
    [[ -f "$CONF" ]] || exit 0
    # shellcheck disable=SC1090
    . "$CONF"

    modprobe xt_TCPMSS 2>/dev/null || true

    local -a if_arg=()
    [[ -n "${IFACE:-}" ]] && if_arg=(-o "$IFACE")

    if [[ "${MODE:-}" == "pmtu" ]]; then
        iptables -t mangle -I FORWARD 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
            -m comment --comment "$TAG" -j TCPMSS --clamp-mss-to-pmtu
        iptables -t mangle -I OUTPUT 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
            -m comment --comment "$TAG" -j TCPMSS --clamp-mss-to-pmtu

        if command -v ip6tables >/dev/null 2>&1; then
            ip6tables -t mangle -I FORWARD 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment "$TAG" -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
            ip6tables -t mangle -I OUTPUT 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment "$TAG" -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
        fi
    elif [[ "${MODE:-}" == "fixed" && -n "${MSS_V4:-}" ]]; then
        iptables -t mangle -I FORWARD 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
            -m comment --comment "$TAG" -j TCPMSS --set-mss "$MSS_V4"
        iptables -t mangle -I OUTPUT 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
            -m comment --comment "$TAG" -j TCPMSS --set-mss "$MSS_V4"

        if command -v ip6tables >/dev/null 2>&1 && [[ -n "${MSS_V6:-}" ]]; then
            ip6tables -t mangle -I FORWARD 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment "$TAG" -j TCPMSS --set-mss "$MSS_V6" 2>/dev/null || true
            ip6tables -t mangle -I OUTPUT 1 "${if_arg[@]}" -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment "$TAG" -j TCPMSS --set-mss "$MSS_V6" 2>/dev/null || true
        fi
    fi
}

case "${1:-start}" in
    start|restart) start_rules ;;
    stop) stop_rules ;;
    *) echo "Usage: $0 {start|stop|restart}"; exit 1 ;;
esac
EOF
    chmod +x "$TCPMSS_SCRIPT"

    cat > "$TCPMSS_SERVICE" <<EOF
[Unit]
Description=Ultimate Network Optimizer Persistent TCPMSS Clamping
After=network-online.target ufw.service netfilter-persistent.service firewalld.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${TCPMSS_SCRIPT} start
ExecStop=${TCPMSS_SCRIPT} stop

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

_tcpmss_apply() {
    local mode="$1"
    local mss_v4="${2:-}"
    local iface="${3:-}"

    if ! command -v iptables >/dev/null 2>&1; then
        echo -e "${RED}iptables is not installed! Install it first (e.g. apt-get install -y iptables).${NC}"
        return 1
    fi

    local mss_v6=""
    if [[ "$mode" == "fixed" ]]; then
        mss_v6=$(( mss_v4 - 20 ))
        (( mss_v6 < 536 )) && mss_v6=536
    fi

    cat > "$TCPMSS_CONF" <<EOF
MODE="${mode}"
MSS_V4="${mss_v4}"
MSS_V6="${mss_v6}"
IFACE="${iface}"
EOF

    _tcpmss_install_runner
    if systemctl enable netopt-tcpmss.service >/dev/null 2>&1 && systemctl restart netopt-tcpmss.service; then
        local scope="${iface:-All Interfaces}"
        if [[ "$mode" == "pmtu" ]]; then
            echo -e "${GREEN}TCPMSS Clamping enabled: Auto PMTU (--clamp-mss-to-pmtu) | Scope: ${scope}${NC}"
        else
            echo -e "${GREEN}TCPMSS Clamping enabled: Fixed IPv4=${mss_v4} / IPv6=${mss_v6} | Scope: ${scope}${NC}"
        fi
        echo -e "${GREEN}Persisted via systemd (netopt-tcpmss.service) across reboots.${NC}"
        log_action "TCPMSS applied: mode=${mode} mss_v4=${mss_v4} mss_v6=${mss_v6} iface=${scope}"
    else
        echo -e "${RED}Failed to apply TCPMSS rules. Check: journalctl -u netopt-tcpmss.service${NC}"
        return 1
    fi
}

_tcpmss_remove_all() {
    if [[ -x "$TCPMSS_SCRIPT" ]]; then
        "$TCPMSS_SCRIPT" stop 2>/dev/null || true
    elif command -v iptables >/dev/null 2>&1; then
        local ch n
        for ch in FORWARD OUTPUT; do
            for n in $(iptables -t mangle -L "$ch" --line-numbers -n 2>/dev/null | awk '/netopt-tcpmss/ {print $1}' | sort -rn); do
                iptables -t mangle -D "$ch" "$n" 2>/dev/null || true
            done
            if command -v ip6tables >/dev/null 2>&1; then
                for n in $(ip6tables -t mangle -L "$ch" --line-numbers -n 2>/dev/null | awk '/netopt-tcpmss/ {print $1}' | sort -rn); do
                    ip6tables -t mangle -D "$ch" "$n" 2>/dev/null || true
                done
            fi
        done
    fi
    systemctl disable --now netopt-tcpmss.service 2>/dev/null || true
    rm -f "$TCPMSS_SERVICE" "$TCPMSS_SCRIPT" "$TCPMSS_CONF"
    systemctl daemon-reload 2>/dev/null || true
    log_action "TCPMSS clamping removed"
}

manage_tcpmss() {
    while true; do
        clear
        local live_mtu_now recommended_pmtu_mss
        live_mtu_now=$(cat "/sys/class/net/${NETWORK_INTERFACE}/mtu" 2>/dev/null || echo 1500)
        recommended_pmtu_mss=$(( live_mtu_now - 40 ))

        echo -e "${BLUE}============================================================${NC}"
        echo -e "${GREEN}${BOLD}     TCPMSS Clamping Manager (Persistent via Systemd)${NC}"
        echo -e "${BLUE}============================================================${NC}"
        echo -e "${YELLOW}Interface:${NC} ${NETWORK_INTERFACE:-?} (MTU=${live_mtu_now} -> direct IPv4 MSS=${recommended_pmtu_mss})"
        if [[ -f "$TCPMSS_CONF" ]]; then
            # shellcheck disable=SC1090
            . "$TCPMSS_CONF"
            echo -e "${YELLOW}Saved Config:${NC} MODE=${GREEN}${MODE:-none}${NC} | MSS_V4=${MSS_V4:-auto} | MSS_V6=${MSS_V6:-auto} | Scope=${IFACE:-All Interfaces}"
        else
            echo -e "${YELLOW}Saved Config:${NC} ${YELLOW}Not Configured${NC}"
        fi
        print_separator
        echo "1) Set Fixed MSS = 1240 (Recommended for Tunnels / GRE / VXLAN / Anti-DPI)"
        echo "2) Auto Clamp to Path MTU (--clamp-mss-to-pmtu, adjusts to each interface MTU)"
        echo "3) Set Custom Fixed MSS Value (536 - 1460)"
        echo "4) Show Live TCPMSS Rules & Hit Counters"
        echo "5) Disable & Remove TCPMSS Clamping"
        echo "6) Back to Main Menu"
        print_separator

        read -r -p "Choose an option [1-6]: " tc_choice
        case "$tc_choice" in
            1)
                read -r -p "Scope - press Enter for ALL interfaces (recommended) or type interface name (e.g. $NETWORK_INTERFACE): " sc_if
                _tcpmss_apply "fixed" "1240" "$sc_if"
                read -r -p "Press [Enter] to continue..."
                ;;
            2)
                read -r -p "Scope - press Enter for ALL interfaces (recommended) or type interface name (e.g. $NETWORK_INTERFACE): " sc_if
                _tcpmss_apply "pmtu" "" "$sc_if"
                read -r -p "Press [Enter] to continue..."
                ;;
            3)
                read -r -p "Enter IPv4 MSS value (536-1460, e.g. 1240 or ${recommended_pmtu_mss}): " custom_mss
                if [[ ! "$custom_mss" =~ ^[0-9]+$ ]] || (( custom_mss < 536 || custom_mss > 1460 )); then
                    echo -e "${RED}Invalid MSS value (must be between 536 and 1460).${NC}"
                else
                    read -r -p "Scope - press Enter for ALL interfaces (recommended) or type interface name: " sc_if
                    _tcpmss_apply "fixed" "$custom_mss" "$sc_if"
                fi
                read -r -p "Press [Enter] to continue..."
                ;;
            4)
                echo -e "\n${CYAN}${BOLD}--- IPv4 mangle TCPMSS rules (pkts / bytes) ---${NC}"
                iptables -t mangle -nvL FORWARD 2>/dev/null | grep -E 'Chain|pkts|TCPMSS' || echo "  None"
                iptables -t mangle -nvL OUTPUT 2>/dev/null | grep -E 'Chain|pkts|TCPMSS' || echo "  None"
                if command -v ip6tables >/dev/null 2>&1; then
                    echo -e "\n${CYAN}${BOLD}--- IPv6 mangle TCPMSS rules (pkts / bytes) ---${NC}"
                    ip6tables -t mangle -nvL FORWARD 2>/dev/null | grep -E 'Chain|pkts|TCPMSS' || echo "  None"
                    ip6tables -t mangle -nvL OUTPUT 2>/dev/null | grep -E 'Chain|pkts|TCPMSS' || echo "  None"
                fi
                read -r -p "Press [Enter] to continue..."
                ;;
            5)
                _tcpmss_remove_all
                echo -e "${GREEN}TCPMSS Clamping rules and systemd service removed.${NC}"
                read -r -p "Press [Enter] to continue..."
                ;;
            6) return 0 ;;
            *) echo -e "${RED}Invalid option.${NC}"; sleep 1 ;;
        esac
    done
}

# ==============================================================
# 16) Network Speed & Latency Test
# ==============================================================
speed_test() {
    echo -e "\n${YELLOW}Running Network Speed & Latency Test...${NC}"
    print_separator

    echo -e "${BLUE}${BOLD}[1] ICMP Latency:${NC}"
    local targets=("1.1.1.1" "8.8.8.8" "9.9.9.9")
    for t in "${targets[@]}"; do
        printf "  Ping %-10s : " "$t"
        local avg
        avg=$(ping -c 3 -W 2 "$t" 2>/dev/null | awk -F'/' '/min\/avg\/max/ {print $5}')
        if [[ -n "$avg" ]]; then
            echo -e "${GREEN}${avg} ms${NC}"
        else
            echo -e "${RED}Timeout${NC}"
        fi
    done

    if command -v dig >/dev/null 2>&1; then
        echo -e "\n${BLUE}${BOLD}[2] DNS Query Speed:${NC}"
        local dns_list=("1.1.1.1" "8.8.8.8" "9.9.9.9")
        for d in "${dns_list[@]}"; do
            printf "  DNS  %-10s : " "$d"
            local qt
            qt=$(dig google.com @"$d" +stats +time=2 +tries=1 2>/dev/null | awk '/Query time:/ {print $4}')
            if [[ -n "$qt" ]]; then
                echo -e "${GREEN}${qt} ms${NC}"
            else
                echo -e "${RED}Failed${NC}"
            fi
        done
    fi

    echo -e "\n${BLUE}${BOLD}[3] Download Throughput:${NC}"
    if command -v curl >/dev/null 2>&1; then
        local urls=(
            "https://speed.cloudflare.com/__down?bytes=25000000"
            "https://fsn1-speed.hetzner.com/100MB.bin"
            "https://ash-speed.hetzner.com/100MB.bin"
        )
        local tested=0
        for u in "${urls[@]}"; do
            printf "  Mirror %-48s : " "$u"
            local speed
            speed=$(curl -f -L -o /dev/null -w "%{speed_download}" -s -m 12 "$u" 2>/dev/null || echo "0")
            if awk -v s="$speed" 'BEGIN {exit !(s > 1000)}'; then
                local mbps
                mbps=$(awk -v s="$speed" 'BEGIN {printf "%.2f", s / 125000}')
                echo -e "${GREEN}${mbps} Mbps${NC}"
                tested=1
                break
            else
                echo -e "${RED}Failed${NC}"
            fi
        done
        [[ "$tested" -eq 0 ]] && echo -e "${RED}All speed test mirrors failed.${NC}"
    else
        echo -e "${YELLOW}curl not installed.${NC}"
    fi

    if [[ -n "$NETWORK_INTERFACE" ]]; then
        echo -e "\n${BLUE}${BOLD}[4] Interface Traffic ($NETWORK_INTERFACE):${NC}"
        awk -v iface="${NETWORK_INTERFACE}:" '$1==iface {printf "  RX: %.2f MB | TX: %.2f MB | RX Drops: %s | TX Drops: %s\n", $2/1048576, $10/1048576, $5, $13}' /proc/net/dev
    fi
    print_separator
}

# ==============================================================
# 17) Configure DNS (IPv4 & IPv6 + Persistent systemd-resolved)
# ==============================================================
_apply_dns_servers() {
    local -a servers=("$@")
    if _detect_systemd_resolved; then
        mkdir -p "$RESOLVED_D_DIR"
        cat > "$RESOLVED_DROPIN" <<EOF
# Managed by $SCRIPT_NAME
[Resolve]
DNS=${servers[*]}
FallbackDNS=1.1.1.1 8.8.8.8
EOF
        systemctl restart systemd-resolved 2>/dev/null || true
        if [[ -n "$NETWORK_INTERFACE" ]]; then
            resolvectl dns "$NETWORK_INTERFACE" "${servers[@]}" 2>/dev/null || true
            resolvectl domain "$NETWORK_INTERFACE" '~.' 2>/dev/null || true
        fi
        resolvectl flush-caches 2>/dev/null || true
    else
        chattr -i /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        {
            echo "# Generated by $SCRIPT_NAME ($(date))"
            for d in "${servers[@]}"; do
                echo "nameserver $d"
            done
            echo "options rotate timeout:2 attempts:3"
            echo "options single-request-reopen"
        } > /etc/resolv.conf
    fi
}

configure_dns() {
    echo -e "\n${YELLOW}DNS Configuration (IPv4 & IPv6, Persisted + Tested)${NC}"
    print_separator

    read -r -p "Primary DNS: " dns1
    local dns1_base="${dns1%%%*}"
    if ! validate_ip "$dns1_base"; then
        echo -e "${RED}Invalid Primary IP address!${NC}"
        return 1
    fi

    read -r -p "Secondary DNS (optional, press Enter to skip): " dns2
    local new_dns=("$dns1")
    if [[ -n "$dns2" ]]; then
        local dns2_base="${dns2%%%*}"
        if validate_ip "$dns2_base"; then
            new_dns+=("$dns2")
        else
            echo -e "${RED}Invalid Secondary DNS IP; ignoring it.${NC}"
        fi
    fi

    local i
    for i in "${!new_dns[@]}"; do
        local d="${new_dns[$i]}"
        if [[ "$d" =~ ^[fF][eE]80: ]] && [[ "$d" != *%* ]] && [[ -n "$NETWORK_INTERFACE" ]]; then
            new_dns[$i]="${d}%${NETWORK_INTERFACE}"
            echo -e "${YELLOW}Auto-scoped link-local IPv6 to: ${new_dns[$i]}${NC}"
        fi
    done

    echo -e "${YELLOW}Testing reachability before committing...${NC}"
    local reachable=0 d
    for d in "${new_dns[@]}"; do
        if _dns_reachable "$d"; then
            reachable=1
            echo -e "  ${GREEN}$d: Reachable${NC}"
        else
            echo -e "  ${RED}$d: No response${NC}"
        fi
    done

    if [[ "$reachable" -eq 0 ]]; then
        echo -e "${RED}None of the entered DNS servers responded. Aborting without changing DNS.${NC}"
        return 1
    fi

    _apply_dns_servers "${new_dns[@]}"

    if ! _detect_systemd_resolved; then
        chattr +i /etc/resolv.conf 2>/dev/null || true
    fi

    DNS_SERVERS=("${new_dns[@]}")
    save_config
    echo -e "${GREEN}DNS updated & persisted: ${DNS_SERVERS[*]}${NC}"
}

# ==============================================================
# 18) Show Current DNS & Resolver Status
# ==============================================================
show_dns() {
    echo -e "\n${YELLOW}Current DNS & Resolver Status${NC}"
    print_separator
    echo -e "${BOLD}/etc/resolv.conf:${NC}"
    if [[ -f /etc/resolv.conf ]]; then
        sed 's/^/  /' /etc/resolv.conf
    else
        echo -e "  ${RED}Not found${NC}"
    fi

    print_separator
    echo -e "${BOLD}DNS Services:${NC}"
    local svc
    for svc in systemd-resolved NetworkManager dnsmasq unbound bind9; do
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            echo -e "  $svc: ${GREEN}Active${NC}"
        elif systemctl is-enabled --quiet "$svc" 2>/dev/null; then
            echo -e "  $svc: ${YELLOW}Enabled (Inactive)${NC}"
        else
            echo -e "  $svc: ${RED}Inactive${NC}"
        fi
    done

    if _detect_systemd_resolved && [[ -n "$NETWORK_INTERFACE" ]]; then
        print_separator
        echo -e "${BOLD}resolvectl status ($NETWORK_INTERFACE):${NC}"
        resolvectl status "$NETWORK_INTERFACE" 2>/dev/null
    fi
}

# ==============================================================
# 19) Nameserver Fixer (Quick Reset: 1.1.1.1 & 8.8.8.8)
# ==============================================================
nameserver_fixer() {
    echo -e "\n${YELLOW}Setting DNS to 1.1.1.1 and 8.8.8.8 (persisted)...${NC}"
    _apply_dns_servers "1.1.1.1" "8.8.8.8"
    DNS_SERVERS=("1.1.1.1" "8.8.8.8")
    save_config
    echo -e "${GREEN}DNS set to 1.1.1.1 & 8.8.8.8. Live DNS: $(_get_live_dns)${NC}"
}

# ==============================================================
# 20) Full DNS Reset (systemd-resolved Restart + Flush + Status)
# ==============================================================
reset_full_dns() {
    echo -e "\n${YELLOW}Full DNS Reset via systemd-resolved...${NC}"
    print_separator
    if ! systemctl list-unit-files 2>/dev/null | grep -q systemd-resolved; then
        echo -e "${RED}systemd-resolved is not installed on this system.${NC}"
        return 1
    fi
    rm -f "$RESOLVED_DROPIN"
    systemctl restart systemd-resolved
    command -v resolvectl >/dev/null 2>&1 && resolvectl flush-caches 2>/dev/null || true
    [[ -n "$NETWORK_INTERFACE" ]] && command -v resolvectl >/dev/null 2>&1 && resolvectl revert "$NETWORK_INTERFACE" 2>/dev/null || true
    command -v resolvectl >/dev/null 2>&1 && resolvectl status 2>/dev/null
}

# ==============================================================
# 21) Reset DNS Full (Flush + Restart Resolved & NetworkManager)
# ==============================================================
reset_dns_full() {
    echo -e "\n${YELLOW}Full DNS Reset (Flush + Restart Resolved & NetworkManager)...${NC}"
    print_separator
    echo -e "${BOLD}Before:${NC} $(_get_live_dns)"

    rm -f "$RESOLVED_DROPIN"

    if _detect_systemd_resolved; then
        resolvectl flush-caches 2>/dev/null || true
        [[ -n "$NETWORK_INTERFACE" ]] && resolvectl revert "$NETWORK_INTERFACE" 2>/dev/null || true
        systemctl restart systemd-resolved
    elif systemctl list-unit-files 2>/dev/null | grep -q systemd-resolved; then
        systemctl restart systemd-resolved 2>/dev/null || true
    else
        systemctl restart dnsmasq 2>/dev/null || true
        systemctl restart nscd 2>/dev/null || true
    fi

    if systemctl is-active --quiet NetworkManager 2>/dev/null; then
        echo -e "${YELLOW}Restarting NetworkManager...${NC}"
        systemctl restart NetworkManager 2>/dev/null || true
    fi

    sleep 1
    echo -e "${BOLD}After :${NC} $(_get_live_dns)"
    echo -e "${GREEN}Full DNS reset complete.${NC}"
}

# ==============================================================
# 22, 23, 24) IPv6 Management
# ==============================================================
_ipv6_apply() {
    local val="$1"
    local ok=1
    sysctl -w net.ipv6.conf.all.disable_ipv6="$val" >/dev/null 2>&1 || ok=0
    sysctl -w net.ipv6.conf.default.disable_ipv6="$val" >/dev/null 2>&1 || ok=0
    sysctl -w net.ipv6.conf.lo.disable_ipv6="$val" >/dev/null 2>&1 || ok=0

    local f
    for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [[ -e "$f" ]] || continue
        echo "$val" > "$f" 2>/dev/null || ok=0
    done

    if [[ "$val" == "1" ]]; then
        local ifpath ifname
        for ifpath in /sys/class/net/*; do
            [[ -e "$ifpath" ]] || continue
            ifname=$(basename "$ifpath")
            [[ "$ifname" == "lo" ]] && continue
            ip -6 addr flush dev "$ifname" scope global 2>/dev/null || true
        done
    fi
    [[ "$ok" == "1" ]]
}

ipv6_disable_full() {
    echo -e "\n${YELLOW}Disabling IPv6 permanently on all interfaces...${NC}"
    if [[ -f /etc/sysctl.conf ]]; then
        sed -i -E '/^[[:space:]]*net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=/d' /etc/sysctl.conf
    fi
    if _ipv6_apply 1; then
        sysctl_persist "98" "ipv6-disable" "net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1"
        echo -e "${GREEN}IPv6 disabled on all interfaces and persisted.${NC}"
    else
        echo -e "${RED}One or more IPv6 sysctl writes failed.${NC}"
    fi
}

enable_ipv6() {
    echo -e "\n${YELLOW}Enabling IPv6 permanently on all interfaces...${NC}"
    print_separator

    sysctl_unpersist "ipv6-disable"
    touch /etc/sysctl.conf
    sed -i -E '/^[[:space:]]*net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=/d' /etc/sysctl.conf
    printf '\nnet.ipv6.conf.all.disable_ipv6 = 0\nnet.ipv6.conf.default.disable_ipv6 = 0\nnet.ipv6.conf.lo.disable_ipv6 = 0\n' >> /etc/sysctl.conf

    _ipv6_apply 0
    sysctl --system >/dev/null 2>&1

    local live_all live_if
    live_all=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
    live_if=$(sysctl -n "net.ipv6.conf.${NETWORK_INTERFACE}.disable_ipv6" 2>/dev/null || echo "$live_all")
    if [[ "$live_all" == "0" && "$live_if" == "0" ]]; then
        echo -e "${GREEN}IPv6 enabled (all=0, ${NETWORK_INTERFACE}=0) and persisted.${NC}"
        echo -e "${YELLOW}Restart networking or reboot if SLAAC/DHCPv6 address is needed.${NC}"
    else
        echo -e "${RED}IPv6 live check: all=${live_all}, ${NETWORK_INTERFACE}=${live_if}${NC}"
    fi
}

manage_ipv6() {
    while true; do
        echo -e "\n${YELLOW}IPv6 Management${NC}"
        echo "1) Disable IPv6 (runtime, optional persist)"
        echo "2) Enable IPv6 (all interfaces + persist)"
        echo "3) Back to Main Menu"
        read -r -p "Choice [1-3]: " c
        case "$c" in
            1)
                _ipv6_apply 1 && echo -e "${GREEN}IPv6 disabled.${NC}" || echo -e "${RED}Failed on some interfaces.${NC}"
                read -r -p "Persist across reboot? (y/n): " persist
                if [[ "$persist" =~ ^[Yy]$ ]]; then
                    ipv6_disable_full
                fi
                ;;
            2) enable_ipv6 ;;
            3) return 0 ;;
            *) echo -e "${RED}Invalid option.${NC}" ;;
        esac
    done
}

# ==============================================================
# 25) Firewall Management (UFW / Firewalld)
# ==============================================================
manage_firewall() {
    while true; do
        echo -e "\n${YELLOW}Firewall Management${NC}"
        echo "1) Enable Firewall"
        echo "2) Disable Firewall"
        echo "3) Open Port"
        echo "4) Close Port"
        echo "5) List Open Ports"
        echo "6) Back to Main Menu"
        read -r -p "Choice [1-6]: " fw
        case "$fw" in
            1)
                if command -v ufw >/dev/null 2>&1; then
                    echo -e "${YELLOW}Ensuring SSH (22/tcp) is allowed before enabling UFW...${NC}"
                    ufw allow 22/tcp >/dev/null 2>&1 || true
                    ufw --force enable
                elif command -v firewall-cmd >/dev/null 2>&1; then
                    systemctl enable --now firewalld
                else
                    echo -e "${RED}No supported firewall (ufw/firewalld) found.${NC}"
                fi
                ;;
            2)
                if command -v ufw >/dev/null 2>&1; then ufw disable
                elif command -v firewall-cmd >/dev/null 2>&1; then systemctl disable --now firewalld
                else echo -e "${RED}No supported firewall found.${NC}"; fi
                ;;
            3|4)
                read -r -p "Port (1-65535): " port
                if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
                    echo -e "${RED}Invalid port.${NC}"; continue
                fi
                read -r -p "Protocol (tcp/udp) [default: tcp]: " proto
                proto=${proto:-tcp}
                if [[ "$proto" != "tcp" && "$proto" != "udp" ]]; then
                    echo -e "${RED}Protocol must be tcp or udp.${NC}"; continue
                fi
                if [[ "$fw" == "3" ]]; then
                    if command -v ufw >/dev/null 2>&1; then ufw allow "${port}/${proto}"
                    elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --permanent --add-port="${port}/${proto}" && firewall-cmd --reload; fi
                else
                    if command -v ufw >/dev/null 2>&1; then ufw delete allow "${port}/${proto}" 2>/dev/null || ufw deny "${port}/${proto}"
                    elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --permanent --remove-port="${port}/${proto}" && firewall-cmd --reload; fi
                fi
                ;;
            5)
                if command -v ufw >/dev/null 2>&1; then ufw status verbose
                elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --list-all
                else echo -e "${RED}No supported firewall found.${NC}"; fi
                ;;
            6) return 0 ;;
            *) echo -e "${RED}Invalid option.${NC}" ;;
        esac
    done
}

# ==============================================================
# 26) Swap Manager
# ==============================================================
manage_swap() {
    while true; do
        echo -e "\n${YELLOW}Swap Manager${NC}"
        print_separator
        free -h
        print_separator
        echo "1) Create / Resize Swap File (/swapfile)"
        echo "2) Remove Swap File"
        echo "3) Back to Main Menu"
        read -r -p "Choice [1-3]: " sc
        case "$sc" in
            1)
                local free_mb
                free_mb=$(df -BM --output=avail / 2>/dev/null | awk 'NR==2 {gsub(/M/,""); print $1}')
                echo -e "${BLUE}Available disk space on /: ${free_mb:-?} MB${NC}"
                read -r -p "Swap size in MB [default: 2048]: " sz
                sz=${sz:-2048}
                if [[ ! "$sz" =~ ^[0-9]+$ ]] || (( sz < 64 )); then
                    echo -e "${RED}Invalid size (min 64MB).${NC}"; continue
                fi
                if [[ -n "$free_mb" ]] && (( sz + 512 > free_mb )); then
                    echo -e "${RED}Not enough free space on / (need $((sz + 512))MB including safety margin).${NC}"; continue
                fi

                local swapfile="/swapfile"
                if grep -q "^${swapfile}[[:space:]]" /proc/swaps 2>/dev/null; then
                    swapoff "$swapfile" 2>/dev/null || true
                fi
                rm -f "$swapfile"

                echo -e "${YELLOW}Allocating ${sz}MB swap file...${NC}"
                local created=0
                if command -v fallocate >/dev/null 2>&1 && fallocate -l "${sz}M" "$swapfile" 2>/dev/null; then
                    chmod 600 "$swapfile"
                    if mkswap "$swapfile" >/dev/null 2>&1 && swapon "$swapfile" 2>/dev/null; then
                        created=1
                    else
                        rm -f "$swapfile"
                    fi
                fi

                if [[ "$created" -eq 0 ]]; then
                    echo -e "${YELLOW}Using dd fallback for filesystem compatibility...${NC}"
                    dd if=/dev/zero of="$swapfile" bs=1M count="$sz" status=progress || { rm -f "$swapfile"; echo -e "${RED}dd failed.${NC}"; continue; }
                    chmod 600 "$swapfile"
                    mkswap "$swapfile" >/dev/null && swapon "$swapfile" || { rm -f "$swapfile"; echo -e "${RED}swapon failed.${NC}"; continue; }
                fi

                if ! grep -qE "^[^#]*${swapfile}[[:space:]]" /etc/fstab 2>/dev/null; then
                    echo "$swapfile none swap sw 0 0" >> /etc/fstab
                fi
                sysctl_persist "90" "swap" "vm.swappiness = 10
vm.vfs_cache_pressure = 50"
                echo -e "${GREEN}Swap (${sz}MB) active and persisted in /etc/fstab.${NC}"
                free -h
                ;;
            2)
                local swapfile="/swapfile"
                if confirm_action "Remove swap file $swapfile?"; then
                    grep -q "^${swapfile}[[:space:]]" /proc/swaps 2>/dev/null && swapoff "$swapfile"
                    sed -i "\|^${swapfile}[[:space:]]|d" /etc/fstab 2>/dev/null || true
                    rm -f "$swapfile"
                    sysctl_unpersist "swap"
                    sysctl --system >/dev/null 2>&1 || true
                    echo -e "${GREEN}Swap file removed.${NC}"
                    free -h
                fi
                ;;
            3) return 0 ;;
            *) echo -e "${RED}Invalid option.${NC}" ;;
        esac
    done
}

# ==============================================================
# 27) Server Timezone Fixer (Asia/Tehran)
# ==============================================================
timezone_fixer() {
    echo -e "\n${YELLOW}Setting timezone to Asia/Tehran...${NC}"
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone Asia/Tehran 2>/dev/null || ln -sf /usr/share/zoneinfo/Asia/Tehran /etc/localtime
    else
        ln -sf /usr/share/zoneinfo/Asia/Tehran /etc/localtime
        echo "Asia/Tehran" > /etc/timezone 2>/dev/null || true
    fi
    local tz
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || date +%Z)
    echo -e "${GREEN}Timezone set to: ${tz} (Current time: $(date))${NC}"
}

# ==============================================================
# 28) System Lock Fixer
# ==============================================================
system_lock_fixer() {
    echo -e "\n${YELLOW}Checking dpkg / apt locks...${NC}"
    if pgrep -xE 'apt|apt-get|dpkg|unattended-upgr' >/dev/null 2>&1; then
        echo -e "${RED}An active apt/dpkg process is currently running!${NC}"
        ps -eo pid,comm,etime | grep -E 'apt|dpkg|unattended' | grep -v grep
        if ! confirm_action "Force-kill active apt/dpkg processes and clear locks?"; then
            echo -e "${YELLOW}Cancelled.${NC}"
            return 0
        fi
        killall -9 apt apt-get dpkg unattended-upgr 2>/dev/null || true
        sleep 1
    fi

    rm -f /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock
    dpkg --configure -a
    apt-get install -f -y 2>/dev/null || true
    echo -e "${GREEN}Stale locks cleared and dpkg reconfigured.${NC}"
}

# ==============================================================
# 29) GitHub Fixer
# ==============================================================
github_fixer() {
    echo -e "\n${YELLOW}Finding fastest IP for raw.githubusercontent.com...${NC}"
    local ips=("185.199.108.133" "185.199.109.133" "185.199.110.133" "185.199.111.133")
    local best_ip="185.199.108.133" best_ms=99999

    for ip in "${ips[@]}"; do
        local ms
        ms=$(ping -c 2 -W 2 "$ip" 2>/dev/null | awk -F'/' '/min\/avg\/max/ {printf "%d", $5}')
        if [[ -n "$ms" ]] && (( ms < best_ms )); then
            best_ms=$ms
            best_ip=$ip
        fi
    done

    sed -i '/raw\.githubusercontent\.com/d' /etc/hosts
    echo "${best_ip} raw.githubusercontent.com" >> /etc/hosts
    echo -e "${GREEN}Added to /etc/hosts: ${best_ip} raw.githubusercontent.com (latency: ${best_ms}ms)${NC}"
}

# ==============================================================
# 30) Install Sub Template (3x-ui gotham-batman)
# ==============================================================
install_sub_template() {
    echo -e "\n${YELLOW}Installing 3x-ui sub template (gotham-batman)...${NC}"
    print_separator
    if ! command -v curl >/dev/null 2>&1; then
        echo -e "${RED}curl is required.${NC}"
        return 1
    fi

    local dest="/etc/3x-ui/sub_templates/gotham-batman"
    mkdir -p "$dest" || { echo -e "${RED}Could not create $dest${NC}"; return 1; }

    local tmp_file url
    tmp_file=$(mktemp)
    url="https://raw.githubusercontent.com/parhampahlevann/sub/main/sub.html?t=$(date +%s)"

    echo -e "${YELLOW}Downloading template...${NC}"
    if ! curl -fsSL -m 20 -o "$tmp_file" "$url"; then
        rm -f "$tmp_file"
        echo -e "${RED}Download failed - check connectivity or URL.${NC}"
        return 1
    fi

    if [[ ! -s "$tmp_file" ]] || ! grep -qiE '<html|<!doctype' "$tmp_file"; then
        rm -f "$tmp_file"
        echo -e "${RED}Downloaded file is empty or not valid HTML. Existing files untouched.${NC}"
        return 1
    fi

    mv "$tmp_file" "${dest}/sub.html"
    cp "${dest}/sub.html" "${dest}/index.html"
    chmod 644 "${dest}/sub.html" "${dest}/index.html"
    ls -la "$dest"
    echo -e "${GREEN}Template installed successfully at ${dest}${NC}"
    if [[ ! -d /etc/x-ui && ! -d /usr/local/x-ui ]] && ! command -v x-ui >/dev/null 2>&1; then
        echo -e "${YELLOW}Note: 3x-ui does not appear to be installed yet.${NC}"
    fi
}

# ==============================================================
# 31) Uninstall HAProxy
# ==============================================================
uninstall_haproxy_full() {
    if ! command -v haproxy >/dev/null 2>&1; then
        echo -e "${YELLOW}HAProxy is not installed on this server.${NC}"
        return 0
    fi
    if ! confirm_action "Uninstall HAProxy completely?"; then return 0; fi
    systemctl disable --now haproxy 2>/dev/null || true
    if command -v apt-get >/dev/null 2>&1; then
        apt-get purge -y haproxy && apt-get autoremove -y
    elif command -v dnf >/dev/null 2>&1; then
        dnf remove -y haproxy
    elif command -v yum >/dev/null 2>&1; then
        yum remove -y haproxy
    fi
    rm -rf /etc/haproxy
    echo -e "${GREEN}HAProxy completely removed.${NC}"
}

# ==============================================================
# 32) Version & Changelog
# ==============================================================
show_version_info() {
    echo -e "\n${YELLOW}${SCRIPT_NAME} v${SCRIPT_VERSION} by ${AUTHOR}${NC}"
    print_separator
    echo "Highlights in v11.2:"
    echo "  - NEW: Turbo RAM + CPU + TCP Optimizer (Option 9) - multi-core RPS/RFS, CPU governor,"
    echo "         NIC ring buffers, zero-stall VM tuning, systemd FD limits, BBR+fq & low-ping TCP stack"
    echo "  - Persistent TCPMSS Clamping manager (Fixed 1240, Auto PMTU, Custom, IPv4+IPv6)"
    echo "  - Live dashboard showing CPU cores/governor, RAM/Swap, Qdisc, TCPMSS & real DNS"
    echo "  - Full Uninstall cleans all netopt services, sysctl drop-ins, RPS/RFS & TCPMSS rules"
}

# ==============================================================
# 33) Reboot System
# ==============================================================
system_reboot() {
    if ! confirm_action "Reboot system now?"; then
        echo -e "${YELLOW}Cancelled.${NC}"
        return 0
    fi
    save_config
    echo -e "${RED}Rebooting in 3 seconds...${NC}"
    sleep 3
    reboot
}

# ==============================================================
# 34) FULL UNINSTALL
# ==============================================================
full_uninstall() {
    echo -e "\n${RED}${BOLD}=== FULL UNINSTALL ===${NC}"
    echo "This will revert all changes made by this script:"
    echo "  - All netopt sysctl.d profiles (Turbo, BBR, fq_codel, UDP, TCP Noise, TFO, TCP MUX, CPU, Swap)"
    echo "  - Turbo RAM/CPU/TCP service (netopt-turbo.service), RPS/RFS & systemd FD limits"
    echo "  - TCPMSS Clamping rules & netopt-tcpmss.service"
    echo "  - IPv6 re-enabled & persisted"
    echo "  - MTU reset to 1500 + removal of MTU @reboot cron / systemd service"
    echo "  - DNS drop-in removed & resolvers reset"
    echo "  - NIC offload service (netopt-cpu.service), qdisc, txqueuelen & irqbalance reset"
    echo "  - limits.conf netopt entries & /etc/hosts GitHub entry removed"
    echo "  - Optional: remove /swapfile, HAProxy, timezone reset, and script logs/config"
    if ! confirm_action "Proceed with FULL UNINSTALL?"; then return 0; fi

    # 1. Turbo profile & Sysctl & BBR
    _turbo_remove
    sysctl_unpersist_all
    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 || true
    sed -i '/# netopt soft nofile - start/,/# netopt soft nofile - end/d' /etc/security/limits.conf 2>/dev/null || true

    # 2. TCPMSS Clamping
    _tcpmss_remove_all

    # 3. IPv6
    if [[ -f /etc/sysctl.conf ]]; then
        sed -i -E '/^[[:space:]]*net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=/d' /etc/sysctl.conf
    fi
    _ipv6_apply 0

    # 4. MTU & cron/systemd
    if [[ -n "$NETWORK_INTERFACE" ]]; then
        _remove_mtu_cron_and_service "$NETWORK_INTERFACE"
        _remove_mtu_cron_and_service "eth0"
        ip link set dev "$NETWORK_INTERFACE" mtu 1500 2>/dev/null || true
        tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null || true
        ethtool -K "$NETWORK_INTERFACE" gro on gso on tso on 2>/dev/null || true
        ip link set dev "$NETWORK_INTERFACE" txqueuelen 1000 2>/dev/null || true
    fi

    # 5. CPU optimizer service & irqbalance
    systemctl disable --now netopt-cpu.service 2>/dev/null || true
    rm -f /etc/systemd/system/netopt-cpu.service /usr/local/sbin/netopt-cpu-nic.sh
    systemctl disable --now irqbalance 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true

    # 6. DNS
    rm -f "$RESOLVED_DROPIN"
    if _detect_systemd_resolved; then
        [[ -n "$NETWORK_INTERFACE" ]] && resolvectl revert "$NETWORK_INTERFACE" 2>/dev/null || true
        systemctl restart systemd-resolved 2>/dev/null || true
    else
        chattr -i /etc/resolv.conf 2>/dev/null || true
    fi

    # 7. Hosts
    sed -i '/raw\.githubusercontent\.com/d' /etc/hosts 2>/dev/null || true

    # 8. Optional Swap removal
    if [[ -f /swapfile ]]; then
        read -r -p "Also remove /swapfile? (y/n): " rm_sw
        if [[ "$rm_sw" =~ ^[Yy]$ ]]; then
            swapoff /swapfile 2>/dev/null || true
            sed -i '\|^/swapfile[[:space:]]|d' /etc/fstab 2>/dev/null || true
            rm -f /swapfile
        fi
    fi

    # 9. Optional HAProxy removal
    if command -v haproxy >/dev/null 2>&1; then
        read -r -p "Also uninstall HAProxy? (y/n): " rm_hap
        [[ "$rm_hap" =~ ^[Yy]$ ]] && uninstall_haproxy_full
    fi

    # 10. Optional Timezone revert
    read -r -p "Also revert timezone to UTC? (y/n): " tz
    [[ "$tz" =~ ^[Yy]$ ]] && timedatectl set-timezone UTC 2>/dev/null || true

    # 11. Optional logs/config wipe
    read -r -p "Also delete script config & log files? (y/n): " wipe
    if [[ "$wipe" =~ ^[Yy]$ ]]; then
        rm -rf "$CONFIG_FILE" "$LOG_FILE" /etc/tcp_mux.conf /var/backups/network_optimizer
    fi

    sysctl --system >/dev/null 2>&1 || true
    echo -e "${GREEN}Full uninstall completed. A reboot is recommended to confirm a clean state.${NC}"
}

# ==============================================================
# Main Menu (Ordered 1-35 | 34 = Full Uninstall, 35 = Exit)
# ==============================================================
show_menu() {
    detect_distro
    detect_interface
    load_config

    while true; do
        show_header
        echo -e "${CYAN}${BOLD}[ TCP / UDP, RAM & CPU Optimization ]${NC}"
        echo "  1) Install BBR Optimization (BBR + fq, RAM-aware)"
        echo "  2) BBR + fq_codel (High-Throughput / Anti-Bufferbloat)"
        echo "  3) Uninstall BBR (Restore cubic & clean configs)"
        echo "  4) UDP Packet-Loss / Drop Optimizer (RAM-aware)"
        echo "  5) TCP Noise Fixer (Reordering / Jitter / RACK-TLP)"
        echo "  6) TCP Fast Open (Enable Mode 3, Persisted)"
        echo "  7) TCP MUX Configuration (Enhanced + Low-Latency)"
        echo "  8) CPU & Network Optimizer Suite"
        echo -e "  9) ${GREEN}${BOLD}Turbo RAM + CPU + TCP Optimizer (Max Speed, Low Ping, Zero-Loss)${NC}"
        echo
        echo -e "${CYAN}${BOLD}[ MTU, TCPMSS & Network Diagnostics ]${NC}"
        echo " 10) Configure Custom MTU"
        echo " 11) Find Best Path MTU (Binary PMTU Discovery)"
        echo " 12) Ping MTU Size Test (DF Probe)"
        echo " 13) Hetzner MTU Fixer (Reset MTU to 1500)"
        echo " 14) Set MTU 1476 (Persist via @reboot Cron)"
        echo " 15) TCPMSS Clamping (1240 / Auto PMTU / Custom, Persisted)"
        echo " 16) Network Speed & Latency Test"
        echo
        echo -e "${CYAN}${BOLD}[ DNS Management ]${NC}"
        echo " 17) Configure DNS (IPv4 & IPv6 + Reachability Check)"
        echo " 18) Show Current DNS & Resolver Status"
        echo " 19) Nameserver Fixer (Quick Reset: 1.1.1.1 & 8.8.8.8)"
        echo " 20) Full DNS Reset (systemd-resolved Restart & Flush)"
        echo " 21) Reset DNS Full (Flush + Restart Resolved & NetworkManager)"
        echo
        echo -e "${CYAN}${BOLD}[ IPv6 & Firewall ]${NC}"
        echo " 22) Manage IPv6 (Interactive Menu)"
        echo " 23) Disable IPv6 Permanently (All Interfaces)"
        echo " 24) Enable IPv6 Permanently (All Interfaces)"
        echo " 25) Firewall Management (UFW / Firewalld)"
        echo
        echo -e "${CYAN}${BOLD}[ System, Swap & Utilities ]${NC}"
        echo " 26) Swap Manager (Create / Resize / Remove)"
        echo " 27) Server Timezone Fixer (Asia/Tehran)"
        echo " 28) System Lock Fixer (Clear Stale dpkg/apt Locks)"
        echo " 29) GitHub Fixer (Fastest raw.githubusercontent.com IP)"
        echo " 30) Install Sub Template (3x-ui gotham-batman)"
        echo " 31) Uninstall HAProxy (Complete Removal)"
        echo " 32) Check Version & Changelog"
        echo " 33) Reboot System"
        echo
        echo -e "${RED}${BOLD}[ Uninstall & Exit ]${NC}"
        echo -e " 34) ${RED}FULL UNINSTALL (Remove All Changes & Restore Defaults)${NC}"
        echo -e " 35) ${BOLD}Exit${NC}"
        echo

        read -r -p "Enter your choice [1-35]: " choice
        local skip_pause=0
        case "$choice" in
            1)  install_bbr ;;
            2)  bbr_fq_codel ;;
            3)  uninstall_bbr ;;
            4)  udp_optimizer ;;
            5)  tcp_noise_fixer ;;
            6)  tcp_fastopen_enable ;;
            7)  configure_tcp_mux ;;
            8)  cpu_optimizer; skip_pause=1 ;;
            9)  turbo_ram_cpu_tcp; skip_pause=1 ;;
            10)
                echo -e "Current MTU: ${CURRENT_MTU}"
                read -r -p "Enter new MTU (576-9000): " m
                [[ "$m" =~ ^[0-9]+$ ]] && configure_mtu "$m" || echo -e "${RED}Invalid MTU.${NC}"
                ;;
            11) find_best_mtu ;;
            12) ping_mtu ;;
            13) hetzner_mtu_fixer ;;
            14) set_mtu_1476 ;;
            15) manage_tcpmss; skip_pause=1 ;;
            16) speed_test ;;
            17) configure_dns ;;
            18) show_dns ;;
            19) nameserver_fixer ;;
            20) reset_full_dns ;;
            21) reset_dns_full ;;
            22) manage_ipv6; skip_pause=1 ;;
            23) ipv6_disable_full ;;
            24) enable_ipv6 ;;
            25) manage_firewall; skip_pause=1 ;;
            26) manage_swap; skip_pause=1 ;;
            27) timezone_fixer ;;
            28) system_lock_fixer ;;
            29) github_fixer ;;
            30) install_sub_template ;;
            31) uninstall_haproxy_full ;;
            32) show_version_info ;;
            33) system_reboot ;;
            34) full_uninstall ;;
            35) echo -e "${GREEN}Bye!${NC}"; exit 0 ;;
            *)  echo -e "${RED}Invalid option! Choose 1-35.${NC}" ;;
        esac

        if [[ "$skip_pause" -eq 0 ]]; then
            echo
            read -r -p "Press [Enter] to continue..."
        fi
    done
}

check_root
check_requirements
show_menu
