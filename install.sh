#!/bin/bash

# =========================================================
# Ultimate Network Optimizer
# Version 10.6 - Added "BBR Full" standalone WaterWall-tuned BBR profile
# Author: Parham Pahlevan
# =========================================================

SCRIPT_NAME="Ultimate Network Optimizer"
SCRIPT_VERSION="10.6"
AUTHOR="Parham Pahlevan"
CONFIG_FILE="/etc/network_optimizer.conf"
LOG_FILE="/var/log/network_optimizer.log"
BACKUP_DIR="/var/backups/network_optimizer"
SYSCTL_D_DIR="/etc/sysctl.d"
RESOLVED_D_DIR="/etc/systemd/resolved.conf.d"
NETOPT_TAG="90-netopt"

TCPMSS_CHAIN="NETOPT_TCPMSS"
TCPMSS_CONF="/etc/network_optimizer_tcpmss.conf"
TCPMSS_SCRIPT="/usr/local/sbin/netopt-tcpmss.sh"
TCPMSS_SERVICE="/etc/systemd/system/netopt-tcpmss.service"

# BBR Full (WaterWall) standalone profile - its own dedicated files, never
# the shared ${NETOPT_TAG}-*.conf naming, so it stays independent of the
# other BBR/qdisc profiles below.
WATERWALL_SYSCTL_CONF="/etc/sysctl.d/99-waterwall.conf"
WATERWALL_MODULES_CONF="/etc/modules-load.d/waterwall-bbr.conf"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'
BOLD='\033[1m'

DNS_SERVERS=("1.1.1.1" "1.0.0.1")
DNS_SERVICES=( "systemd-resolved" "resolvconf" "dnsmasq" "unbound" "bind9" "named" "NetworkManager" )
declare -A DETECTED_SERVICES_STATUS

DISTRO="unknown"
DISTRO_VERSION=""

print_separator() { echo "-----------------------------------------------------"; }

check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}Error: This script must be run as root!${NC}"
        exit 1
    fi
}

check_requirements() {
    local missing=()
    for cmd in ip awk grep sed date; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        echo -e "${RED}Missing required commands: ${missing[*]}${NC}"
        exit 1
    fi
}

detect_interface() {
    local iface
    iface=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    if [[ -z "$iface" ]]; then
        iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    fi
    if [[ -z "$iface" ]]; then
        iface=$(ls -1 /sys/class/net 2>/dev/null | grep -v '^lo$' | head -n1)
    fi
    echo "$iface"
}

init_runtime() {
    mkdir -p "$(dirname "$LOG_FILE")"
    mkdir -p "$BACKUP_DIR"
    touch "$LOG_FILE"
    exec > >(tee -a "$LOG_FILE") 2>&1

    NETWORK_INTERFACE=$(detect_interface)
    DEFAULT_MTU=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo 1500)
    CURRENT_MTU=$DEFAULT_MTU
    CURRENT_DNS=$(_get_live_dns)
}

confirm_action() {
    local message="$1"
    echo -e "${RED}WARNING: $message${NC}"
    read -p "Are you sure? (yes/no): " confirm
    [[ "$confirm" == "yes" || "$confirm" == "y" ]]
}

detect_distro() {
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        DISTRO=$ID
        DISTRO_VERSION=$VERSION_ID
    elif command -v lsb_release >/dev/null 2>&1; then
        DISTRO=$(lsb_release -si | tr '[:upper:]' '[:lower:]')
        DISTRO_VERSION=$(lsb_release -sr)
    else
        DISTRO="unknown"
    fi
}

_detect_systemd_resolved() {
    command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null
}

_get_live_dns() {
    local dns_list=""
    if _detect_systemd_resolved && [[ -n "$NETWORK_INTERFACE" ]]; then
        dns_list=$(resolvectl dns "$NETWORK_INTERFACE" 2>/dev/null | sed 's/^[^:]*:[[:space:]]*//' | tr '\n' ' ')
    fi
    if [[ -z "${dns_list// /}" ]]; then
        dns_list=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ {print $2}' /etc/resolv.conf 2>/dev/null | tr '\n' ' ')
    fi
    echo "${dns_list:-unknown}"
}

_resolved_persist_dns() {
    mkdir -p "$RESOLVED_D_DIR"
    cat > "${RESOLVED_D_DIR}/${NETOPT_TAG}-dns.conf" <<EOF
# Managed by $SCRIPT_NAME
[Resolve]
DNS=$*
EOF
}

_resolved_unpersist_dns() {
    rm -f "${RESOLVED_D_DIR}/${NETOPT_TAG}-dns.conf"
}

# Dynamic memory-page calculator for safe, RAM-aware tcp_mem / udp_mem values
_calc_mem_triplet() {
    local pct_low="$1" pct_press="$2" pct_high="$3"
    local total_kb page_kb total_pages low press high
    total_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
    total_kb=${total_kb:-1048576}
    page_kb=$(( $(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024 ))
    [ "$page_kb" -lt 1 ] && page_kb=4
    total_pages=$(( total_kb / page_kb ))
    low=$(( total_pages * pct_low / 100 ))
    press=$(( total_pages * pct_press / 100 ))
    high=$(( total_pages * pct_high / 100 ))
    [ "$low" -lt 16384 ] && low=16384
    [ "$press" -lt 24576 ] && press=24576
    [ "$high" -lt 32768 ] && high=32768
    echo "$low $press $high"
}

save_config() {
    local dns_serialized=""
    local d
    for d in "${DNS_SERVERS[@]}"; do
        dns_serialized+="\"$d\" "
    done
    cat > "$CONFIG_FILE" <<EOL
MTU="$CURRENT_MTU"
DNS_SERVERS=(${dns_serialized% })
NETWORK_INTERFACE="$NETWORK_INTERFACE"
DISTRO="$DISTRO"
DISTRO_VERSION="$DISTRO_VERSION"
EOL
}

load_config() {
    local detected_iface="$NETWORK_INTERFACE"
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090
        . "$CONFIG_FILE"
        [ -n "${MTU:-}" ] && CURRENT_MTU="$MTU"
        if [[ -z "${NETWORK_INTERFACE:-}" || ! -d "/sys/class/net/$NETWORK_INTERFACE" ]]; then
            NETWORK_INTERFACE="$detected_iface"
        fi
    fi
}

# ==============================================================
# Idempotent sysctl.d drop-in helpers.
# ==============================================================
sysctl_persist() {
    local slug="$1"
    local content="$2"
    local file="${SYSCTL_D_DIR}/${NETOPT_TAG}-${slug}.conf"
    mkdir -p "$SYSCTL_D_DIR"
    {
        echo "# Managed by $SCRIPT_NAME - do not edit by hand, re-run the menu option instead"
        echo "# Feature: $slug | Generated: $(date)"
        echo "$content"
    } > "$file"
    sysctl --system >/dev/null 2>&1
}

sysctl_unpersist() {
    local slug="$1"
    rm -f "${SYSCTL_D_DIR}/${NETOPT_TAG}-${slug}.conf"
}

sysctl_unpersist_all() {
    rm -f "${SYSCTL_D_DIR}/${NETOPT_TAG}-"*.conf
    sysctl --system >/dev/null 2>&1
}

# Removes the BBR Full (WaterWall) standalone profile's files. Called by
# every other BBR/qdisc profile below before it applies its own settings,
# so switching away from BBR Full always cleans it up - and vice versa.
_waterwall_unpersist() {
    rm -f "$WATERWALL_SYSCTL_CONF" "$WATERWALL_MODULES_CONF"
}

_fq_vip_cleanup_aux() {
    rm -f "/etc/modules-load.d/${NETOPT_TAG}-fqvip.conf" \
          "/etc/modprobe.d/${NETOPT_TAG}-fqvip.conf" \
          "/etc/tmpfiles.d/${NETOPT_TAG}-fqvip.conf"
    if grep -q "# netopt fq-vip limits" /etc/security/limits.conf 2>/dev/null; then
        sed -i '/# netopt fq-vip limits/,/# end netopt fq-vip limits/d' /etc/security/limits.conf
    fi
}

show_header() {
    clear
    echo -e "${BLUE}${BOLD}====================================================="
    echo -e "   ${SCRIPT_NAME} ${SCRIPT_VERSION} - ${AUTHOR}"
    echo -e "=====================================================${NC}"
    detect_distro
    echo -e "${YELLOW}Distribution: ${BOLD}$DISTRO $DISTRO_VERSION${NC}"
    echo -e "${YELLOW}Interface: ${BOLD}${NETWORK_INTERFACE:-unknown}${NC}"

    local live_mtu
    live_mtu=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo "unknown")
    if [[ "$live_mtu" != "unknown" && "$live_mtu" != "$CURRENT_MTU" ]]; then
        echo -e "${YELLOW}Current MTU: ${BOLD}$live_mtu${NC} ${YELLOW}(saved config says $CURRENT_MTU - out of sync)${NC}"
        CURRENT_MTU=$live_mtu
    else
        echo -e "${YELLOW}Current MTU: ${BOLD}$live_mtu${NC}"
    fi

    CURRENT_DNS=$(_get_live_dns)
    echo -e "${YELLOW}Current DNS: ${BOLD}$CURRENT_DNS${NC}"

    local bbr_status
    bbr_status=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    if [[ "$bbr_status" == "bbr" ]]; then
        echo -e "${YELLOW}BBR Status: ${GREEN}Enabled${NC}"
    else
        echo -e "${YELLOW}BBR Status: ${RED}Disabled (${bbr_status:-unknown})${NC}"
    fi

    if command -v iptables >/dev/null 2>&1 && iptables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
        local mss_rule
        mss_rule=$(iptables -w -t mangle -S "$TCPMSS_CHAIN" 2>/dev/null | grep -oE '(--set-mss [0-9]+|--clamp-mss-to-pmtu)' | head -n1)
        if [[ -n "$mss_rule" ]]; then
            echo -e "${YELLOW}TCPMSS Clamping: ${GREEN}Active (${mss_rule})${NC}"
        else
            echo -e "${YELLOW}TCPMSS Clamping: ${RED}Disabled${NC}"
        fi
    else
        echo -e "${YELLOW}TCPMSS Clamping: ${RED}Disabled${NC}"
    fi

    if command -v ufw >/dev/null 2>&1; then
        local fw_status
        fw_status=$(ufw status 2>/dev/null | awk '/^Status:/ {print $2; exit}')
        echo -e "${YELLOW}Firewall Status: ${BOLD}${fw_status:-inactive}${NC}"
    elif command -v firewall-cmd >/dev/null 2>&1; then
        local fw_status
        fw_status=$(firewall-cmd --state 2>/dev/null)
        echo -e "${YELLOW}Firewall Status: ${BOLD}${fw_status:-unknown}${NC}"
    else
        echo -e "${YELLOW}Firewall Status: ${BOLD}Not detected${NC}"
    fi

    if command -v iptables >/dev/null 2>&1 && \
       iptables -L INPUT -n 2>/dev/null | awk '$1=="DROP" && $2=="icmp" {found=1} END{exit !found}'; then
        echo -e "${YELLOW}ICMP Ping: ${RED}Blocked${NC}"
    else
        echo -e "${YELLOW}ICMP Ping: ${GREEN}Allowed${NC}"
    fi

    local ipv6_status
    ipv6_status=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
    if [ "$ipv6_status" == "1" ]; then
        echo -e "${YELLOW}IPv6: ${RED}Disabled${NC}"
    else
        echo -e "${YELLOW}IPv6: ${GREEN}Enabled${NC}"
    fi

    if command -v haproxy >/dev/null 2>&1; then
        if systemctl is-active --quiet haproxy 2>/dev/null; then
            echo -e "${YELLOW}HAProxy: ${GREEN}Active${NC}"
        else
            echo -e "${YELLOW}HAProxy: ${YELLOW}Installed (Not running)${NC}"
        fi
    fi
    echo
}

# Validates IPv4 (octets 0-255) and IPv6 (proper hex groups, at most one ::)
validate_ip() {
    local ip="$1"
    if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
        if (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 )); then
            return 0
        fi
        return 1
    fi
    if [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
        [[ "$ip" == *:::* ]] && return 1
        local stripped="${ip/::/}"
        [[ "$stripped" == *::* ]] && return 1
        [[ "$ip" == :[^:]* ]] && return 1
        [[ "$ip" == *[^:]: ]] && return 1
        local IFS=':'
        local parts=($ip)
        local p count=0
        for p in "${parts[@]}"; do
            [[ -z "$p" ]] && continue
            [[ "${#p}" -gt 4 ]] && return 1
            count=$((count + 1))
        done
        if [[ "$ip" == *::* ]]; then
            (( count <= 7 )) && return 0
        else
            (( count == 8 )) && return 0
        fi
    fi
    return 1
}

_test_connectivity() {
    ping -c 2 -W 3 1.1.1.1 >/dev/null 2>&1 || ping -c 2 -W 3 8.8.8.8 >/dev/null 2>&1
}

ping_mtu() {
    read -p "Enter MTU size to test (576-9000, e.g., 1420): " test_mtu
    if [[ "$test_mtu" =~ ^[0-9]+$ ]] && [ "$test_mtu" -ge 576 ] && [ "$test_mtu" -le 9000 ]; then
        echo -e "${YELLOW}Testing ping with MTU=$test_mtu (payload $((test_mtu - 28)) bytes + 28 bytes IP/ICMP header)...${NC}"
        ping -M do -s $((test_mtu - 28)) -c 4 -W 2 1.1.1.1
    else
        echo -e "${RED}Invalid MTU value! Enter a number between 576 and 9000.${NC}"
    fi
}

speed_test() {
    echo -e "\n${YELLOW}Running Network Speed Test...${NC}"
    print_separator
    echo -e "${BLUE}Testing Latency...${NC}"
    local targets=("8.8.8.8" "1.1.1.1" "4.2.2.4")
    local t res
    for t in "${targets[@]}"; do
        echo -n "Ping $t: "
        res=$(ping -c 2 -W 2 "$t" 2>/dev/null | awk -F'/' '/min\/avg\/max/ {print $5" ms"}')
        echo "${res:-Timeout}"
    done
    if command -v dig >/dev/null 2>&1; then
        echo -e "\n${BLUE}Testing DNS Resolution Speed...${NC}"
        local dns=("8.8.8.8" "1.1.1.1" "208.67.222.222")
        local d qtime
        for d in "${dns[@]}"; do
            echo -n "DNS $d: "
            qtime=$(dig google.com @"$d" +stats +time=2 +tries=1 2>/dev/null | awk '/Query time:/ {print $4" ms"}')
            echo "${qtime:-Failed}"
        done
    fi
    echo -e "\n${BLUE}Testing Download Speed...${NC}"
    if command -v curl >/dev/null 2>&1; then
        local urls=("https://speed.hetzner.de/100MB.bin" "https://speed.cloudflare.com/__down?bytes=25000000")
        local u speed mbps
        for u in "${urls[@]}"; do
            echo -n "Testing $u: "
            speed=$(curl -fsSL -o /dev/null -w "%{speed_download}" --connect-timeout 5 -m 12 "$u" 2>/dev/null)
            if [ -n "$speed" ] && awk -v s="$speed" 'BEGIN{exit !(s > 0)}' 2>/dev/null; then
                mbps=$(awk -v s="$speed" 'BEGIN{printf "%.2f", s / 125000}')
                echo "${mbps} Mbps"
                break
            else
                echo "Failed"
            fi
        done
    else
        echo -e "${YELLOW}Curl not available${NC}"
    fi
    echo -e "\n${BLUE}Interface Statistics ($NETWORK_INTERFACE):${NC}"
    local rx_bytes tx_bytes
    rx_bytes=$(cat "/sys/class/net/$NETWORK_INTERFACE/statistics/rx_bytes" 2>/dev/null || echo 0)
    tx_bytes=$(cat "/sys/class/net/$NETWORK_INTERFACE/statistics/tx_bytes" 2>/dev/null || echo 0)
    awk -v rx="$rx_bytes" -v tx="$tx_bytes" 'BEGIN {
        printf "Received: %s bytes (%.2f MB), Transmitted: %s bytes (%.2f MB)\n", rx, rx/1048576, tx, tx/1048576
    }'
    print_separator
    echo -e "${GREEN}Speed test completed!${NC}"
}

_clear_mtu_cron() {
    local target_if="$1"
    if command -v crontab >/dev/null 2>&1; then
        local existing
        existing=$(crontab -l 2>/dev/null || true)
        if echo "$existing" | grep -qE "@reboot.*ip link set mtu .* dev ${target_if}([[:space:]]|$)"; then
            echo "$existing" | grep -vE "@reboot.*ip link set mtu .* dev ${target_if}([[:space:]]|$)" | crontab -
        fi
    fi
}

configure_mtu() {
    local new_mtu=$1
    local old_mtu
    old_mtu=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo "$DEFAULT_MTU")
    if [[ ! "$new_mtu" =~ ^[0-9]+$ ]] || [ "$new_mtu" -lt 576 ] || [ "$new_mtu" -gt 9000 ]; then
        echo -e "${RED}Invalid MTU (576-9000).${NC}"; return 1
    fi
    if ! ip link set dev "$NETWORK_INTERFACE" mtu "$new_mtu"; then
        echo -e "${RED}Failed to set temporary MTU!${NC}"; return 1
    fi
    if ! _test_connectivity; then
        echo -e "${RED}Connectivity failed, rolling back MTU to $old_mtu...${NC}"
        ip link set dev "$NETWORK_INTERFACE" mtu "$old_mtu"
        return 1
    fi
    local config_applied=false

    if [[ -d /etc/netplan ]] && command -v netplan >/dev/null 2>&1; then
        local f backup_f
        f=$(grep -l "${NETWORK_INTERFACE}:" /etc/netplan/*.yaml 2>/dev/null | head -n1)
        [ -z "$f" ] && f=$(ls /etc/netplan/*.yaml 2>/dev/null | head -n1)
        if [ -f "$f" ]; then
            backup_f="$f.backup.$(date +%Y%m%d_%H%M%S)"
            cp "$f" "$backup_f"
            if grep -qE "^[[:space:]]*${NETWORK_INTERFACE}:" "$f"; then
                local iface_indent indent iface_len
                iface_indent=$(awk -v iface="${NETWORK_INTERFACE}:" '
                    $0 ~ "^[[:space:]]*"iface {
                        match($0, /^[[:space:]]*/);
                        print substr($0, 1, RLENGTH);
                        exit
                    }' "$f")
                indent="${iface_indent}  "
                iface_len=${#iface_indent}
                # NOTE: the end-of-block check compares each subsequent line's
                # indentation to this interface's own indentation (iface_len),
                # not to column 0. A plain "^[^[:space:]]" column-0 check would
                # treat a sibling interface (e.g. the next device, which is
                # still indented under "ethernets:") as still being inside
                # this interface's block, and the mtu line would end up
                # nested under the WRONG interface (or its last list item).
                awk -v iface="${NETWORK_INTERFACE}:" -v mtu="$new_mtu" -v ind="$indent" -v ilen="$iface_len" '
                    BEGIN { in_if=0; done_mtu=0 }
                    $0 ~ "^[[:space:]]*"iface {
                        in_if=1; done_mtu=0; print; next
                    }
                    in_if && /^[[:space:]]*mtu:/ {
                        print ind "mtu: " mtu; done_mtu=1; next
                    }
                    in_if {
                        match($0, /^[[:space:]]*/)
                        cur_indent = RLENGTH
                        if (cur_indent < length($0) && cur_indent <= ilen) {
                            if (!done_mtu) print ind "mtu: " mtu
                            in_if=0
                        }
                    }
                    { print }
                    END { if (in_if && !done_mtu) print ind "mtu: " mtu }
                ' "$backup_f" > "$f"
                if netplan generate >/dev/null 2>&1 && netplan apply >/dev/null 2>&1; then
                    config_applied=true
                else
                    cp "$backup_f" "$f"
                    echo -e "${YELLOW}Netplan validation failed; restored original YAML.${NC}"
                fi
            fi
        fi
    fi

    if [ "$config_applied" = false ] && command -v nmcli >/dev/null 2>&1 && \
       (systemctl is-active --quiet NetworkManager 2>/dev/null || pgrep -x NetworkManager >/dev/null); then
        local con_name con_type mtu_prop
        con_name=$(nmcli -t -f GENERAL.CONNECTION dev show "$NETWORK_INTERFACE" 2>/dev/null | cut -d: -f2-)
        if [[ -n "$con_name" && "$con_name" != "--" ]]; then
            # The MTU property key is connection-type specific in NetworkManager;
            # hard-coding 802-3-ethernet.mtu silently no-ops on Wi-Fi links.
            con_type=$(nmcli -t -f connection.type con show "$con_name" 2>/dev/null | cut -d: -f2-)
            case "$con_type" in
                802-11-wireless) mtu_prop="802-11-wireless.mtu" ;;
                *) mtu_prop="802-3-ethernet.mtu" ;;
            esac
            nmcli con mod "$con_name" "$mtu_prop" "$new_mtu" 2>/dev/null || true
            nmcli con up "$con_name" >/dev/null 2>&1 && config_applied=true
        fi
    fi

    if [ "$config_applied" = false ] && [[ -f /etc/network/interfaces ]]; then
        cp /etc/network/interfaces "/etc/network/interfaces.backup.$(date +%Y%m%d_%H%M%S)"
        # Scope the existing-mtu-line check (and any replacement) to THIS
        # interface's own stanza. The previous version searched/replaced
        # "mtu" lines anywhere in the file, so if a different interface
        # already had an mtu line, this would silently rewrite that other
        # interface's MTU instead of the one the user asked for.
        local iface_block has_mtu_in_scope=0
        iface_block=$(awk -v iface="$NETWORK_INTERFACE" '
            $0 ~ "^[[:space:]]*iface[[:space:]]+"iface"[[:space:]]+inet" { in_if=1; next }
            in_if && /^[[:space:]]*(auto|allow-|iface|mapping|source)[[:space:]]/ { in_if=0 }
            in_if { print }
        ' /etc/network/interfaces)
        if [[ -n "$iface_block" ]] && echo "$iface_block" | grep -qE "^[[:space:]]*mtu[[:space:]]+"; then
            has_mtu_in_scope=1
        fi
        if [ "$has_mtu_in_scope" -eq 1 ]; then
            awk -v iface="$NETWORK_INTERFACE" -v mtu="$new_mtu" '
                $0 ~ "^[[:space:]]*iface[[:space:]]+"iface"[[:space:]]+inet" { in_if=1; print; next }
                in_if && /^[[:space:]]*(auto|allow-|iface|mapping|source)[[:space:]]/ { in_if=0 }
                in_if && /^[[:space:]]*mtu[[:space:]]+/ { print "    mtu " mtu; next }
                { print }
            ' /etc/network/interfaces > /etc/network/interfaces.tmp && \
                mv /etc/network/interfaces.tmp /etc/network/interfaces
        else
            sed -i "/iface $NETWORK_INTERFACE inet/a\    mtu $new_mtu" /etc/network/interfaces
        fi
        systemctl restart networking >/dev/null 2>&1 && config_applied=true
    fi

    _clear_mtu_cron "$NETWORK_INTERFACE"

    if [ "$config_applied" = false ]; then
        echo -e "${YELLOW}Permanent MTU not set, only runtime.${NC}"
    fi

    CURRENT_MTU=$new_mtu
    save_config
    echo -e "${GREEN}MTU set to $new_mtu${NC}"
}

# ========== Hetzner MTU fixer ==========
hetzner_mtu_fixer() {
    local target_if="eth0"
    if ! ip link show "$target_if" >/dev/null 2>&1; then
        echo -e "${YELLOW}No eth0 on this box, using the detected default interface instead: $NETWORK_INTERFACE${NC}"
        target_if="$NETWORK_INTERFACE"
    fi
    echo -e "${YELLOW}Running: ip link set dev $target_if mtu 1500${NC}"
    if ip link set dev "$target_if" mtu 1500; then
        echo -e "${GREEN}MTU set to 1500 on $target_if.${NC}"
    else
        echo -e "${RED}Failed to set MTU on $target_if.${NC}"
        return 1
    fi
    _clear_mtu_cron "$target_if"
    if [[ "$target_if" == "$NETWORK_INTERFACE" ]]; then
        CURRENT_MTU=1500
        save_config
    fi
    read -p "Also persist 1500 across reboots (netplan/NetworkManager)? (y/n): " p
    if [[ "$p" =~ ^[Yy]$ ]]; then
        local saved_if="$NETWORK_INTERFACE"
        NETWORK_INTERFACE="$target_if"
        configure_mtu 1500
        NETWORK_INTERFACE="$saved_if"
    fi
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
    if command -v host >/dev/null 2>&1; then
        timeout 3 host -W 2 example.com "$server" >/dev/null 2>&1
        return $?
    fi
    local plain="${server%%%*}"
    timeout 2 bash -c "exec 3<>/dev/tcp/$plain/53" 2>/dev/null
    return $?
}

# ================== DNS Configuration (supports IPv4 & IPv6) ==================
configure_dns() {
    echo -e "\n${YELLOW}DNS Configuration (supports IPv4 and IPv6)${NC}"
    print_separator

    echo -e "${BLUE}Enter the DNS servers you want to use (IPv4 or IPv6):${NC}"
    read -p "Primary DNS: " dns1
    local dns1_base="${dns1%%%*}"
    if ! validate_ip "$dns1_base"; then
        echo -e "${RED}Invalid IP address!${NC}"
        return 1
    fi

    read -p "Secondary DNS (optional, press Enter to skip): " dns2
    local dns2_base=""
    [ -n "$dns2" ] && dns2_base="${dns2%%%*}"

    local new_dns=("$dns1")
    if [ -n "$dns2" ]; then
        if validate_ip "$dns2_base"; then
            new_dns+=("$dns2")
        else
            echo -e "${RED}Invalid secondary DNS IP, ignoring it.${NC}"
        fi
    fi

    local i d
    for i in "${!new_dns[@]}"; do
        d="${new_dns[$i]}"
        if [[ "$d" =~ ^[fF][eE][89aAbB][0-9a-fA-F]: ]] && [[ "$d" != *%* ]]; then
            new_dns[$i]="${d}%${NETWORK_INTERFACE}"
            echo -e "${YELLOW}Link-local address needs an interface scope, using: ${new_dns[$i]}${NC}"
        fi
    done

    local resolv_bak=""
    if _detect_systemd_resolved; then
        echo -e "${YELLOW}systemd-resolved detected - configuring via resolvectl.${NC}"
        if resolvectl dns "$NETWORK_INTERFACE" "${new_dns[@]}" && \
           resolvectl domain "$NETWORK_INTERFACE" '~.'; then
            echo -e "${GREEN}resolvectl accepted the new servers.${NC}"
        else
            echo -e "${RED}resolvectl rejected the servers. Nothing changed.${NC}"
            return 1
        fi
    else
        echo -e "${YELLOW}systemd-resolved not active - writing /etc/resolv.conf directly.${NC}"
        if [ -L /etc/resolv.conf ]; then
            echo -e "${YELLOW}Note: /etc/resolv.conf is a symlink and will be replaced with a plain file.${NC}"
        fi
        if [ -f /etc/resolv.conf ]; then
            resolv_bak=$(mktemp)
            cp -a /etc/resolv.conf "$resolv_bak" 2>/dev/null || true
        fi
        chattr -i /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        cat > /etc/resolv.conf <<EOF
# Generated by $SCRIPT_NAME
# $(date)
EOF
        for d in "${new_dns[@]}"; do
            echo "nameserver $d" >> /etc/resolv.conf
        done
        cat >> /etc/resolv.conf <<EOF
options rotate timeout:2 attempts:3
options single-request-reopen
EOF
    fi

    echo -e "${YELLOW}Testing the new servers before committing...${NC}"
    local reachable=0
    for d in "${new_dns[@]}"; do
        if _dns_reachable "$d"; then
            reachable=1
            echo -e "${GREEN}  $d: OK${NC}"
        else
            echo -e "${RED}  $d: no response${NC}"
        fi
    done

    if [[ "$reachable" -eq 0 ]]; then
        echo -e "${RED}None of the entered DNS servers responded - rolling back so DNS doesn't break.${NC}"
        if _detect_systemd_resolved; then
            resolvectl revert "$NETWORK_INTERFACE" 2>/dev/null
        elif [[ -n "$resolv_bak" && -f "$resolv_bak" ]]; then
            cp -a "$resolv_bak" /etc/resolv.conf
            rm -f "$resolv_bak"
        else
            reset_dns
        fi
        return 1
    fi

    [ -n "$resolv_bak" ] && rm -f "$resolv_bak"

    if _detect_systemd_resolved; then
        _resolved_persist_dns "${new_dns[@]}"
    else
        chattr +i /etc/resolv.conf 2>/dev/null || \
            echo -e "${YELLOW}Warning: could not set resolv.conf immutable (chattr +i).${NC}"
    fi

    DNS_SERVERS=("${new_dns[@]}")
    CURRENT_DNS=$(_get_live_dns)
    save_config

    echo -e "\n${GREEN}DNS updated successfully.${NC}"
    echo -e "${GREEN}Current DNS servers: ${DNS_SERVERS[*]}${NC}"
}

reset_dns() {
    echo -e "${YELLOW}Resetting DNS to default...${NC}"
    _resolved_unpersist_dns
    if _detect_systemd_resolved; then
        resolvectl revert "$NETWORK_INTERFACE" 2>/dev/null
        resolvectl dns "$NETWORK_INTERFACE" 8.8.8.8 8.8.4.4 2>/dev/null
    else
        chattr -i /etc/resolv.conf 2>/dev/null || true
        cat > /etc/resolv.conf <<EOF
# $SCRIPT_NAME - Default DNS
nameserver 8.8.8.8
nameserver 8.8.4.4
EOF
    fi
    DNS_SERVERS=("8.8.8.8" "8.8.4.4")
    CURRENT_DNS=$(_get_live_dns)
    save_config
    echo -e "${GREEN}DNS reset to default (Google DNS)${NC}"
}

# ========== Full DNS reset (systemd-resolved) ==========
reset_full_dns() {
    echo -e "${YELLOW}Full DNS reset via systemd-resolved...${NC}"
    print_separator
    if ! command -v systemctl >/dev/null 2>&1 || ! systemctl list-unit-files 2>/dev/null | grep -q systemd-resolved; then
        echo -e "${RED}systemd-resolved isn't present on this system - nothing to restart.${NC}"
        echo -e "${YELLOW}Use 'Configure DNS' or 'Show Current DNS' instead.${NC}"
        return 1
    fi
    systemctl restart systemd-resolved
    if command -v resolvectl >/dev/null 2>&1; then
        resolvectl flush-caches
        resolvectl status
    fi
}

show_dns() {
    echo -e "\n${YELLOW}Current DNS Configuration:${NC}"
    print_separator
    echo -e "${BOLD}/etc/resolv.conf:${NC}"
    if [ -f /etc/resolv.conf ]; then
        while IFS= read -r line; do
            echo "  $line"
        done < /etc/resolv.conf
    else
        echo -e "  ${RED}File not found${NC}"
    fi

    print_separator
    echo -e "${BOLD}DNS Service Status:${NC}"
    local services=("systemd-resolved" "NetworkManager" "dnsmasq" "unbound" "bind9")
    local svc
    for svc in "${services[@]}"; do
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            echo -e "  $svc: ${GREEN}Active${NC}"
        elif systemctl is-enabled --quiet "$svc" 2>/dev/null; then
            echo -e "  $svc: ${YELLOW}Enabled (not running)${NC}"
        else
            echo -e "  $svc: ${RED}Inactive${NC}"
        fi
    done

    if _detect_systemd_resolved; then
        print_separator
        echo -e "${BOLD}resolvectl status for $NETWORK_INTERFACE:${NC}"
        resolvectl status "$NETWORK_INTERFACE" 2>/dev/null
    fi

    print_separator
    echo -e "${BOLD}Configured DNS Servers:${NC}"
    local dns
    for dns in "${DNS_SERVERS[@]}"; do
        echo "  $dns"
    done
}

# ========== BBR (Stable TCP Profile) ==========
install_bbr() {
    echo -e "${YELLOW}Installing/optimizing BBR for stable TCP...${NC}"
    print_separator

    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        modprobe tcp_bbr 2>/dev/null
    fi
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}This kernel doesn't support BBR (tcp_bbr module unavailable). Aborting.${NC}"
        return 1
    fi

    sysctl_unpersist "fqcodel"
    sysctl_unpersist "fqvip"
    _waterwall_unpersist

    local content
    content=$(cat <<'EOT'
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 60
net.ipv4.tcp_keepalive_probes = 10
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 16384
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_max_tw_buckets = 200000
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOT
)
    sysctl_persist "bbr" "$content"
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$NETWORK_INTERFACE" root fq 2>/dev/null

    local cc qd
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    if [[ "$cc" == "bbr" ]]; then
        echo -e "${GREEN}BBR active now. congestion_control=$cc  default_qdisc=$qd${NC}"
    else
        echo -e "${YELLOW}Sysctl applied but congestion_control currently reports: $cc${NC}"
    fi
    echo -e "${YELLOW}Note: uses fq qdisc (recommended pairing for accurate BBR packet pacing).${NC}"
}

uninstall_bbr() {
    echo -e "${YELLOW}Uninstalling BBR and restoring previous settings...${NC}"
    print_separator

    sysctl_unpersist "bbr"
    sysctl_unpersist "fqcodel"
    sysctl_unpersist "fqvip"
    _fq_vip_cleanup_aux
    _waterwall_unpersist

    local backup
    backup=$(ls -1t /etc/sysctl.conf.backup.* 2>/dev/null | head -n1)
    if [ -n "$backup" ]; then
        echo -e "${YELLOW}Restoring legacy backup file: $backup${NC}"
        cp "$backup" /etc/sysctl.conf
    elif grep -q "# BBR Optimization - Added by $SCRIPT_NAME" /etc/sysctl.conf 2>/dev/null; then
        sed -i "/# BBR Optimization - Added by $SCRIPT_NAME/,/net.core.wmem_max=16777216/d" /etc/sysctl.conf
        echo -e "${YELLOW}Removed legacy BBR block from /etc/sysctl.conf${NC}"
    fi

    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true

    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    echo -e "${GREEN}Current congestion control: ${cc}${NC}"
    echo -e "${GREEN}BBR uninstall / rollback completed.${NC}"
}

# ========== UDP packet-loss / drop optimizer ==========
udp_optimizer() {
    echo -e "${YELLOW}UDP packet-loss / drop optimizer${NC}"
    print_separator
    echo -e "${BLUE}Heads up: BBR is a TCP-only congestion-control algorithm - the kernel has${NC}"
    echo -e "${BLUE}no equivalent for UDP. What actually cuts UDP packet loss/drops at the OS${NC}"
    echo -e "${BLUE}layer is larger socket buffers, RAM-scaled UDP memory limits, and higher${NC}"
    echo -e "${BLUE}NAPI processing budget (useful for WireGuard/QUIC/UDP tunnels).${NC}"
    print_separator

    local udp_mem_vals
    udp_mem_vals=$(_calc_mem_triplet 10 15 25)

    local content
    content=$(cat <<EOT
net.ipv4.udp_mem = ${udp_mem_vals}
net.ipv4.udp_rmem_min = 131072
net.ipv4.udp_wmem_min = 131072
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.optmem_max = 2097152
net.core.netdev_max_backlog = 32768
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
EOT
)
    sysctl_persist "udp" "$content"

    if command -v ethtool >/dev/null 2>&1; then
        local max_rx max_tx
        max_rx=$(ethtool -g "$NETWORK_INTERFACE" 2>/dev/null | awk '/^RX:/{print $2; exit}')
        max_tx=$(ethtool -g "$NETWORK_INTERFACE" 2>/dev/null | awk '/^TX:/{print $2; exit}')
        if [[ "$max_rx" =~ ^[0-9]+$ && "$max_rx" -gt 0 ]]; then
            ethtool -G "$NETWORK_INTERFACE" rx "$max_rx" 2>/dev/null && \
                echo -e "${GREEN}RX ring buffer raised to driver max ($max_rx) on $NETWORK_INTERFACE${NC}"
        fi
        if [[ "$max_tx" =~ ^[0-9]+$ && "$max_tx" -gt 0 ]]; then
            ethtool -G "$NETWORK_INTERFACE" tx "$max_tx" 2>/dev/null && \
                echo -e "${GREEN}TX ring buffer raised to driver max ($max_tx) on $NETWORK_INTERFACE${NC}"
        fi
    fi

    echo -e "${GREEN}UDP buffer/queue tuning applied and persisted (udp_mem: $udp_mem_vals).${NC}"
    local after
    after=$(grep -i '^Udp:' -A1 /proc/net/snmp 2>/dev/null | tail -1)
    echo -e "${YELLOW}Udp: counters right now (RcvbufErrors = OS-level UDP drops so far):${NC}"
    echo "  snapshot: $after"
}

# ========== TCP noise fixer ==========
tcp_noise_fixer() {
    echo -e "${YELLOW}TCP noise / instability fixer${NC}"
    echo -e "${BLUE}Makes TCP more tolerant of reordering, jitter and spurious-loss signals${NC}"
    echo -e "${BLUE}from noisy links/tunnels using RACK-TLP, F-RTO and higher reordering${NC}"
    echo -e "${BLUE}thresholds without increasing congestion-control aggressiveness.${NC}"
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
net.ipv4.tcp_syn_retries = 6
net.ipv4.tcp_synack_retries = 5
net.ipv4.tcp_orphan_retries = 3
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_moderate_rcvbuf = 1
EOT
)
    sysctl_persist "noise" "$content"
    echo -e "${GREEN}Applied.${NC}"
    echo -e "${YELLOW}Trade-off worth knowing: raising tcp_reordering delays fast-retransmit${NC}"
    echo -e "${YELLOW}slightly, which is a net win on reordering-prone tunnels but means real${NC}"
    echo -e "${YELLOW}loss on a genuinely bad link is noticed a little later.${NC}"
}

self_update() {
    echo -e "${YELLOW}Local version: $SCRIPT_VERSION${NC}"
    echo -e "${YELLOW}10.6: Added 'BBR Full' - a standalone WaterWall-tuned BBR profile that${NC}"
    echo -e "${YELLOW}applies ONLY its own fixed sysctl values (no merging with other profiles).${NC}"
    echo -e "${YELLOW}10.5: Added auto-benchmark for fastest/most stable TCPMSS (PMTU + speed +${NC}"
    echo -e "${YELLOW}retransmits + jitter) and live tcpdump SYN MSS verification tool.${NC}"
}

manage_firewall() {
    echo -e "\n${YELLOW}Firewall Management${NC}"
    if ! command -v ufw >/dev/null 2>&1 && ! command -v firewall-cmd >/dev/null 2>&1; then
        echo -e "${RED}Neither ufw nor firewalld is installed on this system.${NC}"
        return 1
    fi
    echo -e "1) Enable Firewall"
    echo -e "2) Disable Firewall"
    echo -e "3) Open Port"
    echo -e "4) Close Port"
    echo -e "5) List Open Ports"
    echo -e "6) Back"
    read -p "Choice [1-6]: " fw
    case $fw in
        1)
            if command -v ufw >/dev/null 2>&1; then ufw enable
            elif command -v firewall-cmd >/dev/null 2>&1; then systemctl enable --now firewalld; fi
            ;;
        2)
            if command -v ufw >/dev/null 2>&1; then ufw disable
            elif command -v firewall-cmd >/dev/null 2>&1; then systemctl disable --now firewalld; fi
            ;;
        3)
            read -p "Port (1-65535): " port
            if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
                echo -e "${RED}Invalid port number.${NC}"; return 1
            fi
            read -p "Protocol (tcp/udp, default tcp): " proto; proto=${proto:-tcp}
            if [[ "$proto" != "tcp" && "$proto" != "udp" ]]; then
                echo -e "${RED}Invalid protocol (use tcp or udp).${NC}"; return 1
            fi
            if command -v ufw >/dev/null 2>&1; then ufw allow "$port"/"$proto"
            elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --permanent --add-port="$port"/"$proto"; firewall-cmd --reload; fi
            ;;
        4)
            read -p "Port (1-65535): " port
            if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
                echo -e "${RED}Invalid port number.${NC}"; return 1
            fi
            read -p "Protocol (tcp/udp, default tcp): " proto; proto=${proto:-tcp}
            if [[ "$proto" != "tcp" && "$proto" != "udp" ]]; then
                echo -e "${RED}Invalid protocol (use tcp or udp).${NC}"; return 1
            fi
            if command -v ufw >/dev/null 2>&1; then ufw deny "$port"/"$proto"
            elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --permanent --remove-port="$port"/"$proto"; firewall-cmd --reload; fi
            ;;
        5)
            if command -v ufw >/dev/null 2>&1; then ufw status verbose
            elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --list-all; fi
            ;;
        6) return 0 ;;
        *) echo -e "${RED}Invalid choice.${NC}" ;;
    esac
}

# ========== IPv6 ==========
_ipv6_apply() {
    local val="$1"   # 0 = enable, 1 = disable
    local ok=1
    sysctl -w net.ipv6.conf.all.disable_ipv6="$val" >/dev/null 2>&1 || ok=0
    sysctl -w net.ipv6.conf.default.disable_ipv6="$val" >/dev/null 2>&1 || ok=0
    sysctl -w net.ipv6.conf.lo.disable_ipv6="$val" >/dev/null 2>&1 || ok=0

    local f
    for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [ -e "$f" ] || continue
        echo "$val" > "$f" 2>/dev/null || ok=0
    done

    if [[ "$val" == "1" ]]; then
        local ifpath ifname
        for ifpath in /sys/class/net/*; do
            [ -e "$ifpath" ] || continue
            ifname=$(basename "$ifpath")
            [[ "$ifname" == "lo" ]] && continue
            ip -6 addr flush dev "$ifname" scope global 2>/dev/null
        done
    fi
    [[ "$ok" == "1" ]]
}

_clean_sysctl_conf_ipv6() {
    if [ -f /etc/sysctl.conf ]; then
        sed -i -E '/^[[:space:]]*net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=/d' /etc/sysctl.conf
    fi
}

manage_ipv6() {
    echo -e "\n${YELLOW}IPv6 Management${NC}"
    echo -e "1) Disable IPv6"
    echo -e "2) Enable IPv6"
    echo -e "3) Back"
    read -p "Choice [1-3]: " c
    case $c in
        1)
            if _ipv6_apply 1; then
                echo -e "${GREEN}IPv6 disabled on all current interfaces.${NC}"
            else
                echo -e "${RED}One or more sysctl writes failed - see any errors above.${NC}"
            fi
            local live
            live=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
            echo -e "${YELLOW}Verified state (net.ipv6.conf.all.disable_ipv6): $live${NC}"
            read -p "Persist across reboot? (y/n): " persist
            if [[ "$persist" =~ ^[Yy]$ ]]; then
                _clean_sysctl_conf_ipv6
                sysctl_persist "ipv6-disable" "net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1"
                echo -e "${GREEN}Persisted across reboots.${NC}"
            fi
            ;;
        2)
            _ipv6_apply 0
            sysctl_unpersist "ipv6-disable"
            _clean_sysctl_conf_ipv6
            echo -e "${GREEN}IPv6 re-enabled. A reboot (or networking restart) may be needed to get${NC}"
            echo -e "${GREEN}addresses back via SLAAC/DHCPv6.${NC}"
            ;;
        3) return 0 ;;
        *) echo -e "${RED}Invalid choice.${NC}" ;;
    esac
}

# ==============================================================
# TCP MUX Configuration (Enhanced)
# ==============================================================
configure_tcp_mux() {
    echo -e "${YELLOW}Configuring TCP MUX with advanced stability & performance settings...${NC}"

    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        modprobe tcp_bbr 2>/dev/null
    fi
    local cc="cubic"
    sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr && cc="bbr"

    local mux_config="/etc/tcp_mux.conf"
    cat > "$mux_config" <<EOT
# TCP MUX Config - Advanced
remote_addr = "0.0.0.0:3080"
transport = "tcpmux"
token = "your_token"
connection_pool = 8
keepalive_period = 75
dial_timeout = 10
retry_interval = 3
nodelay = true
mux_version = 1
mux_framesize = 32768
mux_receivebuffer = 4194304
mux_streambuffer = 65536
heartbeat = 40
channel_size = 2048
mux_con = 8
EOT

    echo -e "${BLUE}Applying advanced sysctl settings for low latency and high throughput...${NC}"

    local content
    content=$(cat <<EOT
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_max_syn_backlog = 16384
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_congestion_control = ${cc}
net.core.default_qdisc = fq
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 60
net.ipv4.tcp_keepalive_probes = 10
EOT
)
    sysctl_persist "tcpmux" "$content"
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$NETWORK_INTERFACE" root fq 2>/dev/null

    echo -e "${GREEN}TCP MUX configured with performance optimizations (cc=$cc, persisted).${NC}"
}

system_reboot() {
    if ! confirm_action "Reboot system now?"; then echo -e "${YELLOW}Cancelled.${NC}"; return; fi
    save_config
    echo -e "${RED}Rebooting in 3s...${NC}"; sleep 3; reboot
}

find_best_mtu() {
    echo -e "${YELLOW}Finding best MTU (testing key standard & tunnel sizes: 1500 down to 1280)...${NC}"
    local target="1.1.1.1"
    ping -c 1 -W 2 "$target" >/dev/null 2>&1 || target="8.8.8.8"

    local candidates=(1500 1492 1480 1476 1460 1450 1440 1420 1400 1380 1360 1340 1320 1300 1280)
    local best_mtu="" best_time="999999" tmp_out mtu payload avg
    tmp_out=$(mktemp)

    for mtu in "${candidates[@]}"; do
        payload=$((mtu - 28))
        echo -ne "MTU $mtu: "
        if ping -M do -s "$payload" -c 2 -W 2 "$target" >"$tmp_out" 2>&1; then
            avg=$(awk -F'/' '/min\/avg\/max/ {print $5}' "$tmp_out")
            if [ -z "$avg" ]; then
                echo "OK"
                [ -z "$best_mtu" ] && best_mtu=$mtu
                continue
            fi
            echo "${avg} ms"
            if [ -z "$best_mtu" ] || awk -v a="$avg" -v b="$best_time" 'BEGIN{exit !(a < b - 1.0)}'; then
                best_time="$avg"
                best_mtu="$mtu"
            fi
        else
            echo "Failed (fragmentation needed)"
        fi
    done
    rm -f "$tmp_out"

    if [ -z "$best_mtu" ]; then
        echo -e "${RED}No stable MTU found${NC}"
        return 1
    fi
    echo -e "${GREEN}Best MTU: $best_mtu (${best_time} ms)${NC}"
    read -p "Apply this MTU? (y/n): " a
    [[ "$a" =~ ^[Yy]$ ]] && configure_mtu "$best_mtu"
}

github_fixer() {
    echo -e "${YELLOW}Adding GitHub raw CDN to /etc/hosts...${NC}"
    local entry="185.199.108.133 raw.githubusercontent.com"
    if grep -qE '[[:space:]]raw\.githubusercontent\.com([[:space:]]|$)' /etc/hosts 2>/dev/null; then
        echo -e "${YELLOW}Entry already exists. Updating...${NC}"
        sed -i -E '/[[:space:]]raw\.githubusercontent\.com([[:space:]]|$)/d' /etc/hosts
    fi
    printf '%s\n' "$entry" >> /etc/hosts
    echo -e "${GREEN}GitHub fix applied.${NC}"
}

uninstall_haproxy_full() {
    if ! confirm_action "Uninstall HAProxy completely?"; then return; fi
    echo -e "${YELLOW}Stopping and removing HAProxy...${NC}"
    systemctl stop haproxy 2>/dev/null || true
    systemctl disable haproxy 2>/dev/null || true
    if command -v apt-get >/dev/null 2>&1; then
        apt-get purge -y haproxy 2>/dev/null
        apt-get autoremove -y 2>/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf remove -y haproxy 2>/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum remove -y haproxy 2>/dev/null
    fi
    echo -e "${GREEN}HAProxy completely removed.${NC}"
}

timezone_fixer() {
    echo -e "${YELLOW}Setting timezone to Asia/Tehran...${NC}"
    if command -v timedatectl >/dev/null 2>&1 && timedatectl set-timezone Asia/Tehran 2>/dev/null; then
        local tz
        tz=$(timedatectl 2>/dev/null | awk '/Time zone:/ {print $3}')
        echo -e "${GREEN}Timezone set to ${tz:-Asia/Tehran}${NC}"
    else
        echo -e "${YELLOW}timedatectl not available, setting /etc/localtime manually...${NC}"
        ln -sf /usr/share/zoneinfo/Asia/Tehran /etc/localtime
        echo "Asia/Tehran" > /etc/timezone 2>/dev/null || true
        echo -e "${GREEN}Timezone set to $(date +%Z) (Asia/Tehran)${NC}"
    fi
}

# BBR + fq_codel: alternate high-throughput profile (RAM-scaled)
bbr_fq_codel() {
    echo -e "${YELLOW}Applying BBR + fq_codel high-throughput profile...${NC}"
    print_separator

    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        modprobe tcp_bbr 2>/dev/null
    fi
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}This kernel doesn't support BBR (tcp_bbr module unavailable). Aborting.${NC}"
        return 1
    fi

    sysctl_unpersist "bbr"
    sysctl_unpersist "fqvip"
    _waterwall_unpersist

    local total_mb conntrack_max conntrack_hash tcp_mem_vals
    total_mb=$(awk '/^MemTotal:/ {printf "%d", $2/1024; exit}' /proc/meminfo 2>/dev/null)
    total_mb=${total_mb:-1024}

    if [ "$total_mb" -ge 8000 ]; then
        conntrack_max=1048576
        conntrack_hash=262144
    elif [ "$total_mb" -ge 3500 ]; then
        conntrack_max=524288
        conntrack_hash=131072
    elif [ "$total_mb" -ge 1800 ]; then
        conntrack_max=262144
        conntrack_hash=65536
    else
        conntrack_max=131072
        conntrack_hash=32768
    fi

    tcp_mem_vals=$(_calc_mem_triplet 15 25 35)

    modprobe nf_conntrack 2>/dev/null || true
    if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
        echo "$conntrack_hash" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null
    fi

    local content
    content=$(cat <<EOT
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq_codel
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_mem = ${tcp_mem_vals}
net.netfilter.nf_conntrack_max = ${conntrack_max}
net.ipv4.ip_local_port_range = 10240 65535
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 32768
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_tw_reuse = 1
fs.file-max = 2097152
EOT
)
    sysctl_persist "fqcodel" "$content"
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null

    if ! grep -q "# netopt soft nofile" /etc/security/limits.conf 2>/dev/null; then
        cat >> /etc/security/limits.conf <<EOT
# netopt soft nofile - added by $SCRIPT_NAME
- soft nofile 1048576
- hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOT
    fi
    echo -e "${GREEN}BBR+fq_codel profile applied (conntrack=$conntrack_max, tcp_mem=$tcp_mem_vals).${NC}"
    echo -e "${YELLOW}This uses fq_codel (better for mixed/bufferbloat-heavy traffic). For pure${NC}"
    echo -e "${YELLOW}BBR pacing accuracy, use 'Install BBR Optimization' instead (uses fq).${NC}"
}

# ========== fq VIP (Persistent) ==========
fq_vip() {
    echo -e "${YELLOW}Applying fq VIP profile (persisted across reboots)...${NC}"
    print_separator

    modprobe tcp_bbr 2>/dev/null || true
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}This kernel doesn't support BBR (tcp_bbr module unavailable). Aborting.${NC}"
        return 1
    fi

    modprobe nf_conntrack 2>/dev/null || true

    sysctl_unpersist "bbr"
    sysctl_unpersist "fqcodel"
    _waterwall_unpersist

    mkdir -p /etc/modules-load.d /etc/modprobe.d /etc/tmpfiles.d
    cat > "/etc/modules-load.d/${NETOPT_TAG}-fqvip.conf" <<EOT
# Managed by $SCRIPT_NAME (fq VIP)
tcp_bbr
nf_conntrack
EOT

    cat > "/etc/modprobe.d/${NETOPT_TAG}-fqvip.conf" <<EOT
# Managed by $SCRIPT_NAME (fq VIP)
options nf_conntrack hashsize=1012144
EOT
    cat > "/etc/tmpfiles.d/${NETOPT_TAG}-fqvip.conf" <<EOT
# Managed by $SCRIPT_NAME (fq VIP)
w /sys/module/nf_conntrack/parameters/hashsize - - - - 1012144
EOT

    if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
        echo 1012144 > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null
    fi
    if [ -w /proc/sys/net/netfilter/nf_conntrack_expect_max ]; then
        echo 65535 > /proc/sys/net/netfilter/nf_conntrack_expect_max 2>/dev/null
    fi

    local content
    content=$(cat <<'EOT'
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.core.default_qdisc = fq_codel
net.netfilter.nf_conntrack_max = 4048576
net.netfilter.nf_conntrack_expect_max = 65535
net.ipv4.ip_local_port_range = 10240 65535
net.core.somaxconn = 65535
net.core.rmem_max = 268435456
net.core.wmem_max = 268435456
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_mem = 2097152 3145728 4194304
net.ipv4.tcp_slow_start_after_idle = 0
fs.file-max = 2048576
EOT
)
    sysctl_persist "fqvip" "$content"
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$NETWORK_INTERFACE" root fq_codel 2>/dev/null

    if grep -q "# netopt soft nofile" /etc/security/limits.conf 2>/dev/null; then
        sed -i '/# netopt soft nofile/,/root hard nofile 1048576/d' /etc/security/limits.conf
    fi
    if grep -q "# netopt fq-vip limits" /etc/security/limits.conf 2>/dev/null; then
        sed -i '/# netopt fq-vip limits/,/# end netopt fq-vip limits/d' /etc/security/limits.conf
    fi
    cat >> /etc/security/limits.conf <<EOT
# netopt fq-vip limits - added by $SCRIPT_NAME
- soft nofile 2048576
- hard nofile 2048576
root soft nofile 2048576
root hard nofile 2048576
# end netopt fq-vip limits
EOT

    local cc qd ct_max ct_exp ct_hash fmax
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    ct_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)
    ct_exp=$(cat /proc/sys/net/netfilter/nf_conntrack_expect_max 2>/dev/null)
    ct_hash=$(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null)
    fmax=$(sysctl -n fs.file-max 2>/dev/null)

    echo -e "${GREEN}fq VIP applied and persisted across reboots!${NC}"
    echo -e "${YELLOW}Verified live values:${NC}"
    echo "  congestion_control      = ${cc:-n/a}"
    echo "  default_qdisc           = ${qd:-n/a}"
    echo "  nf_conntrack_max        = ${ct_max:-n/a}"
    echo "  nf_conntrack_expect_max = ${ct_exp:-n/a}"
    echo "  nf_conntrack hashsize   = ${ct_hash:-n/a}"
    echo "  fs.file-max             = ${fmax:-n/a}"
}

# ========== BBR Full (WaterWall fixed profile - exact values only) ==========
# This profile is intentionally standalone: it writes ONLY the sysctl values
# below (no merging with install_bbr/bbr_fq_codel/fq_vip), and those other
# profiles remove this one's files if the user switches to them instead.
bbr_full() {
    echo -e "${YELLOW}Applying BBR Full (WaterWall speed-tuning profile)...${NC}"
    echo -e "${BLUE}This writes ONLY the fixed values below to $WATERWALL_SYSCTL_CONF -${NC}"
    echo -e "${BLUE}it does not merge with any other BBR/qdisc profile in this script.${NC}"
    print_separator

    modprobe tcp_bbr 2>/dev/null
    if ! sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo -e "${RED}This kernel doesn't support BBR (tcp_bbr module unavailable). Aborting.${NC}"
        return 1
    fi

    # Standalone profile: clear every other BBR/qdisc profile this script can
    # apply so these are the only congestion-control sysctls left in effect.
    sysctl_unpersist "bbr"
    sysctl_unpersist "fqcodel"
    sysctl_unpersist "fqvip"
    _fq_vip_cleanup_aux

    mkdir -p "$(dirname "$WATERWALL_MODULES_CONF")"
    echo "tcp_bbr" > "$WATERWALL_MODULES_CONF"

    mkdir -p "$(dirname "$WATERWALL_SYSCTL_CONF")"
    cat > "$WATERWALL_SYSCTL_CONF" <<'EOF'
# ---- WaterWall speed tuning ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# big buffers for high-latency Iran <-> Kharej links
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 1048576 67108864
net.ipv4.tcp_wmem = 4096 1048576 67108864
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 65536
# fixes stalls caused by broken PMTU / MTU black holes on the route
net.ipv4.tcp_mtu_probing = 1
# do not drop speed after short idle periods
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
# many concurrent connections
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
fs.file-max = 2097152
EOF

    if ! sysctl --system >/dev/null 2>&1; then
        echo -e "${YELLOW}Warning: 'sysctl --system' reported errors - see output above.${NC}"
    fi
    command -v tc >/dev/null 2>&1 && tc qdisc replace dev "$NETWORK_INTERFACE" root fq 2>/dev/null

    local cc qd
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    if [[ "$cc" == "bbr" ]]; then
        echo -e "${GREEN}BBR Full active now. congestion_control=$cc  default_qdisc=$qd${NC}"
    else
        echo -e "${YELLOW}Sysctl written but congestion_control currently reports: $cc${NC}"
    fi
    echo -e "${GREEN}Persisted sysctl file: $WATERWALL_SYSCTL_CONF${NC}"
    echo -e "${GREEN}Persisted module autoload: $WATERWALL_MODULES_CONF${NC}"
}

# ========== TCPMSS Clamping Optimizer (10.5: Auto-Benchmark + tcpdump Verifier) ==========
_tcpmss_write_runner() {
    mkdir -p "$(dirname "$TCPMSS_SCRIPT")"
    cat > "$TCPMSS_SCRIPT" <<'EOT'
#!/bin/bash
# Managed by Ultimate Network Optimizer - TCPMSS Clamping runner
set -u

CHAIN="NETOPT_TCPMSS"
CONF="/etc/network_optimizer_tcpmss.conf"

_clean_chain() {
    local tool="$1"
    command -v "$tool" >/dev/null 2>&1 || return 0
    while "$tool" -w -t mangle -D FORWARD -j "$CHAIN" 2>/dev/null; do :; done
    while "$tool" -w -t mangle -D OUTPUT  -j "$CHAIN" 2>/dev/null; do :; done
    "$tool" -w -t mangle -F "$CHAIN" 2>/dev/null || true
    "$tool" -w -t mangle -X "$CHAIN" 2>/dev/null || true
}

if [[ "${1:-start}" == "stop" ]]; then
    _clean_chain iptables
    _clean_chain ip6tables
    exit 0
fi

if [[ ! -f "$CONF" ]]; then
    echo "TCPMSS config not found: $CONF" >&2
    exit 1
fi

# shellcheck disable=SC1090
. "$CONF"

modprobe xt_TCPMSS 2>/dev/null || true
command -v iptables >/dev/null 2>&1 || { echo "iptables not found" >&2; exit 1; }

MSS_V4=""
MSS_V6=""

case "${TCPMSS_MODE:-}" in
    pmtu)
        ;;
    fixed)
        if [[ ! "${TCPMSS_VALUE:-}" =~ ^[0-9]+$ ]] || [ "$TCPMSS_VALUE" -lt 536 ] || [ "$TCPMSS_VALUE" -gt 1460 ]; then
            echo "Invalid TCPMSS_VALUE: ${TCPMSS_VALUE:-empty}" >&2
            exit 1
        fi
        MSS_V4="$TCPMSS_VALUE"
        MSS_V6=$((TCPMSS_VALUE - 20))
        [ "$MSS_V6" -lt 536 ] && MSS_V6=536
        ;;
    auto-mtu)
        local_if="${TCPMSS_IFACE:-}"
        if [[ -z "$local_if" || ! -f "/sys/class/net/$local_if/mtu" ]]; then
            local_if=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
        fi
        live_mtu=$(cat "/sys/class/net/${local_if:-eth0}/mtu" 2>/dev/null || echo 1500)
        [[ ! "$live_mtu" =~ ^[0-9]+$ ]] && live_mtu=1500
        MSS_V4=$((live_mtu - 40))
        [ "$MSS_V4" -lt 536 ] && MSS_V4=536
        [ "$MSS_V4" -gt 1460 ] && MSS_V4=1460
        MSS_V6=$((live_mtu - 60))
        [ "$MSS_V6" -lt 536 ] && MSS_V6=536
        [ "$MSS_V6" -gt 1440 ] && MSS_V6=1440
        ;;
    *)
        echo "Unknown TCPMSS_MODE: ${TCPMSS_MODE:-empty}" >&2
        exit 1
        ;;
esac

_apply_chain() {
    local tool="$1"
    local mode="$2"
    local mss="$3"

    "$tool" -w -t mangle -N "$CHAIN" 2>/dev/null || true
    "$tool" -w -t mangle -F "$CHAIN"

    if [[ "$mode" == "pmtu" ]]; then
        "$tool" -w -t mangle -A "$CHAIN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
    else
        "$tool" -w -t mangle -A "$CHAIN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"
    fi

    "$tool" -w -t mangle -C FORWARD -j "$CHAIN" 2>/dev/null || "$tool" -w -t mangle -I FORWARD 1 -j "$CHAIN"
    "$tool" -w -t mangle -C OUTPUT  -j "$CHAIN" 2>/dev/null || "$tool" -w -t mangle -I OUTPUT  1 -j "$CHAIN"
}

_apply_chain iptables "$TCPMSS_MODE" "$MSS_V4"

if command -v ip6tables >/dev/null 2>&1; then
    v6_disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
    if [[ "$v6_disabled" != "1" ]]; then
        _apply_chain ip6tables "$TCPMSS_MODE" "$MSS_V6" 2>/dev/null || true
    else
        _clean_chain ip6tables
    fi
fi
EOT
    chmod 755 "$TCPMSS_SCRIPT"
}

_tcpmss_install_persistence() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        cat > "$TCPMSS_SERVICE" <<EOT
[Unit]
Description=$SCRIPT_NAME - TCPMSS Clamping
After=network-online.target ufw.service firewalld.service netfilter-persistent.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$TCPMSS_SCRIPT start
ExecStop=$TCPMSS_SCRIPT stop

[Install]
WantedBy=multi-user.target
EOT
        systemctl daemon-reload
        systemctl enable netopt-tcpmss.service >/dev/null 2>&1
        systemctl restart netopt-tcpmss.service
        return $?
    else
        "$TCPMSS_SCRIPT" start || return 1
        if command -v crontab >/dev/null 2>&1; then
            local existing
            existing=$(crontab -l 2>/dev/null || true)
            existing=$(echo "$existing" | grep -v "netopt-tcpmss.sh")
            (printf '%s\n' "$existing"; echo "@reboot sleep 10 && $TCPMSS_SCRIPT start") | sed '/^$/d' | crontab -
        fi
        return 0
    fi
}

_tcpmss_cleanup() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop netopt-tcpmss.service 2>/dev/null || true
        systemctl disable netopt-tcpmss.service 2>/dev/null || true
    fi
    if [[ -x "$TCPMSS_SCRIPT" ]]; then
        "$TCPMSS_SCRIPT" stop 2>/dev/null || true
    else
        local tool
        for tool in iptables ip6tables; do
            if command -v "$tool" >/dev/null 2>&1; then
                while "$tool" -w -t mangle -D FORWARD -j "$TCPMSS_CHAIN" 2>/dev/null; do :; done
                while "$tool" -w -t mangle -D OUTPUT  -j "$TCPMSS_CHAIN" 2>/dev/null; do :; done
                "$tool" -w -t mangle -F "$TCPMSS_CHAIN" 2>/dev/null || true
                "$tool" -w -t mangle -X "$TCPMSS_CHAIN" 2>/dev/null || true
            fi
        done
    fi
    if command -v crontab >/dev/null 2>&1; then
        local existing
        existing=$(crontab -l 2>/dev/null || true)
        if echo "$existing" | grep -q "netopt-tcpmss.sh"; then
            echo "$existing" | grep -v "netopt-tcpmss.sh" | crontab -
        fi
    fi
    rm -f "$TCPMSS_SERVICE" "$TCPMSS_SCRIPT" "$TCPMSS_CONF"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload 2>/dev/null || true
    fi
}

_tcpmss_apply() {
    local mode="$1"
    local val="${2:-}"

    if ! command -v iptables >/dev/null 2>&1; then
        echo -e "${RED}iptables is not installed on this system.${NC}"
        return 1
    fi

    cat > "$TCPMSS_CONF" <<EOT
# Managed by $SCRIPT_NAME
TCPMSS_MODE="$mode"
TCPMSS_VALUE="$val"
TCPMSS_IFACE="$NETWORK_INTERFACE"
EOT

    _tcpmss_write_runner
    if _tcpmss_install_persistence; then
        echo -e "${GREEN}TCPMSS Clamping applied and persisted across reboots!${NC}"
        echo -e "${YELLOW}Active IPv4 mangle rules ($TCPMSS_CHAIN):${NC}"
        iptables -w -t mangle -S "$TCPMSS_CHAIN" 2>/dev/null | sed 's/^/  /'
        if command -v ip6tables >/dev/null 2>&1 && ip6tables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
            echo -e "${YELLOW}Active IPv6 mangle rules ($TCPMSS_CHAIN):${NC}"
            ip6tables -w -t mangle -S "$TCPMSS_CHAIN" 2>/dev/null | sed 's/^/  /'
        fi
    else
        echo -e "${RED}Failed to apply TCPMSS Clamping rules.${NC}"
        return 1
    fi
}

_get_tcp_retrans() {
    local val
    val=$(awk '
        /^Tcp:/ && !hdr {
            for (i=1; i<=NF; i++) if ($i == "RetransSegs") col=i
            hdr=1; next
        }
        /^Tcp:/ && hdr && col { print $col; exit }
    ' /proc/net/snmp 2>/dev/null)
    # awk exits 0 (success) even when the RetransSegs column isn't found and
    # nothing gets printed, so "|| echo 0" alone never fires for that case;
    # fall back explicitly whenever the value isn't a plain integer.
    [[ "$val" =~ ^[0-9]+$ ]] && echo "$val" || echo 0
}

_tcpmss_set_temp_v4() {
    local mss="$1"
    modprobe xt_TCPMSS 2>/dev/null || true
    iptables -w -t mangle -N "$TCPMSS_CHAIN" 2>/dev/null || true
    iptables -w -t mangle -F "$TCPMSS_CHAIN"
    iptables -w -t mangle -A "$TCPMSS_CHAIN" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"
    iptables -w -t mangle -C FORWARD -j "$TCPMSS_CHAIN" 2>/dev/null || iptables -w -t mangle -I FORWARD 1 -j "$TCPMSS_CHAIN"
    iptables -w -t mangle -C OUTPUT  -j "$TCPMSS_CHAIN" 2>/dev/null || iptables -w -t mangle -I OUTPUT  1 -j "$TCPMSS_CHAIN"
}

_tcpmss_clear_temp_v4() {
    while iptables -w -t mangle -D FORWARD -j "$TCPMSS_CHAIN" 2>/dev/null; do :; done
    while iptables -w -t mangle -D OUTPUT  -j "$TCPMSS_CHAIN" 2>/dev/null; do :; done
    iptables -w -t mangle -F "$TCPMSS_CHAIN" 2>/dev/null || true
    iptables -w -t mangle -X "$TCPMSS_CHAIN" 2>/dev/null || true
}

# ========== Auto-Find Fastest & Most Stable TCPMSS ==========
_tcpmss_find_best() {
    echo -e "\n${YELLOW}Auto-Find Fastest & Most Stable TCPMSS${NC}"
    print_separator

    if ! command -v iptables >/dev/null 2>&1; then
        echo -e "${RED}iptables is required for TCPMSS testing.${NC}"
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        echo -e "${RED}curl is required for TCPMSS throughput/stability benchmark.${NC}"
        return 1
    fi

    echo -e "${BLUE}Enter a custom HTTP(S) test URL (e.g. a file on your peer server),${NC}"
    read -p "or press Enter to auto-select a reachable endpoint: " user_url

    local test_url=""
    if [[ -n "$user_url" ]]; then
        if curl -4 -fsSL --connect-timeout 4 --max-time 8 -o /dev/null "$user_url" 2>/dev/null; then
            test_url="$user_url"
        else
            echo -e "${RED}Custom URL is not reachable over IPv4: $user_url${NC}"
            return 1
        fi
    else
        local default_urls=(
            "https://speed.cloudflare.com/__down?bytes=2000000"
            "https://cachefly.cachefly.net/1mb.test"
            "https://proof.ovh.net/files/1Mb.dat"
            "https://speed.hetzner.de/1MB.bin"
            "https://1.1.1.1"
        )
        local u
        echo -e "${YELLOW}Selecting reachable benchmark endpoint...${NC}"
        for u in "${default_urls[@]}"; do
            if curl -4 -fsSL --connect-timeout 4 --max-time 8 -o /dev/null "$u" 2>/dev/null; then
                test_url="$u"
                break
            fi
        done
    fi

    if [[ -z "$test_url" ]]; then
        echo -e "${RED}No reachable IPv4 test endpoint found. Try providing a custom URL.${NC}"
        return 1
    fi
    echo -e "${GREEN}Test endpoint: $test_url${NC}"

    # Extract host for PMTU discovery
    local target_host ping_host
    target_host=$(echo "$test_url" | sed -E 's|^https?://([^/:]+).*|\1|')
    ping_host="$target_host"
    if ! ping -4 -c 1 -W 2 "$ping_host" >/dev/null 2>&1; then
        ping_host="1.1.1.1"
        ping -4 -c 1 -W 2 "$ping_host" >/dev/null 2>&1 || ping_host="8.8.8.8"
    fi

    # Step 1: Discover safe Path MTU ceiling
    local live_mtu max_pmtu=0 m payload
    live_mtu=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo 1500)
    echo -e "${YELLOW}Step 1/2: Checking Path MTU ceiling to $ping_host (interface MTU=$live_mtu)...${NC}"
    for m in 1500 1492 1480 1472 1460 1440 1420 1400 1380 1360 1340 1320 1300 1280; do
        [ "$m" -gt "$live_mtu" ] && continue
        payload=$((m - 28))
        if ping -4 -M do -s "$payload" -c 2 -W 2 "$ping_host" >/dev/null 2>&1; then
            max_pmtu=$m
            break
        fi
    done

    local max_safe_mss
    if [ "$max_pmtu" -gt 0 ]; then
        max_safe_mss=$((max_pmtu - 40))
        echo -e "${GREEN}Max non-fragmenting PMTU: $max_pmtu -> Safe MSS ceiling: $max_safe_mss${NC}"
    else
        max_safe_mss=$((live_mtu - 40))
        [ "$max_safe_mss" -gt 1460 ] && max_safe_mss=1460
        echo -e "${YELLOW}ICMP DF probe blocked on path; using interface MTU ceiling: $max_safe_mss${NC}"
    fi
    [ "$max_safe_mss" -lt 1200 ] && max_safe_mss=1240

    # Build deduplicated candidate list <= max_safe_mss (always includes 1240 and safe ceiling)
    local raw_cands=("$max_safe_mss" 1460 1420 1380 1360 1320 1280 1240 1200 1160)
    local candidates=() c exists x
    for c in "${raw_cands[@]}"; do
        [ "$c" -gt "$max_safe_mss" ] && continue
        [ "$c" -lt 536 ] && continue
        exists=0
        for x in "${candidates[@]}"; do
            [ "$x" -eq "$c" ] && exists=1 && break
        done
        [ "$exists" -eq 0 ] && candidates+=("$c")
    done

    # Snapshot current TCPMSS state for safe restoration
    local had_chain=0 prev_rules_file=""
    if iptables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
        had_chain=1
        prev_rules_file=$(mktemp)
        iptables -w -t mangle -S "$TCPMSS_CHAIN" > "$prev_rules_file" 2>/dev/null
    fi

    _restore_tcpmss_after_bench() {
        if [[ "$had_chain" -eq 1 && -x "$TCPMSS_SCRIPT" && -f "$TCPMSS_CONF" ]]; then
            "$TCPMSS_SCRIPT" start >/dev/null 2>&1 || true
        elif [[ "$had_chain" -eq 1 && -n "$prev_rules_file" && -s "$prev_rules_file" ]]; then
            _tcpmss_clear_temp_v4
            iptables -w -t mangle -N "$TCPMSS_CHAIN" 2>/dev/null || true
            while IFS= read -r rline; do
                if [[ "$rline" == -A* ]]; then
                    # shellcheck disable=SC2086
                    iptables -w -t mangle $rline 2>/dev/null || true
                fi
            done < "$prev_rules_file"
            iptables -w -t mangle -I FORWARD 1 -j "$TCPMSS_CHAIN" 2>/dev/null || true
            iptables -w -t mangle -I OUTPUT  1 -j "$TCPMSS_CHAIN" 2>/dev/null || true
        else
            _tcpmss_clear_temp_v4
        fi
        [ -n "$prev_rules_file" ] && rm -f "$prev_rules_file"
    }

    trap '_restore_tcpmss_after_bench; trap - INT TERM; echo -e "\n${YELLOW}Benchmark interrupted; previous TCPMSS state restored.${NC}"; return 130' INT TERM

    echo -e "\n${YELLOW}Step 2/2: Benchmarking ${#candidates[@]} TCPMSS candidates (3 runs each)...${NC}"
    printf "%-6s | %-7s | %-11s | %-11s | %-10s | %-8s | %-8s\n" \
        "MSS" "Success" "Speed(Mbps)" "Connect(ms)" "Jitter(ms)" "Retrans" "Score"
    echo "-------+---------+-------------+-------------+------------+----------+---------"

    local runs=3 best_mss="" best_score="0" best_summary=""
    local cand r_before r_after r_delta ok_runs sum_mbps sum_conn min_conn max_conn
    local res code t_conn spd_bps mbps conn_ms avg_mbps avg_conn jitter score

    for cand in "${candidates[@]}"; do
        _tcpmss_set_temp_v4 "$cand"
        r_before=$(_get_tcp_retrans)
        ok_runs=0
        sum_mbps="0"
        sum_conn="0"
        min_conn="999999"
        max_conn="0"

        for _ in $(seq 1 "$runs"); do
            res=$(curl -4 -fsSL -o /dev/null --connect-timeout 4 --max-time 8 \
                -w "%{http_code} %{time_connect} %{speed_download}" "$test_url" 2>/dev/null || true)
            if [[ -n "$res" ]]; then
                read -r code t_conn spd_bps <<< "$res"
                if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
                    ((ok_runs++))
                    mbps=$(awk -v s="${spd_bps:-0}" 'BEGIN{printf "%.3f", s / 125000}')
                    conn_ms=$(awk -v t="${t_conn:-0}" 'BEGIN{printf "%.2f", t * 1000}')
                    sum_mbps=$(awk -v a="$sum_mbps" -v b="$mbps" 'BEGIN{printf "%.3f", a + b}')
                    sum_conn=$(awk -v a="$sum_conn" -v b="$conn_ms" 'BEGIN{printf "%.2f", a + b}')
                    min_conn=$(awk -v a="$min_conn" -v b="$conn_ms" 'BEGIN{print (b < a) ? b : a}')
                    max_conn=$(awk -v a="$max_conn" -v b="$conn_ms" 'BEGIN{print (b > a) ? b : a}')
                fi
            fi
        done

        r_after=$(_get_tcp_retrans)
        r_delta=$((r_after - r_before))
        [ "$r_delta" -lt 0 ] && r_delta=0

        if [ "$ok_runs" -eq 0 ]; then
            printf "%-6s | %-7s | %-11s | %-11s | %-10s | %-8s | %-8s\n" \
                "$cand" "0/$runs" "FAIL" "FAIL" "-" "$r_delta" "0.00"
            continue
        fi

        avg_mbps=$(awk -v s="$sum_mbps" -v n="$ok_runs" 'BEGIN{printf "%.2f", s / n}')
        avg_conn=$(awk -v s="$sum_conn" -v n="$ok_runs" 'BEGIN{printf "%.1f", s / n}')
        jitter=$(awk -v mx="$max_conn" -v mn="$min_conn" 'BEGIN{printf "%.1f", (mx > mn) ? (mx - mn) : 0}')

        # Composite score: favors 100% success, 0 retransmissions, low jitter, high speed & low connect latency
        score=$(awk -v ok="$ok_runs" -v tot="$runs" -v mbps="$avg_mbps" -v conn="$avg_conn" -v jit="$jitter" -v ret="$r_delta" '
            BEGIN {
                sr = ok / tot
                ret_pen = 1.0 / (1.0 + ret * 0.35)
                jit_pen = 1.0 / (1.0 + jit / 150.0)
                if (mbps > 0.05) {
                    sc = (mbps * 10.0) * (sr * sr) * ret_pen * jit_pen / (1.0 + conn / 1000.0)
                } else {
                    sc = (10000.0 / (conn + 10.0)) * (sr * sr) * ret_pen * jit_pen
                }
                printf "%.2f", sc
            }')

        printf "%-6s | %-7s | %-11s | %-11s | %-10s | %-8s | %-8s\n" \
            "$cand" "${ok_runs}/${runs}" "$avg_mbps" "$avg_conn" "$jitter" "$r_delta" "$score"

        if awk -v a="$score" -v b="$best_score" 'BEGIN{exit !(a > b)}'; then
            best_score="$score"
            best_mss="$cand"
            best_summary="Speed=${avg_mbps} Mbps, Connect=${avg_conn} ms, Jitter=${jitter} ms, Retrans=${r_delta}, Success=${ok_runs}/${runs}"
        fi
    done

    trap - INT TERM
    _restore_tcpmss_after_bench

    print_separator
    if [[ -z "$best_mss" ]]; then
        echo -e "${RED}All TCPMSS candidates failed during benchmark.${NC}"
        return 1
    fi

    echo -e "${GREEN}${BOLD}Best (Fastest & Most Stable) TCPMSS: ${best_mss}${NC}"
    echo -e "${GREEN}Metrics: ${best_summary} (Score: ${best_score})${NC}"
    read -p "Apply and persist TCPMSS ${best_mss} across reboots now? (y/n): " apply_best
    if [[ "$apply_best" =~ ^[Yy]$ ]]; then
        _tcpmss_apply "fixed" "$best_mss"
    else
        echo -e "${YELLOW}Skipped applying. Previous TCPMSS configuration remains intact.${NC}"
    fi
}

# ========== Live TCPMSS Verification with tcpdump ==========
_tcpmss_live_test() {
    echo -e "\n${YELLOW}Live TCPMSS Verification (tcpdump SYN Packet Check)${NC}"
    print_separator

    if ! command -v tcpdump >/dev/null 2>&1; then
        echo -e "${YELLOW}tcpdump is not installed.${NC}"
        read -p "Install tcpdump now? (y/n): " inst_td
        if [[ "$inst_td" =~ ^[Yy]$ ]]; then
            if command -v apt-get >/dev/null 2>&1; then
                apt-get update -qq && apt-get install -y tcpdump
            elif command -v dnf >/dev/null 2>&1; then
                dnf install -y tcpdump
            elif command -v yum >/dev/null 2>&1; then
                yum install -y tcpdump
            else
                echo -e "${RED}Unsupported package manager; install tcpdump manually.${NC}"
                return 1
            fi
        else
            return 1
        fi
    fi

    if ! command -v tcpdump >/dev/null 2>&1; then
        echo -e "${RED}tcpdump installation failed.${NC}"
        return 1
    fi

    local active_rule="none" expected_mss=""
    if command -v iptables >/dev/null 2>&1 && iptables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
        active_rule=$(iptables -w -t mangle -S "$TCPMSS_CHAIN" 2>/dev/null | grep -oE '(--set-mss [0-9]+|--clamp-mss-to-pmtu)' | head -n1)
        expected_mss=$(echo "$active_rule" | awk '/--set-mss/ {print $2}')
    fi
    echo -e "Current active rule in ${BOLD}${TCPMSS_CHAIN}${NC}: ${GREEN}${active_rule:-none}${NC}"
    print_separator
    echo "1) Active Probe Test (sends outgoing TCP SYN & verifies MSS on wire - OUTPUT)"
    echo "2) Passive Sniff Test (captures live SYN packets on chosen interface - FORWARD/Tunnel)"
    echo "3) Back"
    read -p "Choice [1-3]: " td_mode

    case $td_mode in
        1)
            read -p "Interface to capture on [default: $NETWORK_INTERFACE]: " cap_if
            cap_if=${cap_if:-$NETWORK_INTERFACE}
            if [[ "$cap_if" != "any" ]] && ! ip link show "$cap_if" >/dev/null 2>&1; then
                echo -e "${RED}Interface '$cap_if' does not exist.${NC}"
                return 1
            fi

            read -p "Target host/IP [default: 1.1.1.1]: " probe_host
            probe_host=${probe_host:-1.1.1.1}
            read -p "Target TCP port [default: 443]: " probe_port
            probe_port=${probe_port:-443}
            if [[ ! "$probe_port" =~ ^[0-9]+$ ]] || [ "$probe_port" -lt 1 ] || [ "$probe_port" -gt 65535 ]; then
                echo -e "${RED}Invalid port.${NC}"
                return 1
            fi

            local probe_ip="$probe_host"
            if ! validate_ip "$probe_ip"; then
                probe_ip=$(getent ahostsv4 "$probe_host" 2>/dev/null | awk '{print $1; exit}')
            fi
            if [[ -z "$probe_ip" ]]; then
                echo -e "${RED}Could not resolve IPv4 address for: $probe_host${NC}"
                return 1
            fi

            local cap_file td_pid observed_list first_mss
            cap_file=$(mktemp)

            echo -e "${YELLOW}Capturing outgoing TCP SYN to ${probe_ip}:${probe_port} on ${cap_if}...${NC}"
            timeout 6 tcpdump -n -l -i "$cap_if" -c 3 \
                "tcp and dst host $probe_ip and dst port $probe_port and (tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn)" \
                >"$cap_file" 2>/dev/null &
            td_pid=$!

            sleep 0.5
            # Trigger 2 fresh TCP SYN handshakes
            timeout 2 bash -c "exec 3<>/dev/tcp/$probe_ip/$probe_port" 2>/dev/null || true
            sleep 0.3
            timeout 2 bash -c "exec 3<>/dev/tcp/$probe_ip/$probe_port" 2>/dev/null || true

            sleep 0.5
            kill "$td_pid" 2>/dev/null || true
            wait "$td_pid" 2>/dev/null || true

            print_separator
            if [ ! -s "$cap_file" ]; then
                echo -e "${RED}No matching outgoing TCP SYN packets captured on $cap_if.${NC}"
                echo -e "${YELLOW}Tip: Try interface 'any' or check if traffic routes via a different interface.${NC}"
                rm -f "$cap_file"
                return 1
            fi

            echo -e "${BOLD}Captured SYN packets:${NC}"
            cat "$cap_file"
            print_separator

            observed_list=$(grep -oE 'mss [0-9]+' "$cap_file" | awk '{print $2}' | sort -u)
            first_mss=$(echo "$observed_list" | head -n1)
            rm -f "$cap_file"

            if [[ -n "$observed_list" ]]; then
                echo -e "${GREEN}${BOLD}Observed TCP SYN MSS on wire: $(echo "$observed_list" | tr '\n' ' ')${NC}"
                if [[ -n "$expected_mss" ]]; then
                    if [[ "$first_mss" == "$expected_mss" ]]; then
                        echo -e "${GREEN}VERIFIED: Outgoing MSS ($first_mss) matches active TCPMSS clamping rule ($expected_mss).${NC}"
                    elif [ "$first_mss" -lt "$expected_mss" ]; then
                        echo -e "${YELLOW}INFO: Outgoing MSS ($first_mss) is already lower than clamp ceiling ($expected_mss).${NC}"
                    else
                        echo -e "${RED}MISMATCH: Outgoing MSS ($first_mss) exceeds configured clamp ($expected_mss). Check iptables mangle order or offload/NIC.${NC}"
                    fi
                fi
            else
                echo -e "${YELLOW}SYN captured, but no 'mss' TCP option was printed in tcpdump output.${NC}"
            fi
            ;;
        2)
            read -p "Interface to sniff (e.g. any, $NETWORK_INTERFACE, gretap1) [default: any]: " sniff_if
            sniff_if=${sniff_if:-any}
            if [[ "$sniff_if" != "any" ]] && ! ip link show "$sniff_if" >/dev/null 2>&1; then
                echo -e "${RED}Interface '$sniff_if' does not exist.${NC}"
                return 1
            fi
            read -p "Capture duration in seconds [default: 8]: " sniff_sec
            sniff_sec=${sniff_sec:-8}
            if [[ ! "$sniff_sec" =~ ^[0-9]+$ ]] || [ "$sniff_sec" -lt 2 ] || [ "$sniff_sec" -gt 60 ]; then
                echo -e "${RED}Invalid duration (2-60 seconds).${NC}"
                return 1
            fi

            local sniff_file
            sniff_file=$(mktemp)
            echo -e "${YELLOW}Sniffing up to 20 TCP SYN packets on '$sniff_if' for ${sniff_sec}s...${NC}"
            timeout "$sniff_sec" tcpdump -n -l -i "$sniff_if" -c 20 \
                "tcp and (tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn)" \
                >"$sniff_file" 2>/dev/null || true

            print_separator
            if [ ! -s "$sniff_file" ]; then
                echo -e "${YELLOW}No TCP SYN packets observed during ${sniff_sec}s on $sniff_if.${NC}"
            else
                echo -e "${BOLD}Captured SYN packets:${NC}"
                cat "$sniff_file"
                print_separator
                echo -e "${BOLD}Observed MSS distribution (count | mss):${NC}"
                grep -oE 'mss [0-9]+' "$sniff_file" | sort | uniq -c | sort -rn | sed 's/^/  /'
            fi
            rm -f "$sniff_file"
            ;;
        3) return 0 ;;
        *) echo -e "${RED}Invalid choice.${NC}" ;;
    esac
}

configure_tcpmss() {
    while true; do
        clear
        echo -e "${BLUE}${BOLD}=====================================================${NC}"
        echo -e "${YELLOW}${BOLD}   TCPMSS Clamping Optimizer (Persistent)${NC}"
        echo -e "${BLUE}${BOLD}=====================================================${NC}"
        local live_mtu auto_mss active_rule
        live_mtu=$(cat "/sys/class/net/$NETWORK_INTERFACE/mtu" 2>/dev/null || echo 1500)
        auto_mss=$((live_mtu - 40))
        [ "$auto_mss" -lt 536 ] && auto_mss=536
        [ "$auto_mss" -gt 1460 ] && auto_mss=1460

        active_rule="Disabled"
        if command -v iptables >/dev/null 2>&1 && iptables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
            local found_rule
            found_rule=$(iptables -w -t mangle -S "$TCPMSS_CHAIN" 2>/dev/null | grep -oE '(--set-mss [0-9]+|--clamp-mss-to-pmtu)' | head -n1)
            [[ -n "$found_rule" ]] && active_rule="Active ($found_rule)"
        fi

        echo -e "Interface: ${BOLD}${NETWORK_INTERFACE}${NC} | Live MTU: ${BOLD}${live_mtu}${NC} (MTU-40 = ${BOLD}${auto_mss}${NC})"
        echo -e "TCPMSS Status: ${GREEN}${active_rule}${NC}"
        print_separator
        echo "1) Preset 1240 (Recommended for tunnels / GRE / WireGuard)"
        echo "2) Auto PMTU Clamping (--clamp-mss-to-pmtu)"
        echo "3) Auto from Interface MTU (dynamic live MTU - 40, currently ${auto_mss})"
        echo "4) Custom MSS value (536 - 1460)"
        echo "5) Auto-Find Fastest & Most Stable TCPMSS (benchmark + apply)"
        echo "6) Live TCPMSS Test with tcpdump (verify actual outgoing SYN MSS)"
        echo "7) Show active TCPMSS rules & persistence status"
        echo "8) Remove / Disable TCPMSS Clamping"
        echo "9) Back to Main Menu"
        read -p "Choice [1-9]: " tc_choice
        case $tc_choice in
            1)
                _tcpmss_apply "fixed" "1240"
                ;;
            2)
                _tcpmss_apply "pmtu" ""
                ;;
            3)
                _tcpmss_apply "auto-mtu" ""
                ;;
            4)
                read -p "Enter custom MSS (536-1460, e.g., 1240 or 1360): " custom_mss
                if [[ ! "$custom_mss" =~ ^[0-9]+$ ]] || [ "$custom_mss" -lt 536 ] || [ "$custom_mss" -gt 1460 ]; then
                    echo -e "${RED}Invalid MSS value! Enter a number between 536 and 1460.${NC}"
                else
                    _tcpmss_apply "fixed" "$custom_mss"
                fi
                ;;
            5)
                _tcpmss_find_best
                ;;
            6)
                _tcpmss_live_test
                ;;
            7)
                echo -e "\n${BOLD}=== IPv4 mangle ($TCPMSS_CHAIN) ===${NC}"
                if command -v iptables >/dev/null 2>&1 && iptables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
                    iptables -w -t mangle -S "$TCPMSS_CHAIN"
                    iptables -w -t mangle -S FORWARD | grep "$TCPMSS_CHAIN" || true
                    iptables -w -t mangle -S OUTPUT  | grep "$TCPMSS_CHAIN" || true
                else
                    echo "  Not configured"
                fi
                if command -v ip6tables >/dev/null 2>&1 && ip6tables -w -t mangle -S "$TCPMSS_CHAIN" >/dev/null 2>&1; then
                    echo -e "\n${BOLD}=== IPv6 mangle ($TCPMSS_CHAIN) ===${NC}"
                    ip6tables -w -t mangle -S "$TCPMSS_CHAIN"
                fi
                if command -v systemctl >/dev/null 2>&1 && [[ -f "$TCPMSS_SERVICE" ]]; then
                    echo -e "\n${BOLD}=== systemd service ===${NC}"
                    systemctl status netopt-tcpmss.service --no-pager -l 2>/dev/null | head -n 12
                fi
                ;;
            8)
                _tcpmss_cleanup
                echo -e "${GREEN}TCPMSS Clamping rules and persistence removed.${NC}"
                ;;
            9) return 0 ;;
            *) echo -e "${RED}Invalid choice.${NC}" ;;
        esac
        read -p "Press [Enter] to continue..."
    done
}

nameserver_fixer() {
    echo -e "${YELLOW}Resetting DNS to 1.1.1.1 and 8.8.8.8...${NC}"
    if _detect_systemd_resolved; then
        echo -e "${YELLOW}systemd-resolved detected - using resolvectl and persisting drop-in.${NC}"
        if resolvectl dns "$NETWORK_INTERFACE" 1.1.1.1 8.8.8.8 && resolvectl domain "$NETWORK_INTERFACE" '~.'; then
            _resolved_persist_dns 1.1.1.1 8.8.8.8
            echo -e "${GREEN}DNS reset via resolvectl and persisted.${NC}"
        else
            echo -e "${RED}resolvectl rejected the change.${NC}"
            return 1
        fi
    else
        chattr -i /etc/resolv.conf 2>/dev/null || true
        rm -f /etc/resolv.conf
        printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
        echo -e "${GREEN}DNS reset.${NC}"
    fi
    DNS_SERVERS=("1.1.1.1" "8.8.8.8")
    CURRENT_DNS=$(_get_live_dns)
    save_config
}

ipv6_disable_full() {
    echo -e "${YELLOW}Disabling IPv6 completely (persisted)...${NC}"
    if _ipv6_apply 1; then
        _clean_sysctl_conf_ipv6
        sysctl_persist "ipv6-disable" "net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1"
        echo -e "${GREEN}IPv6 disabled on all interfaces and persisted across reboots.${NC}"
    else
        echo -e "${RED}Some sysctl writes failed - check kernel IPv6 support.${NC}"
    fi
}

enable_ipv6() {
    echo -e "${YELLOW}Enabling IPv6 (persisting in /etc/sysctl.conf)...${NC}"
    print_separator

    sysctl_unpersist "ipv6-disable"
    touch /etc/sysctl.conf
    _clean_sysctl_conf_ipv6

    if printf '\nnet.ipv6.conf.all.disable_ipv6 = 0\nnet.ipv6.conf.default.disable_ipv6 = 0\nnet.ipv6.conf.lo.disable_ipv6 = 0\n' >> /etc/sysctl.conf && \
       _ipv6_apply 0; then
        sysctl --system >/dev/null 2>&1
        local live
        live=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)
        if [[ "$live" == "0" ]]; then
            echo -e "${GREEN}IPv6 enabled on all interfaces (disable_ipv6 = 0) and persisted.${NC}"
            echo -e "${YELLOW}If no IPv6 address appears yet, restart networking or reboot to get one via SLAAC/DHCPv6.${NC}"
        else
            echo -e "${RED}Setting was written but the live value is still: $live${NC}"
        fi
    else
        echo -e "${RED}Failed to enable IPv6 - see errors above.${NC}"
        return 1
    fi
}

system_lock_fixer() {
    echo -e "${YELLOW}Fixing dpkg/apt locks...${NC}"
    if pgrep -x "apt|apt-get|dpkg|unattended-upgr" >/dev/null 2>&1; then
        echo -e "${RED}An apt/dpkg process is currently running!${NC}"
        if ! confirm_action "Force-kill running apt/dpkg processes and clear locks?"; then
            echo -e "${YELLOW}Cancelled.${NC}"
            return 1
        fi
        killall -9 apt apt-get dpkg 2>/dev/null || true
    fi
    rm -f /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend
    rm -f /var/cache/apt/archives/lock /var/lib/apt/lists/lock
    dpkg --configure -a
    apt-get install -f -y
    echo -e "${GREEN}Locks cleared and dpkg/apt reconfigured.${NC}"
}

# ==============================================================
# CPU Optimizer (separate script integrated)
# ==============================================================
cpu_optimizer() {
    get_interface() {
        detect_interface
    }

    ensure_rc_local() {
        if [[ ! -f /etc/rc.local ]]; then
            printf '#!/bin/bash\nexit 0\n' > /etc/rc.local
            chmod +x /etc/rc.local
        elif ! head -n1 /etc/rc.local | grep -q '^#!'; then
            sed -i '1i #!/bin/bash' /etc/rc.local
            chmod +x /etc/rc.local
        fi
    }

    backup_files() {
        if [[ -f /etc/sysctl.conf && ! -f /etc/sysctl.conf.backup ]]; then
            cp /etc/sysctl.conf /etc/sysctl.conf.backup
            echo -e "${GREEN}Backup created: /etc/sysctl.conf.backup${NC}"
        fi
        if [[ -f /etc/resolv.conf && ! -f /etc/resolv.conf.backup ]]; then
            cp /etc/resolv.conf /etc/resolv.conf.backup
            echo -e "${GREEN}Backup created: /etc/resolv.conf.backup${NC}"
        fi
    }

    restore_backups() {
        if [[ -f /etc/sysctl.conf.backup ]]; then
            cp /etc/sysctl.conf.backup /etc/sysctl.conf
            echo -e "${GREEN}Restored sysctl.conf from backup${NC}"
        fi
        if [[ -f /etc/resolv.conf.backup ]]; then
            chattr -i /etc/resolv.conf 2>/dev/null || true
            cp /etc/resolv.conf.backup /etc/resolv.conf
            echo -e "${GREEN}Restored resolv.conf from backup${NC}"
        fi
    }

    install_prerequisites() {
        echo -e "${YELLOW}Installing prerequisites...${NC}"
        apt-get update
        apt-get install -y ethtool irqbalance nano curl wget iproute2
        echo -e "${GREEN}Prerequisites installed${NC}"
    }

    step1() {
        echo -e "${YELLOW}Step 1: Disabling TSO/GSO/GRO...${NC}"
        local IF
        IF=$(get_interface)
        if [[ -n "$IF" ]]; then
            ethtool -K "$IF" tso off gso off gro off 2>/dev/null || \
                echo -e "${YELLOW}Some offload flags not supported by $IF driver (skipped).${NC}"
            echo -e "${GREEN}TSO/GSO/GRO offload step completed on $IF${NC}"
            ensure_rc_local
            if ! grep -q "ethtool -K $IF" /etc/rc.local 2>/dev/null; then
                sed -i '/^exit 0$/d' /etc/rc.local
                echo "ethtool -K $IF tso off gso off gro off 2>/dev/null || true" >> /etc/rc.local
                echo "exit 0" >> /etc/rc.local
                chmod +x /etc/rc.local
            fi
        else
            echo -e "${RED}Failed to detect network interface${NC}"
        fi
    }

    step2() {
        echo -e "${YELLOW}Step 2: Setting txqueuelen to 2500...${NC}"
        local IF
        IF=$(get_interface)
        if [[ -n "$IF" ]]; then
            ip link set dev "$IF" txqueuelen 2500
            echo -e "${GREEN}txqueuelen set to 2500 on $IF${NC}"
            ensure_rc_local
            if ! grep -q "ip link set dev $IF txqueuelen" /etc/rc.local 2>/dev/null; then
                sed -i '/^exit 0$/d' /etc/rc.local
                echo "ip link set dev $IF txqueuelen 2500" >> /etc/rc.local
                echo "exit 0" >> /etc/rc.local
                chmod +x /etc/rc.local
            fi
        else
            echo -e "${RED}Failed to detect network interface${NC}"
        fi
    }

    step3() {
        echo -e "${YELLOW}Step 3: Configuring irqbalance...${NC}"
        apt-get install -y irqbalance
        systemctl enable --now irqbalance
        echo -e "${GREEN}irqbalance configured and started${NC}"
    }

    step4() {
        echo -e "${YELLOW}Step 4: Applying HTB + fq_codel qdisc configuration...${NC}"
        local IF
        IF=$(get_interface)
        if [[ -n "$IF" ]]; then
            tc qdisc del dev "$IF" root 2>/dev/null || true
            tc qdisc add dev "$IF" root handle 1: htb default 20
            tc class add dev "$IF" parent 1: classid 1:1 htb rate 1gbit ceil 1gbit
            tc class add dev "$IF" parent 1:1 classid 1:10 htb rate 200mbit ceil 1gbit prio 1
            tc class add dev "$IF" parent 1:1 classid 1:20 htb rate 800mbit ceil 1gbit prio 2
            tc qdisc add dev "$IF" parent 1:10 handle 10: fq_codel limit 1000
            tc qdisc add dev "$IF" parent 1:20 handle 20: fq_codel limit 10000
            tc filter add dev "$IF" parent 1: protocol ip prio 1 u32 match ip dport 22 0xffff flowid 1:10
            tc filter add dev "$IF" parent 1: protocol ip prio 1 u32 match ip sport 22 0xffff flowid 1:10
            tc filter add dev "$IF" parent 1: protocol ip prio 2 u32 match ip protocol 1 0xff flowid 1:10
            echo -e "${GREEN}HTB + fq_codel qdisc configuration applied${NC}"
        else
            echo -e "${RED}Failed to detect network interface${NC}"
        fi
    }

    step5() {
        echo -e "${YELLOW}Step 5: Applying Cake qdisc configuration (with fq fallback)...${NC}"
        local IF
        IF=$(get_interface)
        if [[ -n "$IF" ]]; then
            tc qdisc del dev "$IF" root 2>/dev/null || true
            if tc qdisc add dev "$IF" root cake bandwidth 1Gbit besteffort ack-filter nat 2>/dev/null; then
                echo -e "${GREEN}Cake qdisc configuration applied on $IF${NC}"
            else
                tc qdisc replace dev "$IF" root fq 2>/dev/null || true
                echo -e "${YELLOW}Cake qdisc unsupported by this kernel; fell back to fq on $IF.${NC}"
            fi
        else
            echo -e "${RED}Failed to detect network interface${NC}"
        fi
    }

    step6() {
        echo -e "${YELLOW}Step 6: Applying sysctl configuration...${NC}"
        local cc="cubic"
        modprobe tcp_bbr 2>/dev/null || true
        sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr && cc="bbr"

        local tcp_mem_vals udp_mem_vals
        tcp_mem_vals=$(_calc_mem_triplet 15 25 35)
        udp_mem_vals=$(_calc_mem_triplet 10 15 25)

        local content
        content=$(cat <<EOT
fs.file-max = 2097152
fs.nr_open = 2097152
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288
vm.swappiness = 10
vm.dirty_ratio = 15
vm.dirty_background_ratio = 5
vm.min_free_kbytes = 65536
vm.vfs_cache_pressure = 50
vm.overcommit_memory = 1
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 32768
net.core.dev_weight = 64
net.core.default_qdisc = fq
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.optmem_max = 262144
net.ipv4.ip_forward = 1
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_mem = ${tcp_mem_vals}
net.ipv4.udp_mem = ${udp_mem_vals}
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.ipv4.tcp_congestion_control = ${cc}
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_adv_win_scale = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_min_snd_mss = 536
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
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_probes = 4
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_max_tw_buckets = 262144
net.ipv4.tcp_max_orphans = 32768
net.ipv4.tcp_retries1 = 3
net.ipv4.tcp_retries2 = 10
net.ipv4.tcp_syn_retries = 5
net.ipv4.tcp_synack_retries = 5
net.ipv4.tcp_orphan_retries = 3
net.ipv4.tcp_abort_on_overflow = 0
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
EOT
)
        sysctl_persist "cpu" "$content"
        echo -e "${GREEN}sysctl configuration applied (via ${NETOPT_TAG}-cpu.conf, /etc/sysctl.conf left untouched)${NC}"
    }

    advanced_optimization() {
        echo -e "${YELLOW}Applying advanced server optimization...${NC}"
        local cc="cubic"
        modprobe tcp_bbr 2>/dev/null || true
        sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr && cc="bbr"

        local content
        content=$(cat <<EOT
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 60
net.ipv4.tcp_keepalive_probes = 10
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 16384
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_max_tw_buckets = 200000
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = ${cc}
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 524288
net.core.wmem_default = 524288
EOT
)
        sysctl_persist "cpu-advanced" "$content"
        echo -e "${GREEN}Advanced optimization applied (cc=$cc)${NC}"
    }

    change_dns() {
        echo -e "${YELLOW}Changing DNS servers...${NC}"
        echo "Select DNS provider:"
        echo "1) Google DNS (8.8.8.8, 8.8.4.4)"
        echo "2) Cloudflare DNS (1.1.1.1, 1.0.0.1)"
        echo "3) OpenDNS (208.67.222.222, 208.67.220.220)"
        echo "4) Custom DNS"
        read -p "Choose option (1-4): " dns_choice
        local d1="" d2=""
        case $dns_choice in
            1) d1="8.8.8.8"; d2="8.8.4.4" ;;
            2) d1="1.1.1.1"; d2="1.0.0.1" ;;
            3) d1="208.67.222.222"; d2="208.67.220.220" ;;
            4)
                read -p "Enter primary DNS: " d1
                read -p "Enter secondary DNS: " d2
                if ! validate_ip "${d1%%%*}"; then
                    echo -e "${RED}Invalid primary DNS IP.${NC}"; return 1
                fi
                if [[ -n "$d2" ]] && ! validate_ip "${d2%%%*}"; then
                    echo -e "${RED}Invalid secondary DNS IP, ignoring it.${NC}"; d2=""
                fi
                ;;
            *)
                echo -e "${RED}Invalid option${NC}"
                return
                ;;
        esac

        local IF
        IF=$(get_interface)
        if _detect_systemd_resolved; then
            if [[ -n "$d2" ]]; then
                resolvectl dns "$IF" "$d1" "$d2" && resolvectl domain "$IF" '~.'
                _resolved_persist_dns "$d1" "$d2"
            else
                resolvectl dns "$IF" "$d1" && resolvectl domain "$IF" '~.'
                _resolved_persist_dns "$d1"
            fi
        else
            chattr -i /etc/resolv.conf 2>/dev/null || true
            echo "nameserver $d1" > /etc/resolv.conf
            [[ -n "$d2" ]] && echo "nameserver $d2" >> /etc/resolv.conf
            if [[ -f /etc/resolvconf/resolv.conf.d/head ]]; then
                cat /etc/resolv.conf > /etc/resolvconf/resolv.conf.d/head
                resolvconf -u 2>/dev/null || true
            fi
        fi
        DNS_SERVERS=("$d1")
        [[ -n "$d2" ]] && DNS_SERVERS+=("$d2")
        CURRENT_DNS=$(_get_live_dns)
        save_config
        echo -e "${GREEN}DNS changed successfully${NC}"
    }

    change_mtu() {
        echo -e "${YELLOW}Changing MTU...${NC}"
        local IF
        IF=$(get_interface)
        if [[ -n "$IF" ]]; then
            read -p "Enter MTU value (576-9000, default: 1500): " mtu_value
            mtu_value=${mtu_value:-1500}
            if [[ ! "$mtu_value" =~ ^[0-9]+$ ]] || [ "$mtu_value" -lt 576 ] || [ "$mtu_value" -gt 9000 ]; then
                echo -e "${RED}Invalid MTU value.${NC}"; return 1
            fi
            ip link set dev "$IF" mtu "$mtu_value"
            echo -e "${GREEN}MTU changed to $mtu_value on $IF${NC}"
            ensure_rc_local
            sed -i "/ip link set dev $IF mtu /d" /etc/rc.local 2>/dev/null
            sed -i '/^exit 0$/d' /etc/rc.local 2>/dev/null
            echo "ip link set dev $IF mtu $mtu_value" >> /etc/rc.local
            echo "exit 0" >> /etc/rc.local
            chmod +x /etc/rc.local
            CURRENT_MTU=$mtu_value
            save_config
        else
            echo -e "${RED}Failed to detect network interface${NC}"
        fi
    }

    uninstall_changes() {
        echo -e "${YELLOW}Uninstalling all changes...${NC}"
        restore_backups
        sysctl_unpersist "cpu"
        sysctl_unpersist "cpu-advanced"
        sysctl --system >/dev/null 2>&1
        local IF
        IF=$(get_interface)
        if [[ -n "$IF" ]]; then
            tc qdisc del dev "$IF" root 2>/dev/null || true
            ethtool -K "$IF" tso on gso on gro on 2>/dev/null || true
            ip link set dev "$IF" txqueuelen 1000 2>/dev/null || true
        fi
        if [[ -f /etc/rc.local ]]; then
            printf '#!/bin/bash\nexit 0\n' > /etc/rc.local
        fi
        systemctl stop irqbalance 2>/dev/null || true
        systemctl disable irqbalance 2>/dev/null || true
        echo -e "${GREEN}All changes uninstalled${NC}"
        echo -e "${YELLOW}Reboot recommended for complete reset${NC}"
    }

    full_installation() {
        echo -e "${BLUE}Starting full optimization installation...${NC}"
        backup_files
        install_prerequisites
        step1
        step2
        step3
        step5
        step6
        advanced_optimization
        echo -e "${GREEN}Full optimization completed successfully${NC}"
    }

    while true; do
        clear
        echo -e "${BLUE}================================${NC}"
        echo -e "${GREEN}    CPU & Network Optimizer    ${NC}"
        echo -e "${BLUE}================================${NC}"
        echo -e "${YELLOW}Available options:${NC}"
        echo -e "${GREEN}1)${NC} Full installation (all optimizations)"
        echo -e "${GREEN}2)${NC} Uninstall all changes"
        echo -e "${GREEN}3)${NC} Reboot server"
        echo -e "${GREEN}4)${NC} Change DNS"
        echo -e "${GREEN}5)${NC} Change MTU"
        echo -e "${GREEN}6)${NC} Advanced optimization only"
        echo -e "${GREEN}7)${NC} Exit to main menu"
        echo -e "${BLUE}================================${NC}"
        read -p "Choose an option (1-7): " choice
        case $choice in
            1) full_installation; read -p "Press Enter to continue..." ;;
            2) uninstall_changes; read -p "Press Enter to continue..." ;;
            3) echo -e "${YELLOW}Rebooting server...${NC}"; reboot ;;
            4) change_dns; read -p "Press Enter to continue..." ;;
            5) change_mtu; read -p "Press Enter to continue..." ;;
            6) backup_files; advanced_optimization; read -p "Press Enter to continue..." ;;
            7) echo -e "${GREEN}Returning to main menu...${NC}"; return 0 ;;
            *) echo -e "${RED}Invalid option${NC}"; read -p "Press Enter to continue..." ;;
        esac
    done
}

# ========== FULL UNINSTALL ==========
full_uninstall() {
    echo -e "${RED}${BOLD}=== FULL UNINSTALL ===${NC}"
    echo "This attempts to undo every change this script can make:"
    echo "  - MTU, DNS, IPv6, BBR/fq-VIP/UDP/TCP-noise/TCP-FastOpen/CPU-optimizer sysctl tuning"
    echo "  - BBR Full (WaterWall) standalone profile sysctl & module-autoload files"
    echo "  - TCPMSS Clamping iptables/ip6tables rules & systemd persistence"
    echo "  - HAProxy (full package purge, if installed)"
    echo "  - the GitHub-fixer /etc/hosts entry"
    echo "  - MTU 1476 @reboot cron job, modprobe/modules-load/tmpfiles & limits.conf entries"
    echo "  - CPU Optimizer's tc/ethtool/rc.local/irqbalance changes"
    echo "  - this script's own config, log and backup files (optional, asked separately)"
    if ! confirm_action "This cannot be undone. Continue?"; then return; fi

    sysctl_unpersist_all
    _fq_vip_cleanup_aux
    _waterwall_unpersist
    _tcpmss_cleanup
    _clean_sysctl_conf_ipv6
    _ipv6_apply 0

    if [ -f /etc/sysctl.d/99-custom.conf ]; then
        sed -i -E '/^[[:space:]]*net\.ipv4\.tcp_fastopen[[:space:]]*=/d' /etc/sysctl.d/99-custom.conf
        [ ! -s /etc/sysctl.d/99-custom.conf ] && rm -f /etc/sysctl.d/99-custom.conf
    fi

    ip link set dev "$NETWORK_INTERFACE" mtu 1500 2>/dev/null
    _clear_mtu_cron "$NETWORK_INTERFACE"
    _clear_mtu_cron "eth0"
    reset_dns

    if command -v haproxy >/dev/null 2>&1; then
        systemctl stop haproxy 2>/dev/null || true
        systemctl disable haproxy 2>/dev/null || true
        apt-get purge -y haproxy 2>/dev/null || true
        apt-get autoremove -y 2>/dev/null || true
    fi

    sed -i -E '/[[:space:]]raw\.githubusercontent\.com([[:space:]]|$)/d' /etc/hosts 2>/dev/null
    if grep -q "# netopt soft nofile" /etc/security/limits.conf 2>/dev/null; then
        sed -i '/# netopt soft nofile/,/root hard nofile 1048576/d' /etc/security/limits.conf
    fi

    local IF
    IF=$(detect_interface)
    if [[ -n "$IF" ]]; then
        tc qdisc del dev "$IF" root 2>/dev/null || true
        ethtool -K "$IF" tso on gso on gro on 2>/dev/null || true
        ip link set dev "$IF" txqueuelen 1000 2>/dev/null || true
    fi
    [[ -f /etc/sysctl.conf.backup ]] && cp /etc/sysctl.conf.backup /etc/sysctl.conf
    if [[ -f /etc/resolv.conf.backup ]]; then
        chattr -i /etc/resolv.conf 2>/dev/null || true
        cp /etc/resolv.conf.backup /etc/resolv.conf
    fi
    [[ -f /etc/rc.local ]] && printf '#!/bin/bash\nexit 0\n' > /etc/rc.local
    systemctl stop irqbalance 2>/dev/null || true
    systemctl disable irqbalance 2>/dev/null || true

    read -p "Also revert server timezone to UTC? (y/n): " tz
    [[ "$tz" =~ ^[Yy]$ ]] && timedatectl set-timezone UTC 2>/dev/null

    sysctl --system >/dev/null 2>&1

    read -p "Also delete this script's backups/config/log files? (y/n): " wipe
    if [[ "$wipe" =~ ^[Yy]$ ]]; then
        rm -rf "$BACKUP_DIR" "$CONFIG_FILE" "$LOG_FILE" /etc/tcp_mux.conf "$TCPMSS_CONF"
    fi

    echo -e "${GREEN}Full uninstall complete. A reboot is recommended to confirm a clean state.${NC}"
}

# ========== TCP Fast Open ==========
tcp_fastopen_enable() {
    echo -e "${YELLOW}Enabling TCP Fast Open (mode 3: client+server)...${NC}"
    print_separator

    local conf="/etc/sysctl.d/99-custom.conf"
    mkdir -p "$(dirname "$conf")"
    touch "$conf"

    if grep -qE '^[[:space:]]*net\.ipv4\.tcp_fastopen[[:space:]]*=' "$conf"; then
        sed -i -E 's/^[[:space:]]*net\.ipv4\.tcp_fastopen[[:space:]]*=.*/net.ipv4.tcp_fastopen = 3/' "$conf"
    else
        echo "net.ipv4.tcp_fastopen = 3" >> "$conf"
    fi

    if ! sysctl -p "$conf" >/dev/null 2>&1; then
        echo -e "${RED}sysctl -p failed to apply $conf - check for syntax errors.${NC}"
    fi
    sysctl -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1

    local live
    live=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null)
    if [[ "$live" == "3" ]]; then
        echo -e "${GREEN}TCP Fast Open is active: net.ipv4.tcp_fastopen = 3${NC}"
        echo -e "${GREEN}Persisted in $conf (survives reboot).${NC}"
    else
        echo -e "${RED}TCP Fast Open did NOT apply - kernel reports: ${live:-unknown}${NC}"
        echo -e "${YELLOW}Some kernels/containers (e.g. OpenVZ) don't support TFO.${NC}"
    fi
}

# ========== Reset DNS (Full flush + service restart) ==========
reset_dns_full() {
    echo -e "${YELLOW}Full DNS reset (flush + restart services)...${NC}"
    print_separator

    echo -e "${BOLD}=== Current DNS (before) ===${NC}"
    if command -v resolvectl >/dev/null 2>&1; then
        resolvectl status 2>/dev/null || true
    else
        cat /etc/resolv.conf 2>/dev/null || echo "  (no /etc/resolv.conf)"
    fi
    print_separator

    if _detect_systemd_resolved; then
        echo -e "${YELLOW}Flushing systemd-resolved caches...${NC}"
        resolvectl flush-caches 2>/dev/null || true
        echo -e "${YELLOW}Restarting systemd-resolved...${NC}"
        systemctl restart systemd-resolved
    elif systemctl list-unit-files 2>/dev/null | grep -q systemd-resolved; then
        echo -e "${YELLOW}systemd-resolved present but inactive - starting it...${NC}"
        systemctl restart systemd-resolved 2>/dev/null || \
            echo -e "${RED}Could not start systemd-resolved.${NC}"
    else
        echo -e "${YELLOW}systemd-resolved not present - restarting local caching resolvers instead (if any).${NC}"
        systemctl is-active --quiet nscd 2>/dev/null && systemctl restart nscd 2>/dev/null || true
        systemctl is-active --quiet dnsmasq 2>/dev/null && systemctl restart dnsmasq 2>/dev/null || true
    fi

    if systemctl is-active --quiet NetworkManager 2>/dev/null; then
        echo -e "${YELLOW}Restarting active NetworkManager...${NC}"
        systemctl restart NetworkManager 2>/dev/null || \
            echo -e "${RED}NetworkManager restart failed.${NC}"
    fi

    print_separator
    echo -e "${BOLD}=== DNS status (after) ===${NC}"
    if command -v resolvectl >/dev/null 2>&1; then
        resolvectl status 2>/dev/null
    else
        cat /etc/resolv.conf 2>/dev/null
    fi

    CURRENT_DNS=$(_get_live_dns)
    save_config
    echo -e "${GREEN}DNS reset complete.${NC}"
}

# ========== Swap Manager ==========
manage_swap() {
    echo -e "\n${YELLOW}Swap Manager${NC}"
    print_separator
    echo -e "${BOLD}Current memory/swap:${NC}"
    free -h
    print_separator
    echo "1) Create/resize swap file"
    echo "2) Remove swap file"
    echo "3) Back"
    read -p "Choice [1-3]: " sc
    case $sc in
        1)
            read -p "Swap size in MB (default 2048): " sz
            sz=${sz:-2048}
            if [[ ! "$sz" =~ ^[0-9]+$ ]] || [ "$sz" -lt 64 ]; then
                echo -e "${RED}Invalid size (minimum 64 MB).${NC}"; return 1
            fi
            local avail_mb
            avail_mb=$(df -BM --output=avail / 2>/dev/null | tail -n1 | tr -dc '0-9')
            if [[ -n "$avail_mb" && "$avail_mb" -le $((sz + 256)) ]]; then
                echo -e "${RED}Not enough free disk space on / (available: ${avail_mb}MB, needed: $((sz + 256))MB).${NC}"
                return 1
            fi
            local swapfile="/swapfile"
            if grep -q "^${swapfile}[[:space:]]" /proc/swaps 2>/dev/null; then
                echo -e "${YELLOW}Disabling existing $swapfile to resize it...${NC}"
                if ! swapoff "$swapfile"; then
                    echo -e "${RED}Could not disable existing swap (not enough free RAM). Aborting.${NC}"
                    return 1
                fi
            fi
            rm -f "$swapfile" 2>/dev/null
            echo -e "${YELLOW}Allocating ${sz}MB at $swapfile...${NC}"
            local allocated=0
            if command -v fallocate >/dev/null 2>&1 && fallocate -l "${sz}M" "$swapfile" 2>/dev/null; then
                chmod 600 "$swapfile"
                if mkswap "$swapfile" >/dev/null 2>&1 && swapon "$swapfile" 2>/dev/null; then
                    allocated=1
                else
                    rm -f "$swapfile"
                fi
            fi
            if [ "$allocated" -eq 0 ]; then
                echo -e "${YELLOW}Using dd to allocate contiguous swap file...${NC}"
                dd if=/dev/zero of="$swapfile" bs=1M count="$sz" status=progress || { rm -f "$swapfile"; return 1; }
                chmod 600 "$swapfile"
                mkswap "$swapfile" >/dev/null || { echo -e "${RED}mkswap failed.${NC}"; rm -f "$swapfile"; return 1; }
                swapon "$swapfile" || { echo -e "${RED}swapon failed.${NC}"; rm -f "$swapfile"; return 1; }
            fi
            if ! grep -qE "^[^#]*${swapfile}[[:space:]]" /etc/fstab 2>/dev/null; then
                echo "$swapfile none swap sw 0 0" >> /etc/fstab
            fi
            sysctl_persist "swap" "vm.swappiness = 10
vm.vfs_cache_pressure = 50"
            echo -e "${GREEN}Swap enabled and persisted in /etc/fstab.${NC}"
            free -h
            ;;
        2)
            local swapfile="/swapfile"
            if confirm_action "Remove swap file $swapfile?"; then
                if grep -q "^${swapfile}[[:space:]]" /proc/swaps 2>/dev/null; then
                    if ! swapoff "$swapfile"; then
                        echo -e "${RED}swapoff failed (not enough free RAM to move swap pages back).${NC}"
                        return 1
                    fi
                fi
                sed -i "\|^${swapfile}[[:space:]]|d" /etc/fstab 2>/dev/null
                rm -f "$swapfile"
                sysctl_unpersist "swap"
                sysctl --system >/dev/null 2>&1
                echo -e "${GREEN}Swap file removed.${NC}"
                free -h
            else
                echo -e "${YELLOW}Cancelled.${NC}"
            fi
            ;;
        3) return 0 ;;
        *) echo -e "${RED}Invalid choice.${NC}" ;;
    esac
}

# ========== Install Sub Template (3x-ui gotham-batman) ==========
install_sub_template() {
    echo -e "${YELLOW}Installing 3x-ui sub template (gotham-batman)...${NC}"
    print_separator
    local dest="/etc/3x-ui/sub_templates/gotham-batman"
    if ! mkdir -p "$dest"; then
        echo -e "${RED}Could not create $dest${NC}"; return 1
    fi

    local url="https://raw.githubusercontent.com/parhampahlevann/sub/main/sub.html?t=$(date +%s)"
    local tmp_file="${dest}/sub.html.tmp"
    echo -e "${YELLOW}Downloading sub.html...${NC}"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 -o "$tmp_file" "$url"; then
        rm -f "$tmp_file"
        echo -e "${RED}Download failed - check connectivity/URL.${NC}"
        return 1
    fi
    if [ ! -s "$tmp_file" ]; then
        echo -e "${RED}Downloaded file is empty - aborting without touching index.html.${NC}"
        rm -f "$tmp_file"
        return 1
    fi
    mv -f "$tmp_file" "${dest}/sub.html"
    cp -f "${dest}/sub.html" "${dest}/index.html"
    chmod 644 "${dest}/sub.html" "${dest}/index.html"
    ls -la "$dest"
    echo -e "${GREEN}فایل‌ها دانلود شد! ($dest)${NC}"
    if [ ! -d /etc/x-ui ] && [ ! -d /usr/local/x-ui ] && ! command -v x-ui >/dev/null 2>&1; then
        echo -e "${YELLOW}Note: 3x-ui doesn't look installed on this system - template saved but unused until it is.${NC}"
    fi
}

# ========== Set MTU 1476 (persist via @reboot cron) ==========
set_mtu_1476() {
    local target_if="eth0"
    if ! ip link show "$target_if" >/dev/null 2>&1; then
        echo -e "${YELLOW}No eth0 on this box, using the detected default interface: $NETWORK_INTERFACE${NC}"
        target_if="$NETWORK_INTERFACE"
    fi

    echo -e "${YELLOW}Running: ip link set mtu 1476 dev $target_if${NC}"
    if ip link set mtu 1476 dev "$target_if"; then
        echo -e "${GREEN}MTU set to 1476 on $target_if.${NC}"
    else
        echo -e "${RED}Failed to set MTU on $target_if.${NC}"
        return 1
    fi

    if command -v crontab >/dev/null 2>&1; then
        local ip_bin cron_line
        ip_bin=$(command -v ip || echo /sbin/ip)
        cron_line="@reboot sleep 10 && $ip_bin link set mtu 1476 dev $target_if"
        _clear_mtu_cron "$target_if"
        (crontab -l 2>/dev/null; echo "$cron_line") | crontab -
        echo -e "${GREEN}Persisted via @reboot crontab entry: $cron_line${NC}"
    else
        echo -e "${YELLOW}crontab not installed - MTU 1476 applied for current runtime only.${NC}"
    fi

    if [[ "$target_if" == "$NETWORK_INTERFACE" ]]; then
        CURRENT_MTU=1476
        save_config
    fi
}

show_menu() {
    load_config
    detect_distro
    while true; do
        show_header
        echo -e "${BOLD}Main Menu:${NC}"
        echo " 1) Install BBR Optimization (stable TCP profile)"
        echo " 2) Configure MTU"
        echo " 3) Configure DNS (IPv4 & IPv6)"
        echo " 4) Firewall Management"
        echo " 5) CPU Optimizer (Full server optimization)"
        echo " 6) Manage IPv6"
        echo " 7) Ping MTU Size Test"
        echo " 8) Show Current DNS"
        echo " 9) Network Speed Test"
        echo "10) Check for Updates"
        echo "11) TCP MUX Configuration (Enhanced)"
        echo "12) Reboot System"
        echo "13) Find Best MTU Size"
        echo "14) GitHub Fixer (add raw.githubusercontent.com)"
        echo "15) Uninstall HAProxy (complete removal)"
        echo "16) Server Timezone Fixer (set to Asia/Tehran)"
        echo "17) BBR + fq_codel (alternate high-throughput profile)"
        echo "18) Nameserver Fixer (quick reset: 1.1.1.1 & 8.8.8.8)"
        echo "19) Uninstall BBR"
        echo "20) IPv6 Fixer (disable IPv6 permanently)"
        echo "21) System Lock Fixer (clear stuck dpkg/apt locks)"
        echo "22) UDP Packet-Loss / Drop Optimizer"
        echo "23) TCP Noise Fixer (reordering/jitter tolerance)"
        echo "24) Hetzner MTU Fixer (reset eth0 MTU to 1500)"
        echo "25) Full DNS Reset (systemd-resolved restart+flush+status)"
        echo "26) FULL UNINSTALL (remove every change, restore original state)"
        echo "27) Enable IPv6 (re-enable + persist in /etc/sysctl.conf)"
        echo "28) TCP Fast Open (enable mode 3, persisted)"
        echo "29) Reset DNS (Full flush + restart, incl. NetworkManager)"
        echo "30) Swap Manager (create/resize/remove swap)"
        echo "31) Install Sub Template (3x-ui gotham-batman)"
        echo "32) Set MTU 1476 (persist via @reboot cron)"
        echo "33) fq VIP"
        echo "34) TCPMSS Clamping Optimizer (1240 / Auto-Benchmark / tcpdump)"
        echo "35) BBR Full (WaterWall fixed profile - exact values only)"
        echo "36) Exit"
        read -p "Enter your choice [1-36]: " choice
        choice="${choice// /}"
        case $choice in
            1)  install_bbr ;;
            2)  echo -e "Current MTU: $CURRENT_MTU"
                read -p "New MTU (576-9000): " m
                if [[ "$m" =~ ^[0-9]+$ ]]; then
                    configure_mtu "$m"
                else
                    echo -e "${RED}Invalid MTU.${NC}"
                fi
                ;;
            3)  configure_dns ;;
            4)  manage_firewall ;;
            5)  cpu_optimizer; continue ;;
            6)  manage_ipv6 ;;
            7)  ping_mtu ;;
            8)  show_dns ;;
            9)  speed_test ;;
            10) self_update ;;
            11) configure_tcp_mux ;;
            12) system_reboot ;;
            13) find_best_mtu ;;
            14) github_fixer ;;
            15) uninstall_haproxy_full ;;
            16) timezone_fixer ;;
            17) bbr_fq_codel ;;
            18) nameserver_fixer ;;
            19) uninstall_bbr ;;
            20) ipv6_disable_full ;;
            21) system_lock_fixer ;;
            22) udp_optimizer ;;
            23) tcp_noise_fixer ;;
            24) hetzner_mtu_fixer ;;
            25) reset_full_dns ;;
            26) full_uninstall ;;
            27) enable_ipv6 ;;
            28) tcp_fastopen_enable ;;
            29) reset_dns_full ;;
            30) manage_swap ;;
            31) install_sub_template ;;
            32) set_mtu_1476 ;;
            33) fq_vip ;;
            34) configure_tcpmss; continue ;;
            35) bbr_full ;;
            36) echo -e "${GREEN}Bye!${NC}"; exit 0 ;;
            *)  echo -e "${RED}Invalid option!${NC}" ;;
        esac
        read -p "Press [Enter] to continue..."
    done
}

check_root
check_requirements
init_runtime
show_menu
