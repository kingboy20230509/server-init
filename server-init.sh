#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C SYSTEMD_PAGER=cat
umask 022

step=环境检查
temporary_file=
staging_dir=
held_packages=()
managed_marker='# Managed by server-init'
guard_name=90-server-init-defer-start.conf

report_error() {
    printf '错误（%s，server-init.sh 第 %s 行）%s\n' "$step" "$1" "$2" >&2
}

die() {
    report_error "${BASH_LINENO[0]}" "$1"
    exit 1
}

cleanup() {
    local status=$?
    if [[ -n "$temporary_file" ]]; then
        if ! rm -f -- "$temporary_file"; then
            report_error "$LINENO" '无法清理临时配置。'
            status=1
        fi
    fi
    if [[ -n "$staging_dir" ]]; then
        if ! rm -rf -- "$staging_dir"; then
            report_error "$LINENO" '无法清理 Fail2ban 配置校验目录。'
            status=1
        fi
    fi
    if (( ${#held_packages[@]} > 0 )); then
        if ! apt-mark unhold "${held_packages[@]}"; then
            report_error "$LINENO" '无法恢复 APT 锁定状态，请根据上方提示检查。'
            status=1
        fi
    fi
    exit "$status"
}

trap 'status=$?; report_error "$LINENO" "命令失败，退出码 $status。"; exit "$status"' ERR
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

begin_step() {
    step=$1
    printf '\n== %s ==\n' "$step"
}

preflight() {
    [[ "$(uname -s)" == Linux && -r /etc/os-release ]] || die '仅支持 Debian 和 Ubuntu。'
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|ubuntu) ;;
        *) die '仅支持 Debian 和 Ubuntu。' ;;
    esac
    [[ "$EUID" -eq 0 ]] || die '请以 root 身份运行，或执行 sudo bash install.sh。'
    [[ -d /run/systemd/system && -t 0 ]] || die '需要运行中的 systemd 和交互式终端。'
    [[ $# -eq 0 ]] || die '此脚本通过终端接收输入，无需命令行参数。'
    local command
    for command in apt-get dpkg-query apt-mark flock systemctl timedatectl; do
        command -v "$command" >/dev/null || die "缺少命令 $command。"
    done
    systemctl show --property=Version --value >/dev/null
    exec 9>/run/lock/server-init.lock
    flock -n 9 || die '已有另一个初始化进程。'
}

write_managed_file() {
    local target=$1 mode=0644
    local first_line
    [[ ! -L "$target" ]] || die "配置路径为符号链接，请先检查 $target。"
    if [[ -e "$target" ]]; then
        [[ -f "$target" ]] || die "配置路径不是普通文件，请先检查 $target。"
        IFS= read -r first_line < "$target"
        [[ "$first_line" == "$managed_marker" ]] || die "配置已由其他程序管理，请先检查 $target。"
    fi
    temporary_file=$(mktemp "${target}.XXXXXX")
    printf '%s\n' "$managed_marker" > "$temporary_file"
    cat >> "$temporary_file"
    if [[ -f "$target" ]] && cmp -s -- "$temporary_file" "$target"; then
        rm -- "$temporary_file"
    else
        chmod "$mode" "$temporary_file"
        mv -T -- "$temporary_file" "$target"
    fi
    temporary_file=
}

guard_service_start() {
    local unit=$1 target
    target="/etc/systemd/system/$unit.d/$guard_name"
    mkdir -p -- "${target%/*}"
    # Keep the service guarded across a failed install or an unexpected reboot.
    write_managed_file "$target" <<EOF
[Unit]
ConditionPathExists=!$target
EOF
    systemctl daemon-reload
}

remove_service_guard() {
    local unit=$1 target first_line
    target="/etc/systemd/system/$unit.d/$guard_name"
    [[ -f "$target" && ! -L "$target" ]] || return 0
    IFS= read -r first_line < "$target"
    [[ "$first_line" == "$managed_marker" ]] || return 0
    rm -- "$target"
    systemctl daemon-reload
}

start_guarded_service() {
    local unit=$1
    remove_service_guard "$unit"
    systemctl enable --now "$unit"
    systemctl is-active --quiet "$unit"
}

package_installed() {
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" == installed ]]
}

ufw_is_active() {
    local status
    command -v ufw >/dev/null || return 1
    status=$(ufw status) || die '无法读取 UFW 状态。'
    [[ "$status" == 'Status: active'* ]]
}

select_firewall() {
    local conflicts=""
    firewall_package=firewalld
    if package_installed cloud-init; then
        conflicts=$(dpkg-query -W -f='${Conflicts}' cloud-init)
    fi
    if [[ "$conflicts" =~ (^|[[:space:],])firewalld([[:space:],]|$) ]]; then
        firewall_package=ufw
        printf '检测到已安装的 cloud-init 声明与 Firewalld 冲突。保留 cloud-init，使用 UFW。\n'
    elif ! systemctl is-active --quiet firewalld.service && ufw_is_active; then
        firewall_package=ufw
        printf '检测到 UFW 已启用，继续使用现有防火墙。\n'
    fi
}

check_firewall_conflicts() {
    local unit
    for unit in nftables.service netfilter-persistent.service iptables.service ip6tables.service ebtables.service ipset.service; do
        if systemctl is-active --quiet "$unit"; then
            die "检测到 $unit 正在管理防火墙。请从控制台确认迁移方案后再启用 $firewall_package。"
        fi
    done
    if [[ "$firewall_package" == ufw ]] && systemctl is-active --quiet firewalld.service; then
        die 'Firewalld 正在运行，请从控制台检查现有防火墙。'
    elif [[ "$firewall_package" == firewalld ]] && ufw_is_active; then
        die 'UFW 正在运行，请从控制台检查现有防火墙。'
    fi
}

install_packages() {
    begin_step '更新和安装系统软件包'
    local package unit existing_holds
    local -a packages=(cron sudo "$firewall_package" fail2ban tzdata iproute2 python3-systemd)
    local -a missing=()
    local -a apt_install=(apt-get -y -o Dpkg::Options::=--force-confold)
    if [[ "$firewall_package" == ufw ]]; then
        packages+=(nftables)
    fi
    existing_holds=$(apt-mark showhold)
    for unit in "$firewall_package" fail2ban; do
        if systemctl is-active --quiet "$unit.service" || { [[ "$unit" == ufw ]] && ufw_is_active; }; then
            if ! grep -Fxq -- "$unit" <<< "$existing_holds"; then
                held_packages+=("$unit")
                apt-mark hold "$unit"
            fi
            printf '本次 APT 更新跳过运行中的 %s 软件包，以保留运行时规则。\n' "$unit"
        else
            [[ "$(systemctl show --property=LoadState --value "$unit.service")" != masked ]] ||
                die "$unit.service 已被屏蔽，请先检查现有 systemd 设置。"
            guard_service_start "$unit.service"
        fi
    done

    for package in "${packages[@]}"; do
        if ! package_installed "$package"; then
            missing+=("$package")
        fi
    done
    apt-get update
    # Ubuntu's needrestart can otherwise restart an active firewall during upgrades.
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 "${apt_install[@]}" upgrade
    if (( ${#missing[@]} > 0 )); then
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 "${apt_install[@]}" --no-remove install "${missing[@]}"
    fi
    if (( ${#held_packages[@]} > 0 )); then
        apt-mark unhold "${held_packages[@]}"
        held_packages=()
    fi
    if [[ "$firewall_package" == ufw ]] && ! package_installed firewalld; then
        remove_service_guard firewalld.service
    fi

    begin_step '设置时区并启动 Cron'
    timedatectl set-timezone Asia/Shanghai
    systemctl enable --now cron.service
    systemctl is-active --quiet cron.service
}

add_ssh_port() {
    local port=$1 existing
    if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
        die 'SSH 端口必须是 1 至 65535 之间的整数。'
    fi
    port=$((10#$port))
    for existing in "${ssh_ports[@]}"; do
        [[ "$existing" != "$port" ]] || return 0
    done
    ssh_ports+=("$port")
}

detect_ssh_ports() {
    local bound configured port client_ip client_port server_ip session_port extra
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        read -r client_ip client_port server_ip session_port extra <<< "$SSH_CONNECTION"
        if [[ -n "$client_ip" && -n "$client_port" && -n "$server_ip" && -n "$session_port" && -z "$extra" ]]; then
            add_ssh_port "$session_port"
        fi
    fi

    if command -v ss >/dev/null; then
        bound=$(ss -H -ltnp | awk '
            /"sshd(-[^"]+)?"/ {
                address = ($1 == "tcp" ? $5 : $4)
                sub(/^.*:/, "", address)
                print address
            }')
        for port in $bound; do
            add_ssh_port "$port"
        done
    fi

    if systemctl is-active --quiet ssh.socket; then
        bound=$(systemctl show --property=Listen --value ssh.socket | awk '
            { for (i = 2; i <= NF; i++)
                  if ($i == "(Stream)") {
                      address = $(i - 1)
                      sub(/^.*:/, "", address)
                      if (address ~ /^[0-9]+$/) print address
                  }
            }')
        for port in $bound; do
            add_ssh_port "$port"
        done
    elif command -v sshd >/dev/null; then
        if configured=$(sshd -T 2>/dev/null); then
            bound=$(awk '
                $1 == "port" { print $2 }
                $1 == "listenaddress" {
                    address = $2
                    sub(/^.*:/, "", address)
                    if (address ~ /^[0-9]+$/) print address
                }' <<< "$configured")
            for port in $bound; do
                add_ssh_port "$port"
            done
        else
            printf '无法读取 sshd 的有效配置。请核对运行中监听端口是否完整。\n'
        fi
    fi
}

choose_ssh_ports() {
    begin_step '确认 SSH 端口'
    local input port
    local -a entered=()
    ssh_ports=()
    detect_ssh_ports
    if (( ${#ssh_ports[@]} > 0 )); then
        printf '检测到 SSH 端口 %s。\n' "${ssh_ports[*]}"
        read -r -p '补充 SSH 端口，多项以空格分隔。直接回车沿用检测结果。' input
    else
        read -r -p '未检测到 SSH 端口。请输入实际 TCP 端口，多项以空格分隔。' input
    fi
    read -r -a entered <<< "$input"
    for port in "${entered[@]}"; do
        add_ssh_port "$port"
    done
    (( ${#ssh_ports[@]} > 0 )) || die '没有可用的 SSH 端口，停止初始化。'
}

record_ssh_ports() {
    detect_ssh_ports
    if [[ "$firewall_package" == firewalld ]] && (( ${#ssh_ports[@]} > 15 )); then
        die 'Fail2ban 的 Firewalld 多端口动作最多支持 15 个 SSH 端口。'
    fi
    ssh_port_csv=$(IFS=,; printf '%s' "${ssh_ports[*]}")
}

firewall_query() {
    local answer status
    if answer=$("$@"); then
        [[ "$answer" == yes ]] || die 'Firewalld 返回了意外的查询结果。'
        return 0
    else
        status=$?
        [[ "$status" -eq 1 && "$answer" == no ]] || die "Firewalld 查询失败，退出码 $status。"
        return 1
    fi
}

firewall_zones() {
    local zone
    "$@" --get-default-zone
    "$@" --list-all-zones | awk '
        /^[^[:space:]]/ { zone = $1 }
        /^[[:space:]]+(interfaces|sources):[[:space:]]+[^[:space:]]/ { print zone }'
    # NetworkManager can assign a zone without listing it in the permanent XML.
    if command -v nmcli >/dev/null && systemctl is-active --quiet NetworkManager.service; then
        local profiles uuid
        profiles=$(nmcli -t -f UUID connection show)
        for uuid in $profiles; do
            zone=$(nmcli -g connection.zone connection show uuid "$uuid")
            if [[ -n "$zone" && "$zone" != -- ]]; then
                printf '%s\n' "$zone"
            fi
        done
    fi
}

prepare_firewall() {
    begin_step '在 Firewalld 中放行 SSH 端口'
    local running=no output permanent_zones runtime_zones='' zone port rule input needs_allow=no
    local -a permanent=(firewall-offline-cmd)
    local -a runtime=(firewall-cmd)
    if systemctl is-active --quiet firewalld.service; then
        running=yes
        permanent=(firewall-cmd --permanent)
        runtime_zones=$(firewall_zones "${runtime[@]}")
    else
        check_firewall_conflicts
        output=$(firewall-offline-cmd --direct --get-all-rules)
        [[ -z "$output" ]] || die '发现已有 Firewalld 直接规则，请通过控制台确认 SSH 路径后启用 Firewalld。'
        for rule in /etc/firewalld/policies/*.xml; do
            [[ ! -e "$rule" ]] || die '发现自定义 Firewalld 策略，请通过控制台确认 SSH 路径后启用 Firewalld。'
        done
        if grep -Eq '^[[:space:]]*FirewallBackend[[:space:]]*=[[:space:]]*iptables([[:space:]]|$)' /etc/firewalld/firewalld.conf; then
            die '检测到旧版 iptables 后端设置，请通过控制台检查现有规则后启用 Firewalld。'
        fi
    fi
    permanent_zones=$(firewall_zones "${permanent[@]}")
    firewall_zone_list=$(printf '%s\n' "$permanent_zones" "$runtime_zones" | awk 'NF && !seen[$0]++')
    [[ -n "$firewall_zone_list" ]] || die '无法确定 SSH 所使用的 Firewalld 区域。'
    printf 'SSH 端口 %s。涉及的防火墙区域 %s。\n' "${ssh_ports[*]}" "$(paste -sd ' ' <<< "$firewall_zone_list")"
    for zone in $firewall_zone_list; do
        if [[ "$running" == no ]]; then
            output=$(firewall-offline-cmd --zone="$zone" --list-rich-rules)
            if [[ "$output" =~ (^|[[:space:]])(drop|reject)([[:space:]]|$) ]]; then
                die "区域 $zone 包含拒绝类规则，请通过控制台确认 SSH 路径后启用 Firewalld。"
            fi
        fi
        for port in "${ssh_ports[@]}"; do
            if ! firewall_query "${permanent[@]}" --zone="$zone" --query-port="$port/tcp"; then
                needs_allow=yes
            elif [[ "$running" == yes ]] && ! firewall_query "${runtime[@]}" --zone="$zone" --query-port="$port/tcp"; then
                needs_allow=yes
            fi
        done
    done
    if [[ "$needs_allow" == yes && "$firewall_zone_list" == *$'\n'* ]]; then
        read -r -p '检测到多个网络区域。确认在上述区域放行 SSH 请输入 YES，默认停止。' input
        [[ "$input" == YES ]] || die '未确认多区域放行，停止初始化。'
    fi

    # Verify permanent rules before touching the live rules or starting the service.
    for zone in $firewall_zone_list; do
        for port in "${ssh_ports[@]}"; do
            if ! firewall_query "${permanent[@]}" --zone="$zone" --query-port="$port/tcp"; then
                "${permanent[@]}" --zone="$zone" --add-port="$port/tcp"
            fi
            firewall_query "${permanent[@]}" --zone="$zone" --query-port="$port/tcp" ||
                die "区域 $zone 的永久端口 $port/tcp 未通过校验。"
        done
    done
    firewall-offline-cmd --check-config

    if [[ "$running" == no ]]; then
        start_guarded_service firewalld.service
    else
        systemctl enable firewalld.service
    fi
    firewall-cmd --state

    # Adding individual runtime rules preserves runtime-only configuration and current bans.
    for zone in $firewall_zone_list; do
        for port in "${ssh_ports[@]}"; do
            if ! firewall_query "${runtime[@]}" --zone="$zone" --query-port="$port/tcp"; then
                "${runtime[@]}" --zone="$zone" --add-port="$port/tcp"
            fi
            firewall_query "${runtime[@]}" --zone="$zone" --query-port="$port/tcp" ||
                die "区域 $zone 的运行时端口 $port/tcp 未通过校验。"
        done
    done
}

prepare_ufw() {
    begin_step '在 UFW 中放行 SSH 端口'
    local port added running=no ipv6=no
    if ufw_is_active; then
        running=yes
    else
        check_firewall_conflicts
        grep -Fxq MANAGE_BUILTINS=no /etc/default/ufw ||
            die 'UFW 配置可能会替换系统规则，请先从控制台检查 MANAGE_BUILTINS。'
    fi
    if [[ -s /proc/net/if_inet6 ]]; then
        if grep -Fxq IPV6=yes /etc/default/ufw; then
            ipv6=yes
        elif [[ "$running" == no ]]; then
            die '系统已启用 IPv6，先确认 UFW 的 IPv6 配置以避免阻断 SSH。'
        fi
    fi

    for port in "${ssh_ports[@]}"; do
        if [[ "$running" == yes ]]; then
            ufw allow "$port/tcp"
        else
            ufw prepend allow "$port/tcp"
        fi
    done
    added=$(ufw show added)
    for port in "${ssh_ports[@]}"; do
        grep -Fxq "ufw allow $port/tcp" <<< "$added" ||
            die "UFW 的永久端口 $port/tcp 未通过校验。"
    done

    if [[ "$running" == no ]]; then
        ufw --force enable
    fi
    start_guarded_service ufw.service
    ufw_is_active || die 'UFW 未启用。'
    for port in "${ssh_ports[@]}"; do
        iptables -C ufw-user-input -p tcp --dport "$port" -j ACCEPT
        if [[ "$ipv6" == yes ]]; then
            ip6tables -C ufw6-user-input -p tcp --dport "$port" -j ACCEPT
        fi
    done
}

verify_fail2ban_config() {
    local config_dir=$1 ban_action=$2 expected_ban=$3 dump
    fail2ban-client -c "$config_dir" -t
    dump=$(fail2ban-client -c "$config_dir" -d)
    python3 - "$ssh_port_csv" "$ban_action" "$expected_ban" 3<<< "$dump" <<'PY'
import ast
import os
import sys

with os.fdopen(3, encoding="utf-8") as stream:
    commands = [ast.literal_eval(line) for line in stream if line.startswith("[")]

ports, action, ban = sys.argv[1:]
prefix = ["multi-set", "sshd", "action", action]
settings = {}
for command in commands:
    if command[:4] == prefix:
        settings.update(command[4])

start = settings.get("actionstart", "")
if action == "firewallcmd-multiport":
    expected_start = "firewall-cmd --direct --add-rule <family> filter INPUT_direct"
    unban = ban.replace("--add-rule", "--remove-rule", 1)
    expected_block = "DROP"
else:
    expected_start = "nft add rule inet f2b-table f2b-chain $proto dport"
    unban = ban.replace("add element", "delete element", 1)
    expected_block = "drop"
    if settings.get("type") != "multiport" or "hook input" not in start or "saddr @<addr_set> drop" not in start:
        sys.exit("nftables 封禁动作必须只过滤 SSH TCP 端口。")

if (
    ["add", "sshd", "systemd"] not in commands
    or ["set", "sshd", "addaction", action] not in commands
    or ["start", "sshd"] not in commands
    or settings.get("port") != ports
    or settings.get("protocol") != "tcp"
    or settings.get("name") != "sshd"
    or settings.get("blocktype") != expected_block
    or expected_start not in start
    or ports not in start
    or settings.get("actionban") != ban
    or settings.get("actionunban") != unban
):
    sys.exit("sshd jail 的实际后端、端口或封禁动作与预期不符，请检查已有覆盖配置。")
PY
}

configure_fail2ban() {
    begin_step '配置 Fail2ban SSH 防护'
    local jail_file=jail.d/99-server-init-sshd.local
    local ban_action action_options block_type expected_ban
    local live_ports live_ban live_block attempt
    if [[ "$firewall_package" == ufw ]]; then
        ban_action=nftables
        action_options='type=multiport, '
        block_type=drop
        expected_ban='nft add element inet f2b-table <addr_set> \{ <ip> \}'
        nft list tables >/dev/null
    else
        ban_action=firewallcmd-multiport
        action_options=''
        block_type=DROP
        expected_ban='firewall-cmd --direct --add-rule <family> filter f2b-sshd 0 -s <ip> -j DROP'
        firewall-cmd --direct --get-all-rules >/dev/null
    fi
    [[ -r "/etc/fail2ban/action.d/$ban_action.conf" ]] ||
        die "当前 Fail2ban 软件包缺少 $ban_action 动作。"
    python3 -c 'from systemd import journal'

    staging_dir=$(mktemp -d)
    cp -a -- /etc/fail2ban/. "$staging_dir/"
    [[ ! -L "$staging_dir/jail.d" ]] || die 'Fail2ban 的 jail.d 为符号链接，请先检查已有配置。'
    write_managed_file "$staging_dir/$jail_file" <<EOF
[sshd]
enabled = true
backend = systemd
filter = sshd[journalmatch="_SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session"]
port = $ssh_port_csv
action = ${ban_action}[${action_options}name=sshd, port="$ssh_port_csv", protocol=tcp, blocktype=$block_type]
EOF
    verify_fail2ban_config "$staging_dir" "$ban_action" "$expected_ban"
    tail -n +2 -- "$staging_dir/$jail_file" > "$staging_dir/jail-body"
    write_managed_file "/etc/fail2ban/$jail_file" < "$staging_dir/jail-body"
    rm -rf -- "$staging_dir"
    staging_dir=

    local -a action_query=(fail2ban-client get sshd action "$ban_action")
    if systemctl is-active --quiet fail2ban.service; then
        systemctl enable fail2ban.service
        if live_ports=$("${action_query[@]}" port 2>/dev/null) &&
            live_ban=$("${action_query[@]}" actionban 2>/dev/null) &&
            live_block=$("${action_query[@]}" blocktype 2>/dev/null) &&
            [[ "$live_ports" == "$ssh_port_csv" &&
                "$live_ban" == "$expected_ban" && "$live_block" == "$block_type" ]]; then
            fail2ban-client reload sshd
        else
            fail2ban-client reload --restart sshd
        fi
    else
        start_guarded_service fail2ban.service
    fi

    for ((attempt=1; attempt<=10; attempt++)); do
        if fail2ban-client status sshd >/dev/null 2>&1; then
            break
        fi
        sleep 1
    done
    [[ "$("${action_query[@]}" port)" == "$ssh_port_csv" &&
        "$("${action_query[@]}" actionban)" == "$expected_ban" &&
        "$("${action_query[@]}" blocktype)" == "$block_type" ]] ||
        die 'Fail2ban 运行中的 SSH jail 未加载预期的防火墙动作。'
}

offer_remove_ssh_service() {
    local port zone input service_info
    local -a zones_with_service=()
    for port in "${ssh_ports[@]}"; do
        [[ "$port" != 22 ]] || return 0
    done
    [[ ! -e /etc/firewalld/services/ssh.xml && ! -L /etc/firewalld/services/ssh.xml ]] || return 0
    service_info=$(firewall-cmd --info-service=ssh)
    if ! awk '
        $1 == "ports:" { valid = (NF == 2 && $2 == "22/tcp") }
        $1 ~ /^(protocols|source-ports|modules|destination|includes|helpers):$/ && NF > 1 { extra = 1 }
        END { exit !(valid && !extra) }' <<< "$service_info"; then
        return 0
    fi
    for zone in $firewall_zone_list; do
        if firewall_query firewall-cmd --permanent --zone="$zone" --query-service=ssh ||
            firewall_query firewall-cmd --zone="$zone" --query-service=ssh; then
            zones_with_service+=("$zone")
        fi
    done
    (( ${#zones_with_service[@]} > 0 )) || return 0
    printf '\n区域 %s 仍有内置 ssh 服务规则（22/tcp）。\n' "${zones_with_service[*]}"
    read -r -p '若已从另一个终端验证新 SSH 连接，输入 REMOVE-SSH 删除该内置规则。默认保留。' input
    [[ "$input" == REMOVE-SSH ]] || return 0
    for zone in "${zones_with_service[@]}"; do
        if firewall_query firewall-cmd --permanent --zone="$zone" --query-service=ssh; then
            firewall-cmd --permanent --zone="$zone" --remove-service=ssh
        fi
        if firewall_query firewall-cmd --zone="$zone" --query-service=ssh; then
            firewall-cmd --zone="$zone" --remove-service=ssh
        fi
    done
}

show_results() {
    begin_step '检查安装结果'
    local unit
    dpkg-query -W cron sudo "$firewall_package" fail2ban
    printf '时区 %s\n' "$(timedatectl show --property=Timezone --value)"
    printf '已放行的 SSH 端口 %s\n' "${ssh_ports[*]}"
    for unit in cron.service "$firewall_package.service" fail2ban.service; do
        printf '\n%s\n' "$unit"
        systemctl is-enabled "$unit"
        systemctl is-active "$unit"
    done
    printf '\n当前防火墙规则\n'
    if [[ "$firewall_package" == ufw ]]; then
        ufw status verbose
    else
        firewall-cmd --list-all-zones
    fi
    printf '\nFail2ban 服务及 SSH 防护状态\n'
    fail2ban-client status
    fail2ban-client status sshd
}

main() {
    local reboot_answer
    preflight "$@"
    select_firewall
    if [[ "$firewall_package" == ufw ]] || ! systemctl is-active --quiet firewalld.service; then
        check_firewall_conflicts
    fi
    choose_ssh_ports
    install_packages
    record_ssh_ports
    if [[ "$firewall_package" == ufw ]]; then
        prepare_ufw
        configure_fail2ban
    else
        prepare_firewall
        configure_fail2ban
        offer_remove_ssh_service
    fi
    show_results
    printf '\n初始化完成。\n'
    read -r -p '现在重启服务器？输入 YES 确认，默认不重启。' reboot_answer
    if [[ "$reboot_answer" == YES ]]; then
        systemctl reboot
    else
        printf '已选择不重启。\n'
    fi
}

main "$@"
