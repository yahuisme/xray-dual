#!/bin/bash

# ==============================================================================
# Xray 双协议极简一键安装脚本 (VLESS-Reality & Shadowsocks-2022)
# 系统支持: Debian 10+ / Ubuntu 20.04+
# 版本: v26.12.04
# ==============================================================================

set -euo pipefail

# --- 全局常量定义 ---
readonly SCRIPT_VERSION="v26.12.04"
readonly xray_config_path="/usr/local/etc/xray/config.json"
readonly xray_binary_path="/usr/local/bin/xray"
readonly xray_install_script_url="https://raw.githubusercontent.com/XTLS/Xray-install/e741a4f56d368afbb9e5be3361b40c4552d3710d/install-release.sh"
readonly xray_install_script_sha256="7f70c95f6b418da8b4f4883343d602964915e28748993870fd554383afdbe555"

# --- 颜色定义 ---
# Use a shared palette only when both output channels are terminals.
# This also keeps read -p prompts (stderr) plain under redirection.
red='' green='' yellow='' magenta='' cyan='' none=''
if [[ -t 1 && -t 2 && ! -v NO_COLOR && ${TERM:-dumb} != dumb ]]; then
    red=$'\033[91m' green=$'\033[92m' yellow=$'\033[93m'
    magenta=$'\033[95m' cyan=$'\033[96m' none=$'\033[0m'
fi
readonly red green yellow magenta cyan none

# --- 全局变量 ---
xray_status_info=""
config_backup=""
config_written=false
config_was_active=false
pending_config_file=""
transaction_backup=""
transaction_ready=false
transaction_was_active=false
transaction_enablement=""
recovery_pending=false

# 中断/退出也经过事务恢复；普通失败已尝试过恢复时不重复覆盖。
trap 'on_exit $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- 辅助函数 ---
error() {
    printf '\n%b[✖] %s%b\n\n' "$red" "$1" "$none" >&2

    # 根据错误内容提供简单建议
    case "$1" in
        *"网络"*|*"下载"*)
            printf '%b\n' "$yellow提示: 检查网络连接或更换DNS$none" >&2 ;;
        *"权限"*|*"root"*)
            printf '%b\n' "$yellow提示: 请使用 sudo 运行脚本$none" >&2 ;;
        *"端口"*)
            printf '%b\n' "$yellow提示: 尝试使用其他端口号$none" >&2 ;;
    esac
}

info() { printf '\n%b[!] %b%b\n' "$yellow" "$1" "$none"; }
success() { printf '\n%b[✔] %b%b\n' "$green" "$1" "$none"; }
warning() { printf '\n%b[⚠] %b%b\n' "$yellow" "$1" "$none"; }

is_valid_ipv6() {
    local ip="$1" part rest count=0 compressed=false
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:* && "$ip" != *:::* ]] || return 1
    [[ "$ip" != :* || "$ip" == ::* ]] || return 1
    [[ "$ip" != *: || "$ip" == *:: ]] || return 1
    if [[ "$ip" == *::* ]]; then
        compressed=true
        rest=${ip#*::}
        [[ "$rest" != *::* ]] || return 1
        ip=${ip/::/:}
        ip=${ip#:}; ip=${ip%:}
    else
        [[ "$ip" != :* && "$ip" != *: ]] || return 1
    fi
    while [[ -n "$ip" ]]; do
        part=${ip%%:*}
        [[ "$part" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        count=$((count + 1))
        [[ "$ip" == *:* ]] || break
        ip=${ip#*:}
    done
    if "$compressed"; then (( count < 8 )); else (( count == 8 )); fi
}

is_valid_ipv4() {
    local ip="$1" octet
    local -a octets
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -ra octets <<< "$ip"
    for octet in "${octets[@]}"; do
        [[ "$octet" == 0 || "$octet" != 0* ]] || return 1
        (( 10#$octet <= 255 )) || return 1
    done
}

get_public_ip() {
    local ip probe family staged config_dir="${xray_config_path%/*}"
    if [[ -L "$config_dir" || ( -e "$config_dir" && ! -d "$config_dir" ) ]]; then
        error "配置目录不是普通目录，未读取或写入公网 IP 缓存: $config_dir"
        return 1
    fi
    local cache_file="$config_dir/.public-ip"
    # 缓存 1 天，避免每次查看配置都发起网络请求；公网 IP 变更后自动刷新
    if [[ ! -L "$cache_file" && -f "$cache_file" && -r "$cache_file" &&
          -n "$(find "$cache_file" -mmin -1440 -print 2>/dev/null)" ]]; then
        ip=$(<"$cache_file") || ip=''
        if is_valid_ipv4 "$ip" || is_valid_ipv6 "$ip"; then printf '%s\n' "$ip"; return 0; fi
    fi
    for probe in 4:https://api.ipify.org 4:https://ip.sb 4:https://checkip.amazonaws.com \
                 6:https://api6.ipify.org 6:https://ip.sb; do
        family=${probe%%:*}
        ip=$(curl "-$family" --fail --silent --connect-timeout 3 --max-time 5 "${probe#*:}" 2>/dev/null) || continue
        "is_valid_ipv$family" "$ip" || continue
        # 缓存可选；原子替换缓存文件，不跟随旧链接。
        if staged=$(mktemp "${cache_file}.XXXXXX" 2>/dev/null); then
            { printf '%s\n' "$ip" > "$staged" && mv -fT -- "$staged" "$cache_file"; } 2>/dev/null || rm -f -- "$staged" 2>/dev/null || true
        fi
        printf '%s\n' "$ip"
        return 0
    done
    return 1
}

# --- 预检查与环境设置 ---
pre_check() {
    [[ "$(id -u)" != 0 ]] && error "错误: 您必须以root用户身份运行此脚本" && exit 1
    if [ ! -f /etc/debian_version ]; then error "错误: 此脚本仅支持 Debian/Ubuntu 及其衍生系统。" && exit 1; fi
    if ! command -v jq &>/dev/null || ! command -v curl &>/dev/null ||
       ! command -v ss &>/dev/null || ! command -v openssl &>/dev/null ||
       ! command -v sha256sum &>/dev/null || ! command -v pgrep &>/dev/null; then
        info "检测到缺失依赖，正在尝试自动安装..."
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 update >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y jq curl iproute2 openssl coreutils procps >/dev/null 2>&1 || true
        if ! command -v jq &>/dev/null || ! command -v curl &>/dev/null ||
           ! command -v ss &>/dev/null || ! command -v openssl &>/dev/null ||
           ! command -v sha256sum &>/dev/null || ! command -v pgrep &>/dev/null; then
            error "依赖自动安装失败。请手动安装 jq curl iproute2 openssl coreutils procps 后重试。"
            exit 1
        fi
        success "依赖安装成功。"
    fi
}

check_xray_status() {
    if [[ -L "$xray_binary_path" ]]; then
        xray_status_info=" Xray 状态: ${red}核心路径异常${none}"
        return
    fi
    if [[ ! -f "$xray_binary_path" || ! -x "$xray_binary_path" ]]; then
        xray_status_info=" Xray 状态: ${red}未安装${none}"
        return
    fi
    local version_output xray_version
    version_output=$("$xray_binary_path" version 2>/dev/null || true)
    xray_version=$(awk 'NR == 1 {print $2; exit}' <<< "$version_output")
    [[ -n "$xray_version" ]] || xray_version="未知"
    local service_status
    if systemctl is-active --quiet xray 2>/dev/null; then
        service_status="${green}运行中${none}"
    else
        service_status="${yellow}未运行${none}"
    fi
    xray_status_info=" Xray 状态: ${green}已安装${none} | ${service_status} | 版本: ${cyan}${xray_version}${none}"
}

# --- 核心配置生成函数 ---
generate_ss_key() {
    # Xray decodes the SS-2022 server key with standard padded Base64.
    openssl rand -base64 16 | tr -d '\n'
}

inbound_listen() {
    local current="$1"
    if [[ -n "$current" ]]; then
        jq -c '.listen // null' <<< "$current"
    elif [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 && $(< /proc/sys/net/ipv6/conf/all/disable_ipv6) == 0 ]]; then
        printf '"::"\n'
    else
        printf '"0.0.0.0"\n'
    fi
}

build_vless_inbound() {
    local port="$1" uuid="$2" domain="$3" private_key="$4" public_key="$5" shortid="20220701"
    is_valid_port "$port" && is_valid_uuid "$uuid" && is_valid_domain "$domain" || return 1
    [[ "$private_key" =~ ^[A-Za-z0-9_-]{43}$ && "$public_key" =~ ^[A-Za-z0-9_-]{43}$ ]] || return 1
    local current listen
    current=$(get_managed_inbound vless) || return 1
    listen=$(inbound_listen "$current") || return 1
    jq -n --argjson listen "$listen" --argjson port "$port" --arg uuid "$uuid" --arg domain "$domain" --arg private_key "$private_key" --arg shortid "$shortid" \
    '{ "tag": "xray-dual-vless", "listen": $listen, "port": $port, "protocol": "vless", "settings": {"users": [{"id": $uuid, "flow": "xtls-rprx-vision"}], "decryption": "none"}, "streamSettings": {"method": "raw", "security": "reality", "realitySettings": {"show": false, "target": ($domain + ":443"), "xver": 0, "serverNames": [$domain], "privateKey": $private_key, "shortIds": [$shortid]}}, "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]} }'
}

build_ss_inbound() {
    local port="$1" password="$2"
    is_valid_port "$port" && validate_ss2022_password "$password" || return 1
    local current listen
    current=$(get_managed_inbound shadowsocks) || return 1
    listen=$(inbound_listen "$current") || return 1
    jq --argjson listen "$listen" --argjson port "$port" --arg password "$password" \
    '. as $current | { "tag": "xray-dual-ss", "listen": $listen, "port": $port, "protocol": "shadowsocks", "settings": {"method": "2022-blake3-aes-128-gcm", "password": $password} }
     | if $current == null then .settings.network = "tcp,udp"
       elif ($current.settings | has("network")) then .settings.network = $current.settings.network
       else . end' <<< "${current:-null}"
}

generate_reality_keys() {
    local key_pair
    [[ ! -L "$xray_binary_path" ]] || return 1
    key_pair=$("$xray_binary_path" x25519) || return 1
    reality_private_key=$(awk '/PrivateKey:/ {print $2; exit}' <<<"$key_pair")
    reality_public_key=$(awk '/^Password( \(PublicKey\))?:/ {print $NF; exit}' <<<"$key_pair")
    [[ "$reality_private_key" =~ ^[A-Za-z0-9_-]{43}$ && "$reality_public_key" =~ ^[A-Za-z0-9_-]{43}$ ]]
}

get_reality_public_key() {
    local inbound="$1" public private output
    private=$(jq -r '.streamSettings.realitySettings.privateKey // empty' <<< "$inbound") || return 1
    if [[ ! -L "$xray_binary_path" && "$private" =~ ^[A-Za-z0-9_-]{43}$ ]] && output=$("$xray_binary_path" x25519 -i "$private" 2>/dev/null); then
        public=$(awk '/^Password( \(PublicKey\))?:/ {print $NF; exit}' <<< "$output")
        if [[ "$public" =~ ^[A-Za-z0-9_-]{43}$ ]]; then printf '%s\n' "$public"; return 0; fi
    fi
    error "Reality 公钥缺失且无法从私钥推导，未生成订阅。"
    return 1
}

get_reality_pqv() {
    local inbound="$1" seed output verify canonical
    seed=$(jq -r '.streamSettings.realitySettings.mldsa65Seed // empty' <<< "$inbound") || return 1
    [[ -n "$seed" ]] || return 0
    if [[ ! -L "$xray_binary_path" ]] && output=$("$xray_binary_path" mldsa65 -i "$seed" 2>/dev/null); then
        verify=$(awk '/^Verify:/ {print $2; exit}' <<< "$output")
        # ML-DSA-65 Verify is exactly 1952 bytes, unpadded canonical Base64URL.
        if [[ "$verify" =~ ^[A-Za-z0-9_-]{2603}$ ]] &&
           canonical=$(printf '%s=' "$verify" | tr '_-' '/+' | base64 -d | base64 -w0 | tr '+/' '-_' | tr -d '=') &&
           [[ "$canonical" == "$verify" ]]; then
            printf '%s\n' "$verify"
            return 0
        fi
    fi
    error "无法从 REALITY mldsa65Seed 推导有效的 ML-DSA-65 Verify，未生成订阅。"
    return 1
}

load_config() {
    local config
    if [[ ! -f "$1" ]] || ! config=$(jq -ecs 'if length == 1 and (.[0] | type) == "object" and
        (.[0].inbounds == null or (.[0].inbounds | type) == "array")
        then .[0] else error("expected one configuration object") end' "$1" 2>/dev/null); then
        error "配置必须是单个 JSON 对象，且 inbounds 必须为数组，未继续操作。"
        return 1
    fi
    printf '%s\n' "$config"
}

get_managed_inbound() {
    local protocol="$1" config_file="${2:-$xray_config_path}" tag config
    [[ -e "$config_file" || -L "$config_file" ]] || return 0
    config=$(load_config "$config_file") || return 1
    case "$protocol" in
        vless) tag="xray-dual-vless" ;;
        shadowsocks) tag="xray-dual-ss" ;;
        *) return 1 ;;
    esac
    jq -c --arg protocol "$protocol" --arg tag "$tag" 'first(.inbounds[]? | select(
        .tag == $tag or
        (.tag == null and .protocol == $protocol and .listen == "0.0.0.0" and
         (($protocol == "vless" and (.settings.clients // .settings.users)[0].flow == "xtls-rprx-vision" and .streamSettings.security == "reality" and .streamSettings.realitySettings.shortIds[0] == "20220701") or
          ($protocol == "shadowsocks" and .settings.method == "2022-blake3-aes-128-gcm")))
    ))' <<< "$config" 2>/dev/null
}

normalize_version() {
    local version="$1"
    version="${version#v}"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || return 1
    printf '%s\n' "$version"
}

render_config() {
    local existing_config="$1" inbounds_json="$2"
    # Pass full JSON via stdin: managed users and routing rules can exceed argv limits.
    jq -s '
    def managed_vless:
        .protocol == "vless" and (.tag == "xray-dual-vless" or
        (.tag == null and .listen == "0.0.0.0" and
         (.settings.clients // .settings.users)[0].flow == "xtls-rprx-vision" and
         .streamSettings.security == "reality" and .streamSettings.realitySettings.shortIds[0] == "20220701"));
    def modern_vless:
        if managed_vless then
            # Match core alias precedence: clients wins, method/target win.
            .settings.users = (.settings.clients // .settings.users)
            | del(.settings.clients)
            | .streamSettings.method = (.streamSettings.method // .streamSettings.network // "raw")
            | if .streamSettings.method == "tcp" then .streamSettings.method = "raw" else . end
            | del(.streamSettings.network)
            | if (.streamSettings.rawSettings // .streamSettings.tcpSettings) != null then
                .streamSettings.rawSettings = (.streamSettings.rawSettings // .streamSettings.tcpSettings)
              else . end
            | del(.streamSettings.tcpSettings)
            | .streamSettings.realitySettings.target = (.streamSettings.realitySettings.target // .streamSettings.realitySettings.dest)
            | del(.streamSettings.realitySettings.dest)
        else . end;
    if length != 2 or (.[1] | type) != "array" then error("expected configuration and inbound array") else . end
    | . as [$existing, $inbounds] | $existing
    | if type != "object" then error("configuration must be an object") else . end
    | if ((.inbounds // []) | type) != "array" then error("inbounds must be an array") else . end
    | .inbounds = (((.inbounds // []) | map(select(
        .tag != "xray-dual-vless" and .tag != "xray-dual-ss" and
        ((.tag == null and .protocol == "vless" and .listen == "0.0.0.0" and (.settings.clients // .settings.users)[0].flow == "xtls-rprx-vision" and .streamSettings.security == "reality" and .streamSettings.realitySettings.shortIds[0] == "20220701") | not) and
        ((.tag == null and .protocol == "shadowsocks" and .listen == "0.0.0.0" and .settings.method == "2022-blake3-aes-128-gcm") | not)
    ))) + ($inbounds | map(modern_vless)))
    | .log = (.log // {"loglevel": "warning"})
    | .outbounds = (if .outbounds == null
        then [{"protocol": "freedom", "settings": {}, "streamSettings": {"sockopt": {"domainStrategy": "UseIPv4v6"}}}]
        else .outbounds | map(
            if .protocol == "freedom" then
                (if (.targetStrategy // "" | ascii_downcase) != "" and (.targetStrategy | ascii_downcase) != "asis" then .targetStrategy
                 elif (.settings.targetStrategy // "") != "" then .settings.targetStrategy
                 else .settings.domainStrategy // "" end) as $strategy |
                if ($strategy | ascii_downcase) != "" and ($strategy | ascii_downcase) != "asis" then
                    .streamSettings.sockopt.domainStrategy = $strategy
                else . end |
                del(.targetStrategy, .settings.targetStrategy, .settings.domainStrategy)
            else . end)
        end)' <<< "$existing_config"$'\n'"$inbounds_json"
}

write_config() {
    if [[ "$config_written" == true || "${recovery_pending:-false}" == true ]]; then
        error "上次配置恢复未完成，请先处理恢复材料: ${config_backup:-$xray_config_path}"
        return 1
    fi
    if [[ -L "$xray_binary_path" || ! -f "$xray_binary_path" || ! -x "$xray_binary_path" ]]; then
        error "Xray 核心路径异常、缺失或不可执行，未修改配置。"; return 1
    fi
    config_was_active=false
    if [[ -z "$transaction_backup" ]]; then
        local active_state
        active_state=$(systemctl show xray -p ActiveState 2>/dev/null) || return 1
        case "$active_state" in
            ActiveState=active|ActiveState=reloading) config_was_active=true ;;
            ActiveState=inactive|ActiveState=failed) ;;
            *) error "服务状态未知或正在切换，未修改配置。"; return 1 ;;
        esac
    fi
    config_backup=""
    local inbounds_json="$1"
    local config_content existing_config config_dir="${xray_config_path%/*}"
    if [[ -L "$config_dir" ]]; then error "配置目录为符号链接，未修改：$config_dir"; return 1; fi

    if [[ -e "$xray_config_path" || -L "$xray_config_path" ]]; then
        if [[ ! -f "$xray_config_path" ]] || ! existing_config=$(load_config "$xray_config_path"); then
            error "无法读取现有 Xray 配置，未替换。"
            return 1
        fi
    else
        existing_config='{}'
    fi

    # 只替换本脚本管理的 inbound，保留用户其它协议和顶层配置。
    if ! config_content=$(render_config "$existing_config" "$inbounds_json"); then
        error "现有配置不是有效 JSON 或 inbounds 结构无效，未替换。"
        return 1
    fi

    validate_config_ports "$config_content" || return 1

    if [[ ! -d "$config_dir" ]]; then install -d -m 0755 "$config_dir" || return 1; fi
    local tmp_config
    tmp_config=$(mktemp "${xray_config_path}.tmp.XXXXXX.json") || return 1
    pending_config_file="$tmp_config"
    chmod 600 "$tmp_config" || { rm -f "$tmp_config"; return 1; }
    if ! printf '%s\n' "$config_content" > "$tmp_config"; then
        rm -f "$tmp_config"
        error "写入 Xray 配置文件失败！"
        return 1
    fi
    local test_log
    test_log=$(mktemp) || { rm -f "$tmp_config"; return 1; }
    if ! "$xray_binary_path" run -test -config "$tmp_config" >"$test_log" 2>&1; then
        error "Xray 配置校验失败，未替换现有配置。"
        sed -n '1,40p' "$test_log" >&2 || true
        rm -f "$tmp_config" "$test_log"
        return 1
    fi
    rm -f "$test_log"

    local service_user service_uid service_group service_property
    if ! service_property=$(systemctl show xray -p User 2>/dev/null) ||
       [[ "$service_property" != User=* || "$service_property" == *$'\n'* ]]; then
        rm -f "$tmp_config"
        error "无法读取 Xray 服务账户，未替换现有配置。"
        return 1
    fi
    service_user=${service_property#User=}
    [[ -n "$service_user" ]] || service_user=root
    if ! service_property=$(systemctl show xray -p Group 2>/dev/null) ||
       [[ "$service_property" != Group=* || "$service_property" == *$'\n'* ]]; then
        rm -f "$tmp_config"
        error "无法读取 Xray 服务组，未替换现有配置。"
        return 1
    fi
    service_group=${service_property#Group=}
    [[ -n "$service_group" ]] || service_group=$(id -g -n "$service_user" 2>/dev/null || true)
    if service_uid=$(id -u -- "$service_user" 2>/dev/null) && [[ "$service_uid" =~ ^[0-9]+$ && -n "$service_group" ]] && getent group "$service_group" >/dev/null; then
        if ! chown "root:$service_group" "$tmp_config" || ! chmod 640 "$tmp_config"; then
            rm -f "$tmp_config"
            error "设置 Xray 配置权限失败，未替换现有配置。"
            return 1
        fi
    else
        rm -f "$tmp_config"
        error "无法解析 Xray 服务账户的主组，未替换现有配置。"
        return 1
    fi

    # Require access via the configured user and primary group alone. setpriv
    # --init-groups can add the passwd primary group even if Group= overrides it.
    if [[ "$service_uid" != 0 ]] &&
       ! setpriv --reuid "$service_user" --regid "$service_group" --clear-groups --no-new-privs -- test -r "$tmp_config"; then
        rm -f -- "$tmp_config"
        error "Xray 服务用户及主组须能遍历配置目录并读取配置（不依赖附加组），未替换现有配置。"
        return 1
    fi

    # Each write owns its rollback material; never consume a previous .bak.
    if [[ -f "$xray_config_path" ]]; then
        config_backup=$(mktemp "${xray_config_path}.rollback.XXXXXX") || { rm -f "$tmp_config"; return 1; }
        if ! cp -a --remove-destination -- "$xray_config_path" "$config_backup" ||
           ! pending_backup_file=$(mktemp "${xray_config_path}.bak.XXXXXX") ||
           ! install -m 600 -- "$config_backup" "$pending_backup_file" ||
           ! mv -fT -- "$pending_backup_file" "${xray_config_path}.bak"; then
            rm -f -- "$tmp_config" "$config_backup" "${pending_backup_file:-}"
            config_backup="" pending_backup_file=""
            error "无法保存 Xray 配置备份，未替换配置。"
            return 1
        fi
        pending_backup_file=""
    fi
    # Arm recovery before the atomic rename so a signal immediately after mv
    # cannot leave a replaced configuration marked as untouched.
    config_written=true
    if ! mv -fT -- "$tmp_config" "$xray_config_path"; then
        if [[ ! -e "$tmp_config" ]]; then
            # The rename happened despite the failure status. The outer
            # transaction owns recovery, if present; no config restart yet.
            if [[ -z "$transaction_backup" ]]; then rollback_config_and_restart false || return 1; fi
            error "替换 Xray 配置返回错误，已进入恢复流程。"
            return 1
        fi
        config_written=false
        rm -f "$tmp_config"
        [[ -z "$config_backup" ]] || rm -f "$config_backup"
        config_backup=""
        error "替换 Xray 配置失败，现有配置未改变。"
        return 1
    fi
    pending_config_file=""
}

normalize_official_script() {
    # Only used after the pinned digest check. Never mask main's other failures.
    local script="$1" content needle replacement rest
    content=$(< "$script")
    content+=$'\n'
    needle=$'\n'"    [[ \"\$XRAY_RUNNING\" -eq '1' ]] && start_xray"$'\n'
    replacement=$'\n'"    if [[ \"\$XRAY_RUNNING\" -eq '1' ]]; then start_xray; fi"$'\n'
    [[ "$content" == *"$needle"* ]] || return 1
    rest=${content#*"${needle%$'\n'}"}
    [[ "$rest" != *"$needle"* ]] || return 1
    printf '%s\n' "${content/"$needle"/"$replacement"}" > "$script"
}

normalize_official_writes() {
    # The pinned upstream script does not enable errexit. Guard required writes
    # explicitly so a failed install(1) cannot be reported as successful.
    local script="$1" content needle rest
    # Literal upstream source snippets are deliberately not expanded here.
    # shellcheck disable=SC2016
    local -a writes=(
        '    install -m 755 "${TMP_DIRECTORY}/$NAME" "/usr/local/bin/$NAME"'
        '  install -d "$DAT_PATH"'
        '  install -m 644 "${dir_tmp}"/${file_dlc} "${DAT_PATH}"/${file_site}'
        '  install -m 644 "${dir_tmp}"/${file_ip} "${DAT_PATH}"/${file_ip}'
        '  install_file xray'
        '  install_xray'
        '    install -d "$JSON_PATH"'
        '    echo "{}" >"${JSON_PATH}/config.json"'
        "  mkdir -p '/etc/systemd/system/xray.service.d'"
        "  mkdir -p '/etc/systemd/system/xray@.service.d/'"
        '  cat >/etc/systemd/system/xray.service <<EOF'
        '  cat >/etc/systemd/system/xray@.service <<EOF'
        '  chmod 644 /etc/systemd/system/xray.service /etc/systemd/system/xray@.service'
        $'ExecStart=/usr/local/bin/xray run -config ${JSON_PATH}/config.json" > \\\n      \'/etc/systemd/system/xray.service.d/10-donot_touch_single_conf.conf\''
        $'ExecStart=/usr/local/bin/xray run -config ${JSON_PATH}/%i.json" > \\\n      \'/etc/systemd/system/xray@.service.d/10-donot_touch_single_conf.conf\''
        '  systemctl daemon-reload'
        '    systemctl enable xray'
    )
    content=$(< "$script")
    content+=$'\n'
    for needle in "${writes[@]}"; do
        needle=$'\n'"$needle"$'\n'
        [[ "$content" == *"$needle"* ]] || return 1
        rest=${content#*"${needle%$'\n'}"}
        [[ "$rest" != *"$needle"* ]] || return 1
        content=${content/"$needle"/"${needle%$'\n'} || exit 1"$'\n'}
    done
    printf '%s\n' "$content" > "$script"
}

execute_official_script() {
    local script_file
    script_file=$(mktemp) || return 1

    if ! curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        --connect-timeout 10 --max-time 120 "$xray_install_script_url" > "$script_file"; then
        error "下载 Xray 官方安装脚本失败或内容异常！请检查网络连接。"
        rm -f "$script_file"
        return 1
    fi
    if ! printf '%s  %s\n' "$xray_install_script_sha256" "$script_file" | sha256sum -c --status; then
        error "下载的 Xray 安装脚本校验失败，已拒绝执行。"
        rm -f "$script_file"
        return 1
    fi

    if ! normalize_official_script "$script_file" || ! normalize_official_writes "$script_file"; then
        error "官方脚本固定补丁未匹配，拒绝执行。"
        rm -f "$script_file"
        return 1
    fi
    local result=0
    JSON_PATH="${xray_config_path%/*}" JSONS_PATH='' DAT_PATH=/usr/local/share/xray \
        bash "$script_file" "$@" >/dev/null 2>&1 || result=$?
    rm -f "$script_file"
    return "$result"
}

run_core_install() {
    info "正在下载并安装 Xray 核心..."
    # --without-geodata: 官方 install 默认已含 geodata 下载，与下方
    # install-geodata 重复；统一由 install-geodata 负责，失败即终止。
    # 日志不在事务快照中，新装默认使用 journal，不改动自定义日志。
    if ! execute_official_script install --without-geodata --without-logfiles "$@"; then
        error "Xray 核心安装失败！"
        return 1
    fi

    info "正在更新 GeoIP 和 GeoSite 数据文件..."
    if ! execute_official_script "install-geodata"; then
        error "Geo-data 更新失败！"
        error "GeoIP/GeoSite 是安装和更新所需的数据文件，已终止流程。"
        return 1
    fi

    success "Xray 核心及数据文件已准备就绪。"
}

# --- 输入验证与交互函数 (优化) ---
is_valid_port() {
    local port="$1"
    # 拒绝前导 0：避免 bash 八进制解析与 jq --argjson 非法数字
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 ))
}

is_port_available() {
    local port="$1" tcp udp
    is_valid_port "$port" || return 1
    if ! command -v ss >/dev/null 2>&1 ||
       ! tcp=$(ss -tlpn 2>/dev/null) || ! udp=$(ss -ulpn 2>/dev/null); then
        error "无法检测端口占用，已停止操作；请检查 iproute2/ss。"
        return 2
    fi
    if grep -q ":$port " <<< "$tcp" || grep -q ":$port " <<< "$udp"; then
        warning "端口 $port 已被占用，建议选择其他端口"
        return 1
    fi
    return 0
}

validate_config_ports() {
    # Conservatively reserve managed ports across all addresses/transports;
    # expand user port ranges without allocating a potentially huge array.
    if ! jq -e '
        def owns: .tag == "xray-dual-vless" or .tag == "xray-dual-ss";
        def covers($p): if .port == null then false else (.port | tostring | split(",") | any(.[];
            split("-") | if length == 1 then (.[0] | tonumber) == $p
            elif length == 2 then (.[0] | tonumber) <= $p and (.[1] | tonumber) >= $p
            else error("invalid port range") end)) end;
        .inbounds as $all | all(range(0; $all|length); . as $i |
          if ($all[$i] | owns) then
            ($all[$i].port | tonumber) as $p |
            all(range(0; $all|length); . == $i or ($all[.] | covers($p) | not))
          else true end)' >/dev/null <<< "$1"; then
        error "托管端口与现有 inbound 冲突或端口配置无效，未修改配置。"
        return 1
    fi
}

check_config_port_for() {
    local port="$1" protocol="$2" current="$3" other="$4" tag existing candidate
    [[ -f "$xray_config_path" ]] || return 0
    case "$protocol" in vless) tag=xray-dual-vless ;; shadowsocks) tag=xray-dual-ss ;; *) return 1 ;; esac
    existing=$(load_config "$xray_config_path") || return 1
    candidate=$(jq -cs --arg tag "$tag" --argjson port "$port" '
        . as [$config, $old, $other] | $config
        | .inbounds |= (((. // []) | map(select(. != $old and . != $other))) + [{tag:$tag,port:$port}])
        ' <<< "$existing"$'\n'"${current:-null}"$'\n'"${other:-null}") || return 1
    validate_config_ports "$candidate"
}

# 端口可用，或与当前托管 inbound 端口相同（覆盖重装场景）
is_port_available_for() {
    local port="$1" protocol="$2" also_replaced="${3:-}" current other='' current_port other_port='' status=0
    is_valid_port "$port" || return 1
    current=$(get_managed_inbound "$protocol") || return 1
    if [[ -n "$also_replaced" ]]; then other=$(get_managed_inbound "$also_replaced") || return 1; fi
    check_config_port_for "$port" "$protocol" "$current" "$other" || return 1
    current_port=$(jq -r '.port // empty' <<< "$current") || return 1
    if [[ -n "$other" ]]; then other_port=$(jq -r '.port // empty' <<< "$other") || return 1; fi
    is_port_available "$port" || status=$?
    [[ "$status" != 2 ]] || return 2
    [[ "$port" == "$current_port" || "$port" == "$other_port" ]] && return 0
    return "$status"
}

is_valid_domain() {
    local domain="$1"
    [[ ${#domain} -le 253 ]] &&
    [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]
}

is_valid_uuid() {
    [[ "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[1-5][[:xdigit:]]{3}-[89abAB][[:xdigit:]]{3}-[[:xdigit:]]{12}$ ]]
}

validate_ss2022_password() {
    local password="$1"
    # aes-128-gcm requires 16 bytes, represented by 24 standard Base64 chars.
    [[ "$password" =~ ^[A-Za-z0-9+/]{22}==$ ]]
}

validate_distinct_ports() {
    if ! is_valid_port "$1" || ! is_valid_port "$2"; then error "端口无效。"; return 1; fi
    [[ "$1" != "$2" ]] || { error "VLESS 和 Shadowsocks 不能使用相同端口。"; return 1; }
}

prompt_for_vless_config() {
    local -n p_port="$1" p_uuid="$2" p_sni="$3"
    local default_port="${4:-443}" also_replaced="${5:-}"

    while true; do
        read -r -p " -> VLESS 端口 (默认: ${cyan}${default_port}${none}): " p_port || return 1
        [[ -z "$p_port" ]] && p_port="$default_port"
        if is_port_available_for "$p_port" vless "$also_replaced"; then break; else [[ $? == 2 ]] && return 1; fi
    done
    info "VLESS 端口将使用: ${cyan}${p_port}${none}"

    read -r -p " -> 请输入UUID (留空将自动生成): " p_uuid || return 1
    if [[ -z "$p_uuid" ]]; then
        p_uuid=$(< /proc/sys/kernel/random/uuid)
        info "已为您生成随机UUID: ${cyan}${p_uuid}${none}"
    elif ! is_valid_uuid "$p_uuid"; then
        error "UUID 格式无效，请重新运行安装并输入标准 UUID。"
        return 1
    fi

    info "SNI 填服务器可达的 TLS 1.3 域名，不含协议或路径；无需自有域名或证书。"
    while true; do
        read -r -p " -> Reality 目标域名/SNI (默认: ${cyan}www.sega.com${none}): " p_sni || return 1
        [[ -z "$p_sni" ]] && p_sni="www.sega.com"
        if is_valid_domain "$p_sni"; then break; else error "域名格式无效，请重新输入。"; fi
    done
    info "SNI 域名将使用: ${cyan}${p_sni}${none}"
}

prompt_for_ss_config() {
    local -n p_port="$1" p_pass="$2"
    local default_port="${3:-8388}" also_replaced="${4:-}"

    while true; do
        read -r -p " -> SS 端口 (默认: ${cyan}${default_port}${none}): " p_port || return 1
        [[ -z "$p_port" ]] && p_port="$default_port"
        if is_port_available_for "$p_port" shadowsocks "$also_replaced"; then break; else [[ $? == 2 ]] && return 1; fi
    done
    info "Shadowsocks 端口将使用: ${cyan}${p_port}${none}"

    info "加密方式: 2022-blake3-aes-128-gcm；密钥为 16 字节的标准 Base64（24 字符，以 == 结尾）。"
    read -r -p " -> SS 密钥 (留空随机生成): " p_pass || return 1
    if [[ -z "$p_pass" ]]; then
        p_pass=$(generate_ss_key) || return 1
        info "已生成 SS 密钥:"
        printf " %s\n" "$p_pass"
    elif ! validate_ss2022_password "$p_pass"; then
        error "SS-2022 密钥必须是 16 字节密钥对应的标准 Base64（24 个字符，通常以 == 结尾）。"
        return 1
    fi
}

on_exit() {
    local status="${1:-1}"
    trap - EXIT INT TERM
    if [[ "${recovery_pending:-false}" == false ]]; then
        if [[ -n "$transaction_backup" && "${transaction_ready:-false}" == true ]]; then
            rollback_transaction || true
        elif [[ -z "$transaction_backup" && "$config_written" == true ]]; then
            rollback_config_and_restart || true
        elif [[ -n "$transaction_backup" ]]; then
            # An interrupted snapshot has not touched the live installation.
            rm -rf -- "$transaction_backup" || true
        fi
        if [[ "$config_written" == false && -n "$config_backup" ]]; then rm -f -- "$config_backup" || true; fi
    fi
    [[ -z "${pending_config_file:-}" ]] || rm -f -- "$pending_config_file" || true
    [[ -z "${pending_backup_file:-}" ]] || rm -f -- "$pending_backup_file" || true
    if [[ "$status" == 0 && "${recovery_pending:-false}" == true ]]; then exit 1; fi
    return "$status"
}

restore_file() {
    local source="$1" target="$2" temporary
    temporary=$(mktemp "${target}.restore.XXXXXX") || return 1
    if ! cp -a --remove-destination -- "$source" "$temporary" || ! mv -fT -- "$temporary" "$target"; then
        rm -f "$temporary"
        return 1
    fi
}

managed_processes() {
    local candidates status=0 pid executable
    command -v pgrep >/dev/null 2>&1 || return 1
    candidates=$(pgrep -x xray) || status=$?
    [[ "$status" == 0 || "$status" == 1 ]] || return 1
    for pid in $candidates; do
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
        if ! executable=$(readlink "/proc/$pid/exe"); then
            [[ ! -d /proc/$pid ]] && continue
            return 1
        fi
        if [[ "$executable" == "$xray_binary_path" || "$executable" == "$xray_binary_path (deleted)" ]]; then
            printf '%s\n' "$pid"
        fi
    done
}

stop_residual_xray() {
    local pids pid executable attempt
    pids=$(managed_processes) || { error "无法检查残留 Xray 进程，已停止清理。"; return 1; }
    for pid in $pids; do
        executable=$(readlink "/proc/$pid/exe") || { [[ ! -d /proc/$pid ]] && continue; return 1; }
        [[ "$executable" == "$xray_binary_path" || "$executable" == "$xray_binary_path (deleted)" ]] || continue
        kill -TERM "$pid" || return 1
    done
    for attempt in 1 2 3 4 5; do
        pids=$(managed_processes) || return 1
        [[ -z "$pids" ]] && return 0
        sleep 1
    done
    error "残留 Xray 进程未退出，保留文件。"
    return 1
}

read_enablement() {
    local state status=0
    state=$(systemctl is-enabled xray 2>/dev/null) || status=$?
    case "$state:$status" in
        enabled:0|enabled-runtime:0|static:0|indirect:0|linked:1|linked-runtime:1|disabled:1|masked:1|masked-runtime:1|not-found:4)
            printf '%s\n' "$state" ;;
        *) return 1 ;;
    esac
}

validate_install_paths() {
    local path
    for path in "${xray_config_path%/*}" /usr/local/share/xray; do
        if [[ -L "$path" || ( -e "$path" && ! -d "$path" ) ]]; then
            error "安装目录不是普通目录，未调用安装器: $path"
            return 1
        fi
    done
    for path in "$xray_binary_path" /usr/local/share/xray/geoip.dat /usr/local/share/xray/geosite.dat; do
        if [[ -L "$path" || ( -e "$path" && ! -f "$path" ) ]]; then
            error "安装写入目标不是普通文件，未调用安装器: $path"
            return 1
        fi
    done
}

service_account() {
    local user group
    user=$(systemctl show xray -p User 2>/dev/null) || return 1
    group=$(systemctl show xray -p Group 2>/dev/null) || return 1
    [[ "$user" = User=* && "$group" = Group=* && "$user$group" != *$'\n'* ]] || return 1
    user=${user#User=}; group=${group#Group=}
    user=${user:-root}; group=${group:-$(id -gn "$user")}
    id "$user" >/dev/null 2>&1 && getent group "$group" >/dev/null 2>&1 || return 1
    printf '%s:%s\n' "$user" "$group"
}

repair_log_paths() {
    if ! command -v python3 >/dev/null 2>&1; then
        error "核心缺失，需 Python 3 校验保留的配置；请安装 python3 后重试。"
        return 1
    fi
    # Preserve duplicate keys and reject jq's nonstandard numeric literals.
    if ! python3 -I - "$1" 2>/dev/null <<'PY'
import json
import sys

class Object(list):
    pass

def invalid_constant(value):
    raise ValueError(value)

with open(sys.argv[1], encoding="utf-8") as source:
    config = json.load(source, object_pairs_hook=Object, parse_constant=invalid_constant)
if not isinstance(config, Object):
    raise ValueError("expected one config object")
for key, log in config:
    if key.casefold() != "log" or log is None:
        continue
    if not isinstance(log, Object):
        raise ValueError("invalid log settings")
    for name, path in log:
        if name.casefold() not in ("access", "error") or path in (None, "", "none"):
            continue
        if not isinstance(path, str) or "\0" in path:
            raise ValueError("invalid log path")
        print(json.dumps(path))
PY
    then
        error "核心缺失，无法核对日志设置。请先将现有配置修正为单个有效 JSON 对象后重试。"
        return 1
    fi
}

validate_retained_file_logs() {
    local paths entry path account workdir='' has_log
    load_config "$1" >/dev/null || return 1
    if [[ ! -f "$xray_binary_path" ]]; then
        paths=$(repair_log_paths "$1") || return 1
    else
        has_log=$(jq -n --stream 'any(inputs; (.[0][0] // "" | ascii_downcase) == "log")' "$1") || return 1
        [[ "$has_log" == true ]] || return 0
        # Dump original bytes to retain Xray's duplicate-key semantics; it opens no logs.
        if ! paths=$(env -u xray.location.confdir -u XRAY_LOCATION_CONFDIR -u xray.json.strict -u XRAY_JSON_STRICT \
            "$xray_binary_path" run -dump -config "$1" 2>/dev/null | jq -cs '
            if length != 1 or (.[0] | type) != "object" then error("expected one config object") else .[0] end
            | (.log // {})
            | if ((.logLevel // "") | ascii_downcase) == "none" then empty else (.access, .error) end
            | select(. != null and . != "" and . != "none")
            | if type != "string" or index("\u0000") != null then error("invalid log path") else . end
            ' 2>/dev/null); then
            error "无法读取现有 Xray 配置中的日志设置，未继续操作。"
            return 1
        fi
    fi
    [[ -n "$paths" ]] || return 0
    account=$(service_account) || { error "无法确定 Xray 服务用户及主组，未继续操作。"; return 1; }
    while IFS= read -r entry; do
        IFS= read -r -d '' path < <(jq -j '., "\u0000"' <<< "$entry") || return 1
        if [[ "$path" != /* && -z "$workdir" ]]; then
            if ! workdir=$(systemctl show xray -p WorkingDirectory 2>/dev/null) ||
               [[ "$workdir" != WorkingDirectory=* || "$workdir" == *$'\n'* ]]; then
                error "无法读取 Xray 服务工作目录，未继续操作。"
                return 1
            fi
            workdir=${workdir#WorkingDirectory=}; workdir=${workdir:-/}
            [[ "$workdir" != '~' ]] || workdir=$(getent passwd "${account%:*}" | cut -d: -f6)
            if [[ "$workdir" != /* ]]; then error "无法确定 Xray 服务工作目录，未继续操作。"; return 1; fi
        fi
        # Check ordinary files or a creatable name as the service user/group.
        # Do not open or create logs, or try to emulate a custom unit sandbox.
        # shellcheck disable=SC2016 # The child shell expands its own arguments.
        if ! setpriv --reuid "${account%:*}" --regid "${account#*:}" --clear-groups --no-new-privs -- bash -c '
            path=$1
            [[ "$path" == /* ]] || path=${2%/}/$path
            if [[ -e "$path" || -L "$path" ]]; then
                [[ -w "$path" && ( -f "$path" || "$path" -ef /dev/null ) ]]
            else
                dir=${path%/*}; dir=${dir:-/}
                [[ "$path" != */ && -d "$dir" && -w "$dir" && -x "$dir" ]]
            fi
            ' bash "$path" "$workdir"; then
            error "Xray 日志目标不可写：$path。请修复日志目录或服务用户权限后重试；未继续操作。"
            return 1
        fi
    done <<< "$paths"
}

begin_transaction() {
    if [[ -n "$transaction_backup" || "$config_written" == true ]]; then
        error "上次恢复未完成，请先处理保留材料: ${transaction_backup:-${config_backup:-$xray_config_path}}"
        return 1
    fi
    validate_install_paths || return 1
    local path index=0
    if [[ ! -f /etc/systemd/system/xray.service ]]; then
        for path in "$xray_binary_path" "$xray_config_path" /etc/systemd/system/xray.service \
            /etc/systemd/system/xray@.service /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d \
            /lib/systemd/system/xray.service /usr/lib/systemd/system/xray.service; do
            if [[ -e "$path" || -L "$path" ]]; then
                error "主服务单元缺失但存在安装残留；请先恢复主单元或卸载，未调用安装器。"
                return 1
            fi
        done
    fi
    # Reinstall also retains the old config until core installation succeeds.
    if [[ -e "$xray_config_path" || -L "$xray_config_path" ]]; then
        validate_retained_file_logs "$xray_config_path" || return 1
    fi
    transaction_paths=("$xray_binary_path" /usr/local/share/xray/geoip.dat /usr/local/share/xray/geosite.dat
        "$xray_config_path" "${xray_config_path}.bak" /root/xray_subscription_info.txt
        /etc/systemd/system/xray.service /etc/systemd/system/xray@.service
        /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d)
    transaction_ready=false
    transaction_was_active=false
    transaction_enablement=""
    local active_state
    if [[ -f /etc/systemd/system/xray.service ]]; then
        active_state=$(systemctl show xray -p ActiveState 2>/dev/null) || {
            error "无法读取服务运行状态，未开始安装或更新。"; return 1;
        }
        case "$active_state" in
            ActiveState=active|ActiveState=reloading) transaction_was_active=true ;;
            ActiveState=inactive|ActiveState=failed) ;;
            *) error "服务状态未知或正在切换，请稍后重试。"; return 1 ;;
        esac
    fi
    # Only an existing main unit has enablement that must be snapshotted.
    transaction_enablement=not-found
    if [[ -f /etc/systemd/system/xray.service ]]; then
        transaction_enablement=$(read_enablement) || {
            error "无法读取服务启用状态，未开始安装或更新。"; return 1;
        }
    fi
    case "$transaction_enablement" in
        enabled|enabled-runtime|disabled|static|indirect|linked|linked-runtime|masked|masked-runtime) ;;
        not-found|"")
            if [[ -f /etc/systemd/system/xray.service ]]; then
                error "无法读取现有服务的启用状态，未开始安装或更新。"
                return 1
            fi ;;
        *) error "无法读取服务启用状态，未开始安装或更新。"; return 1 ;;
    esac
    transaction_backup=$(mktemp -d /var/tmp/xray-transaction.XXXXXX) || return 1
    for path in "${transaction_paths[@]}"; do
        if [[ -e "$path" || -L "$path" ]]; then
            if ! cp -a "$path" "$transaction_backup/$index"; then
                rm -rf "$transaction_backup"
                transaction_backup=""
                return 1
            fi
        fi
        index=$((index + 1))
    done
    transaction_ready=true
}

restore_enablement() {
    # Fresh installs retain the official installer's enablement policy.
    [[ -n "$transaction_backup" ]] || return 0
    [[ -e "$transaction_backup/6" || -L "$transaction_backup/6" ]] || return 0
    local current
    current=$(read_enablement) || return 1
    [[ "$current" == "$transaction_enablement" ]] && return 0
    case "$transaction_enablement" in
        enabled)
            systemctl enable xray || return 1 ;;
        enabled-runtime)
            systemctl disable xray && systemctl enable --runtime xray || return 1 ;;
        disabled|static|indirect)
            systemctl disable xray || return 1 ;;
        *) error "服务启用状态无法自动恢复: $transaction_enablement"; return 1 ;;
    esac
    current=$(read_enablement) || return 1
    [[ "$current" == "$transaction_enablement" ]]
}

commit_transaction() {
    local snapshot="$transaction_backup" config_snapshot="$config_backup"
    # Activation is committed before discarding recovery files. An interrupt
    # during cleanup must not roll back from a partially deleted snapshot.
    transaction_ready=false config_written=false transaction_backup="" config_backup="" recovery_pending=false
    [[ -z "$config_snapshot" ]] || rm -f -- "$config_snapshot" || warning "配置快照清理失败，请手动清理: $config_snapshot"
    [[ -z "$snapshot" ]] || rm -rf -- "$snapshot" || warning "事务快照清理失败，请手动清理: $snapshot"
}

rollback_transaction() {
    [[ -n "$transaction_backup" ]] || return 1
    recovery_pending=true
    local restored=true path index=0
    # Stop first: retain every file if stopping or inspection fails.
    if [[ -f /etc/systemd/system/xray.service ]]; then
        systemctl stop xray || restored=false
        if systemctl is-active --quiet xray; then restored=false; fi
        if [[ ! -e "$transaction_backup/6" ]]; then
            systemctl disable xray || restored=false
        fi
    fi
    stop_residual_xray || restored=false
    if "$restored"; then
        for path in "${transaction_paths[@]}"; do
            if [[ -L "$transaction_backup/$index" ]]; then
                restore_file "$transaction_backup/$index" "$path" || restored=false
            elif [[ -d "$transaction_backup/$index" ]]; then
                if ! diff -qr "$transaction_backup/$index" "$path" >/dev/null 2>&1; then
                    rm -rf "$path" && cp -a "$transaction_backup/$index" "$path" || restored=false
                fi
            elif [[ -e "$transaction_backup/$index" ]]; then
                restore_file "$transaction_backup/$index" "$path" || restored=false
            else
                rm -rf "$path" || restored=false
            fi
            index=$((index + 1))
        done
        systemctl daemon-reload || restored=false
        if [[ -e "$transaction_backup/6" ]]; then
            restore_enablement || restored=false
        fi
        if "$restored" && "$transaction_was_active"; then restart_xray || restored=false; fi
    fi
    if "$restored"; then
        commit_transaction || return 1
        error "操作失败，已恢复核心、数据、配置和原服务状态。"
    else
        error "恢复未完成，禁止再次覆盖；恢复材料保留在: $transaction_backup"
    fi
    return 1
}

# --- 菜单功能函数 ---
draw_divider() {
    printf '%s\n' "────────────────────────────────────"
}

draw_menu_header() {
    if [[ -n "$cyan" ]]; then clear 2>/dev/null || true; fi
    printf '%b\n' "${cyan} Xray Reality + SS-2022 管理脚本${none}"
    printf '%b\n' "${yellow} Version: ${SCRIPT_VERSION}${none}"
    draw_divider
    check_xray_status
    printf '%b\n' "${xray_status_info}"
    draw_divider
}

press_any_key_to_continue() {
    echo ""
    read -n 1 -s -r -p " 按任意键返回主菜单..." || return 1
}

install_menu() {
    validate_install_paths || return 1
    local vless_exists="" ss_exists=""
    if [[ -f "$xray_config_path" ]]; then
        vless_exists=$(get_managed_inbound vless) || return 1
        ss_exists=$(get_managed_inbound shadowsocks) || return 1
    fi

    draw_menu_header
    if [[ -n "$vless_exists" && -n "$ss_exists" ]]; then
        success "您已安装 VLESS-Reality + Shadowsocks-2022 双协议。"
        info '如需修改，请使用主菜单的“修改配置”选项。\n如需重装，请先“卸载”后，再重新“安装”。'
        return
    elif [[ -n "$vless_exists" && -z "$ss_exists" ]]; then
        info "检测到您已安装 VLESS-Reality"
        printf '%b\n' "${cyan} 请选择下一步操作${none}"
        draw_divider
        printf "  ${green}%-2s${none} %s\n" "1." "添加 SS-2022 (保留 VLESS)"
        printf "  ${red}%-2s${none} %s\n" "2." "覆盖重装 VLESS-Reality"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "0." "返回主菜单"
        draw_divider
        read -r -p " 请输入选项 [0-2]: " choice || return 1
        case "$choice" in 1) add_ss_to_vless ;; 2) install_vless_only ;; 0) return ;; *) error "无效选项。" ;; esac
    elif [[ -z "$vless_exists" && -n "$ss_exists" ]]; then
        info "检测到您已安装 Shadowsocks-2022"
        printf '%b\n' "${cyan} 请选择下一步操作${none}"
        draw_divider
        printf "  ${green}%-2s${none} %s\n" "1." "添加 VLESS-Reality (保留 SS)"
        printf "  ${red}%-2s${none} %s\n" "2." "覆盖重装 Shadowsocks-2022"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "0." "返回主菜单"
        draw_divider
        read -r -p " 请输入选项 [0-2]: " choice || return 1
        case "$choice" in 1) add_vless_to_ss ;; 2) install_ss_only ;; 0) return ;; *) error "无效选项。" ;; esac
    else
        clean_install_menu
    fi
}

clean_install_menu() {
    draw_menu_header
    printf '%b\n' "${cyan} 请选择要安装的协议类型${none}"
    info "Reality 提供 TLS 伪装，SS-2022 使用预共享密钥；客户端须支持所选协议，双协议用独立端口分别连接。"
    draw_divider
    printf "  ${green}%-2s${none} %s\n" "1." "仅 VLESS-Reality"
    printf "  ${cyan}%-2s${none} %s\n" "2." "仅 Shadowsocks-2022"
    printf "  ${yellow}%-2s${none} %s\n" "3." "VLESS-Reality + SS-2022 双协议"
    draw_divider
    printf "  ${magenta}%-2s${none} %s\n" "0." "返回主菜单"
    draw_divider
    read -r -p " 请输入选项 [0-3]: " choice || return 1
    case "$choice" in 1) install_vless_only ;; 2) install_ss_only ;; 3) install_dual ;; 0) return ;; *) error "无效选项。" ;; esac
}

default_ss_port_for() {
    local vless_port="$1"
    case "$vless_port" in
        443|65535) printf '8388\n' ;;
        *) printf '%s\n' "$((vless_port + 1))" ;;
    esac
}

add_ss_to_vless() {
    info "开始追加安装 Shadowsocks-2022..."
    if [[ -z "$(get_public_ip)" ]]; then
        error "无法获取公网 IP 地址，操作中止。请检查您的网络连接。"
        return 1
    fi
    local vless_inbound vless_port default_ss_port ss_port ss_password ss_inbound
    vless_inbound=$(get_managed_inbound vless) || return 1
    vless_port=$(jq -r '.port' <<< "$vless_inbound") || return 1
    is_valid_port "$vless_port" || { error "现有 VLESS 端口无效。"; return 1; }
    default_ss_port=$(default_ss_port_for "$vless_port")

    prompt_for_ss_config ss_port ss_password "$default_ss_port" || return 1
    validate_distinct_ports "$vless_port" "$ss_port" || return 1

    ss_inbound=$(build_ss_inbound "$ss_port" "$ss_password") || return 1
    write_config "[$vless_inbound, $ss_inbound]" || return 1

    apply_config_and_restart || return 1

    success "追加安装成功！"
    view_all_info
}

add_vless_to_ss() {
    info "开始追加安装 VLESS-Reality..."
    if [[ -z "$(get_public_ip)" ]]; then
        error "无法获取公网 IP 地址，操作中止。请检查您的网络连接。"
        return 1
    fi
    local ss_inbound ss_port default_vless_port vless_port vless_uuid vless_domain private_key public_key vless_inbound
    ss_inbound=$(get_managed_inbound shadowsocks) || return 1
    ss_port=$(jq -r '.port' <<<"$ss_inbound") || return 1
    is_valid_port "$ss_port" || { error "现有 SS 端口无效。"; return 1; }
    default_vless_port=$([[ "$ss_port" == "8388" || "$ss_port" -le 1 ]] && echo "443" || echo "$((ss_port - 1))")

    prompt_for_vless_config vless_port vless_uuid vless_domain "$default_vless_port" || return 1
    validate_distinct_ports "$vless_port" "$ss_port" || return 1

    info "正在生成 Reality 密钥对..."
    if ! generate_reality_keys; then
        error "生成 Reality 密钥对失败！请检查 Xray 核心是否正常，或尝试卸载后重装。"
        return 1
    fi
    private_key="$reality_private_key"
    public_key="$reality_public_key"
    vless_inbound=$(build_vless_inbound "$vless_port" "$vless_uuid" "$vless_domain" "$private_key" "$public_key") || return 1
    write_config "[$vless_inbound, $ss_inbound]" || return 1

    apply_config_and_restart || return 1

    success "追加安装成功！"
    view_all_info
}

install_vless_only() {
    info "开始配置 VLESS-Reality..."
    local port uuid domain default_port
    default_port=$(get_managed_inbound vless 2>/dev/null | jq -r '.port // empty' 2>/dev/null) || return 1
    [[ -n "$default_port" ]] || default_port=443
    prompt_for_vless_config port uuid domain "$default_port" || return 1
    run_install_vless "$port" "$uuid" "$domain"
}

install_ss_only() {
    info "开始配置 Shadowsocks-2022..."
    local port password default_port
    default_port=$(get_managed_inbound shadowsocks 2>/dev/null | jq -r '.port // empty' 2>/dev/null) || return 1
    [[ -n "$default_port" ]] || default_port=8388
    prompt_for_ss_config port password "$default_port" || return 1
    run_install_ss "$port" "$password"
}

install_dual() {
    info "开始配置双协议 (VLESS-Reality + Shadowsocks-2022)..."
    local vless_port vless_uuid vless_domain ss_port ss_password
    prompt_for_vless_config vless_port vless_uuid vless_domain 443 shadowsocks || return 1

    local default_ss_port
    default_ss_port=$(default_ss_port_for "$vless_port")

    prompt_for_ss_config ss_port ss_password "$default_ss_port" vless || return 1

    validate_distinct_ports "$vless_port" "$ss_port" || return 1

    run_install_dual "$vless_port" "$vless_uuid" "$vless_domain" "$ss_port" "$ss_password"
}

installed_core_version() {
    local output version
    [[ -f "$xray_binary_path" && -x "$xray_binary_path" && ! -L "$xray_binary_path" ]] || return 1
    output=$("$xray_binary_path" version 2>/dev/null) || return 1
    version=$(awk 'NR == 1 && $1 == "Xray" {print $2; exit}' <<< "$output") || return 1
    normalize_version "$version"
}

update_xray() {
    validate_install_paths || return 1
    [[ -f "$xray_binary_path" && -f /etc/systemd/system/xray.service ]] || {
        error "Xray 核心或主服务单元缺失，拒绝更新。"; return 1;
    }
    info "正在检查最新版本..."
    local current_version latest_version installed_version ordered_versions config
    config=$(load_config "$xray_config_path") || return 1
    validate_config_ports "$config" || return 1
    current_version=$(installed_core_version) || {
        error "获取当前版本号失败。"; return 1;
    }
    latest_version=$(curl --fail --silent --show-error --location --connect-timeout 10 --max-time 30 \
        https://api.github.com/repos/XTLS/Xray-core/releases/latest | jq -er '.tag_name // empty') || {
        error "获取最新版本号失败。"; return 1;
    }
    latest_version=$(normalize_version "$latest_version" || true)
    [[ -n "$current_version" && -n "$latest_version" ]] || { error "获取版本号失败。"; return 1; }
    info "当前版本: ${cyan}${current_version}${none}，最新版本: ${cyan}${latest_version}${none}"
    if [[ "$current_version" == "$latest_version" ]]; then success "您的 Xray 已是最新版本。"; return 0; fi
    # Match the pinned installer's ordering before using its explicit version path.
    ordered_versions=$(LC_ALL=C sort -V <<< "$current_version"$'\n'"$latest_version") || return 1
    if [[ "${ordered_versions%%$'\n'*}" != "$current_version" ]]; then
        info "当前核心版本高于最新稳定版，不降级。"
        return 0
    fi
    begin_transaction || return 1
    local failed=false
    run_core_install --no-update-service --version "v$latest_version" || failed=true
    if [[ "$failed" == false ]] &&
       { ! installed_version=$(installed_core_version) || [[ "$installed_version" != "$latest_version" ]]; }; then
        error "安装后的核心版本不符（预期 $latest_version，实际 ${installed_version:-未知}），正在回滚。"
        failed=true
    fi
    if [[ "$failed" == false ]] &&
       { [[ ! -f "$xray_config_path" ]] || ! "$xray_binary_path" run -test -config "$xray_config_path"; }; then
        error "新核心无法加载现有配置，正在回滚。"
        failed=true
    fi
    if [[ "$failed" == false ]]; then
        if "$transaction_was_active"; then restart_xray || failed=true
        else
            systemctl stop xray && stop_residual_xray || failed=true
            if systemctl is-active --quiet xray; then failed=true; fi
        fi
    fi
    if [[ "$failed" == false ]]; then restore_enablement || failed=true; fi
    if "$failed"; then rollback_transaction; return 1; fi
    commit_transaction || return 1
    success "Xray 更新成功，已保持更新前的运行/停止状态。"
}

uninstall_xray() {
    local subscription_file=/root/xray_subscription_info.txt cache_file="${xray_config_path%/*}/.public-ip"
    local residual path confirm
    if [[ -L "${xray_config_path%/*}" ]]; then error "配置目录为符号链接，请先处理该链接。"; return 1; fi
    residual=$(managed_processes) || { error "无法检查残留 Xray 进程，拒绝卸载。"; return 1; }
    if [[ -z "$residual" && ! -f "$cache_file" && ! -L "$cache_file" ]]; then
        for path in "$xray_binary_path" "$xray_config_path" "${xray_config_path}.bak" "${xray_config_path}".tmp.* \
            "$subscription_file" /usr/local/share/xray/geoip.dat /usr/local/share/xray/geosite.dat /var/log/xray /etc/systemd/system/xray.service \
            /etc/systemd/system/xray@.service /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; do
            if [[ -e "$path" || -L "$path" ]]; then residual=true; break; fi
        done
    else
        residual=true
    fi
    if [[ -z "$residual" ]]; then
        info "Xray 未安装，无需卸载。"
        return 0
    fi
    warning "将卸载整个 Xray（所有协议），清除全部配置、备份、订阅及日志，含自定义内容。"
    read -r -p "${yellow}确认卸载？[y/N，回车取消]: ${none}" confirm || return 1
    if [[ ! "$confirm" =~ ^[yY]$ ]]; then
        info "操作已取消。"
        return
    fi
    info "正在卸载 Xray..."
    if [[ -f /etc/systemd/system/xray.service ]]; then
        systemctl stop xray || return 1
        systemctl disable xray || return 1
    fi
    stop_residual_xray || return 1
    # The official remover refuses config-only state; handle local residue too.
    if [[ -f "$xray_binary_path" && -d "$(dirname "$xray_config_path")" &&
          -f /etc/systemd/system/xray.service && -f /etc/systemd/system/xray@.service &&
          -d /etc/systemd/system/xray.service.d && -d /etc/systemd/system/xray@.service.d ]]; then
        execute_official_script remove --purge || { error "Xray 卸载失败！"; return 1; }
    fi
    if [[ -f "$cache_file" || -L "$cache_file" ]]; then
        rm -f -- "$cache_file" || { error "无法清理公网 IP 缓存。"; return 1; }
    fi
    # --purge removes files managed by the official installer. Remove this
    # script's configuration, backup, subscription and temporary leftovers too.
    if ! rm -rf -- \
        "$xray_config_path" "${xray_config_path}.bak" \
        "${xray_config_path}".tmp.* \
        "$subscription_file" "$xray_binary_path" /usr/local/share/xray /var/log/xray \
        /etc/systemd/system/xray.service /etc/systemd/system/xray@.service \
        /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; then
        error "Xray 卸载清理未完成，请检查残留配置、备份和订阅文件。"
        return 1
    fi
    systemctl daemon-reload || return 1
    rmdir -- "${xray_config_path%/*}" 2>/dev/null || true
    success "Xray 已成功卸载，相关配置、备份、日志和临时文件已清理。"
}

modify_config_menu() {
    if [[ ! -f "$xray_config_path" ]]; then error "错误: Xray 未安装。" && return; fi

    local vless_exists="" ss_exists=""
    vless_exists=$(get_managed_inbound vless) || return 1
    ss_exists=$(get_managed_inbound shadowsocks) || return 1

    if [[ -n "$vless_exists" && -n "$ss_exists" ]]; then
        draw_menu_header
        printf '%b\n' "${cyan} 请选择要修改的协议配置${none}"
        draw_divider
        printf "  ${green}%-2s${none} %s\n" "1." "VLESS-Reality"
        printf "  ${cyan}%-2s${none} %s\n" "2." "Shadowsocks-2022"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "0." "返回主菜单"
        draw_divider
        read -r -p " 请输入选项 [0-2]: " choice || return 1
        case "$choice" in 1) modify_vless_config ;; 2) modify_ss_config ;; 0) return ;; *) error "无效选项。" ;; esac
    elif [[ -n "$vless_exists" ]]; then
        draw_menu_header
        printf '%b\n' "${cyan} 请选择要修改的操作${none}"
        draw_divider
        printf "  ${green}%-2s${none} %s\n" "1." "修改 VLESS-Reality"
        printf "  ${cyan}%-2s${none} %s\n" "2." "添加 Shadowsocks-2022"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "0." "返回主菜单"
        draw_divider
        read -r -p " 请输入选项 [0-2]: " choice || return 1
        case "$choice" in
            1) modify_vless_config ;;
            2) add_ss_to_vless ;;
            0) return ;;
            *) error "无效选项。" ;;
        esac
    elif [[ -n "$ss_exists" ]]; then
        draw_menu_header
        printf '%b\n' "${cyan} 请选择要修改的操作${none}"
        draw_divider
        printf "  ${cyan}%-2s${none} %s\n" "1." "修改 Shadowsocks-2022"
        printf "  ${green}%-2s${none} %s\n" "2." "添加 VLESS-Reality"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "0." "返回主菜单"
        draw_divider
        read -r -p " 请输入选项 [0-2]: " choice || return 1
        case "$choice" in
            1) modify_ss_config ;;
            2) add_vless_to_ss ;;
            0) return ;;
            *) error "无效选项。" ;;
        esac
    else
        error "未找到可修改的协议配置。"
    fi
}

modify_vless_config() {
    info "开始修改 VLESS-Reality 配置..."
    local vless_inbound current_port current_uuid current_domain port uuid domain new_vless_inbound ss_inbound new_inbounds
    vless_inbound=$(get_managed_inbound vless) || return 1
    current_port=$(jq -r '.port' <<<"$vless_inbound") || return 1
    current_uuid=$(jq -r '(.settings.clients // .settings.users)[0].id' <<<"$vless_inbound") || return 1
    current_domain=$(jq -r '.streamSettings.realitySettings.serverNames[0]' <<<"$vless_inbound") || return 1
    get_reality_public_key "$vless_inbound" >/dev/null || return 1

    while true; do
        read -r -p " -> 端口 [当前 ${cyan}${current_port}${none}，留空不改]: " port || return 1
        [[ -z "$port" ]] && port=$current_port
        if is_port_available_for "$port" vless; then break; else [[ $? == 2 ]] && return 1; fi
    done

    printf " 当前 UUID: %s\n" "$current_uuid"
    read -r -p " -> 新 UUID (留空不改): " uuid || return 1
    [[ -z "$uuid" ]] && uuid=$current_uuid
    is_valid_uuid "$uuid" || { error "UUID 格式无效。"; return 1; }

    printf " 当前 Reality 目标域名/SNI: %s\n" "$current_domain"
    info "SNI 填服务器可达的 TLS 1.3 域名，不含协议或路径；无需自有域名或证书。"
    while true; do
        read -r -p " -> 新目标域名/SNI (留空不改): " domain || return 1
        [[ -z "$domain" ]] && domain=$current_domain
        if is_valid_domain "$domain"; then break; else error "域名格式无效，请重新输入。"; fi
    done

    ss_inbound=$(get_managed_inbound shadowsocks) || return 1
    [[ -z "$ss_inbound" ]] || validate_distinct_ports "$port" "$(jq -r '.port' <<<"$ss_inbound")" || return 1
    # Update only prompted values; preserve extra users, transport options,
    # REALITY short IDs and an unchanged custom target.
    new_vless_inbound=$(jq -c --argjson port "$port" --arg uuid "$uuid" --arg domain "$domain" --arg current_domain "$current_domain" '
        .port = $port
        | .settings.users = (.settings.clients // .settings.users)
        | del(.settings.clients)
        | .settings.users[0].id = $uuid
        | if $domain != $current_domain then
            .streamSettings.realitySettings.serverNames[0] = $domain
            | .streamSettings.realitySettings.target = ($domain + ":443")
            | del(.streamSettings.realitySettings.dest)
          else . end' <<< "$vless_inbound") || return 1
    new_inbounds="[$new_vless_inbound]"
    [[ -n "$ss_inbound" ]] && new_inbounds="[$new_vless_inbound, $ss_inbound]"

    write_config "$new_inbounds" || return 1
    apply_config_and_restart || return 1

    success "配置修改成功！"
    view_all_info
}

modify_ss_config() {
    info "开始修改 Shadowsocks-2022 配置..."
    local ss_inbound current_port current_password port password new_ss_inbound vless_inbound new_inbounds
    ss_inbound=$(get_managed_inbound shadowsocks) || return 1
    current_port=$(jq -r '.port' <<<"$ss_inbound") || return 1
    current_password=$(jq -r '.settings.password' <<<"$ss_inbound") || return 1

    while true; do
        read -r -p " -> 端口 [当前 ${cyan}${current_port}${none}，留空不改]: " port || return 1
        [[ -z "$port" ]] && port=$current_port
        if is_port_available_for "$port" shadowsocks; then break; else [[ $? == 2 ]] && return 1; fi
    done

    printf " 当前密钥:\n %s\n" "$current_password"
    info "加密方式: 2022-blake3-aes-128-gcm；密钥为 16 字节的标准 Base64（24 字符，以 == 结尾）。"
    read -r -p " -> 新密钥 (留空不改): " password || return 1
    [[ -z "$password" ]] && password=$current_password
    if ! validate_ss2022_password "$password"; then
        error "SS-2022 密钥必须是 16 字节密钥对应的标准 Base64（24 个字符，通常以 == 结尾）。"
        return 1
    fi

    vless_inbound=$(get_managed_inbound vless) || return 1
    [[ -z "$vless_inbound" ]] || validate_distinct_ports "$(jq -r '.port' <<<"$vless_inbound")" "$port" || return 1
    new_ss_inbound=$(jq -c --argjson port "$port" --arg password "$password" '
        .port = $port | .settings.password = $password' <<< "$ss_inbound") || return 1
    new_inbounds="[$new_ss_inbound]"
    [[ -n "$vless_inbound" ]] && new_inbounds="[$vless_inbound, $new_ss_inbound]"

    write_config "$new_inbounds" || return 1
    apply_config_and_restart || return 1

    success "配置修改成功！"
    view_all_info
}

restart_xray() {
    if [[ ! -f "$xray_binary_path" ]]; then error "错误: Xray 未安装。" && return 1; fi

    info "正在重启 Xray 服务..."
    if ! systemctl restart xray; then
        error "尝试重启 Xray 服务失败！"
        # 新增：显示详细错误信息
        printf '%b\n' "\n${yellow}错误详情:${none}"
        systemctl status xray --no-pager -l | tail -5 || true
        return 1
    fi

    local attempt pid first_pid="" executable
    # Observe the same real core process over a bounded interval, not just active.
    for ((attempt=0; attempt<5; attempt++)); do
        sleep 1
        systemctl is-active --quiet xray || return 1
        pid=$(systemctl show xray -p MainPID) || return 1
        [[ "$pid" =~ ^MainPID=([1-9][0-9]*)$ ]] || { error "服务没有有效 MainPID。"; return 1; }
        pid=${BASH_REMATCH[1]}
        executable=$(readlink "/proc/$pid/exe") || return 1
        [[ "$executable" == "$xray_binary_path" ]] || { error "服务进程不是受管 Xray 核心。"; return 1; }
        [[ -z "$first_pid" || "$pid" == "$first_pid" ]] || { error "服务进程反复重启。"; return 1; }
        first_pid="$pid"
    done
    if systemctl is-active --quiet xray; then
        success "Xray 主进程持续运行。"
    else
        error "服务启动失败，详细信息:"
        systemctl status xray --no-pager -l | tail -5 || true
        return 1
    fi
}

apply_config_and_restart() {
    [[ "$config_written" == true ]] || return 1
    if [[ -n "$transaction_backup" ]]; then restart_xray; return $?; fi
    if "$config_was_active"; then info "应用配置将重启整个 Xray，影响所有协议。"
    else info "Xray 原为停止状态，仅保存配置，不自动启动服务。"; fi
    if ! "$config_was_active" || restart_xray; then
        commit_transaction
        return $?
    fi
    warning "新配置未能启动，正在恢复旧配置..."
    if rollback_config_and_restart; then
        error "新配置启动失败，已恢复旧配置。"
    else
        error "配置恢复未完成，请检查保留材料: ${config_backup:-$xray_config_path}"
    fi
    return 1
}

rollback_config_and_restart() {
    [[ "$config_written" == true ]] || return 1
    recovery_pending=true
    local restore_service="${1:-true}"
    if "$restore_service"; then
        systemctl stop xray || return 1
        if systemctl is-active --quiet xray; then return 1; fi
        stop_residual_xray || return 1
    fi
    if [[ -z "$config_backup" ]]; then
        rm -f "$xray_config_path" || return 1
        config_written=false
        recovery_pending=false
        return 0
    fi
    if ! restore_file "$config_backup" "$xray_config_path"; then
        error "恢复失败，保留恢复材料: $config_backup"
        return 1
    fi
    if "$restore_service" && "$config_was_active" && ! restart_xray; then
        error "旧配置重启失败，保留恢复材料: $config_backup"
        return 1
    fi
    commit_transaction
}

view_xray_log() {
    if [[ ! -f "$xray_binary_path" ]]; then error "错误: Xray 未安装。" && return; fi
    info "正在显示 Xray 实时日志... 按 Ctrl+C 退出。"
    journalctl -u xray -f --no-pager
}

generate_ss_url() {
    local ip_address="$1"
    local port="$2"
    local password="$3"
    local method="$4"
    local node_name="$5"
    local encoded_userinfo encoded_name display_ip

    # SIP002 forbids Base64 userinfo for AEAD-2022.
    if [[ "$method" == 2022-* ]]; then
        encoded_userinfo=$(jq -nr --arg method "$method" --arg password "$password" '($method|@uri) + ":" + ($password|@uri)') || return 1
    else
        encoded_userinfo=$(printf '%s' "$method:$password" | base64 -w0 | tr '+/' '-_' | tr -d '=') || return 1
    fi
    encoded_name=$(printf '%s' "$node_name" | jq -sRr @uri) || return 1
    display_ip="$ip_address"
    [[ "$display_ip" == *:* ]] && display_ip="[$display_ip]"
    printf 'ss://%s@%s:%s#%s\n' \
        "$encoded_userinfo" "$display_ip" "$port" "$encoded_name"
}

view_all_info() {
    if [ ! -f "$xray_config_path" ]; then
        error "错误: 配置文件不存在。"
        return
    fi

    if [[ -n "$cyan" ]]; then clear 2>/dev/null || true; fi
    printf '%b\n' "${cyan} Xray 配置及订阅信息${none}"
    draw_divider

    local ip
    if ! ip=$(get_public_ip); then
        error "无法获取公网 IP 地址。"
        return 1
    fi
    if [[ "$ip" == *:* ]]; then
        local protocol inbound listen
        for protocol in vless shadowsocks; do
            inbound=$(get_managed_inbound "$protocol") || return 1
            [[ -n "$inbound" ]] || continue
            listen=$(jq -r '.listen // "::"' <<< "$inbound") || return 1
            if [[ "$listen" != *:* ]]; then
                error "公网地址为 IPv6，但 $protocol 监听不支持 IPv6，未生成订阅。"
                return 1
            fi
        done
    fi
    local host
    host=$(hostname) || return 1
    local links_array=()
    local subscription_file="/root/xray_subscription_info.txt"

    local vless_inbound
    vless_inbound=$(get_managed_inbound vless) || return 1
    if [[ -n "$vless_inbound" ]]; then
        local uuid port domain public_key pqv shortid flow method display_ip link_name_raw link_name_encoded vless_url
        uuid=$(jq -r '(.settings.clients // .settings.users)[0].id' <<<"$vless_inbound") || return 1
        port=$(jq -r '.port' <<<"$vless_inbound") || return 1
        domain=$(jq -r '.streamSettings.realitySettings.serverNames[0]' <<<"$vless_inbound") || return 1
        shortid=$(jq -r '.streamSettings.realitySettings.shortIds[0] // ""' <<<"$vless_inbound") || return 1
        flow=$(jq -r '((.settings.clients // .settings.users)[0].flow // "") as $flow |
            if $flow == "" then .settings.flow // "" else $flow end' <<< "$vless_inbound") || return 1
        method=$(jq -r '.streamSettings.method // .streamSettings.network // "raw" | ascii_downcase' <<< "$vless_inbound") || return 1
        if ! is_valid_port "$port" || ! is_valid_uuid "$uuid" || ! is_valid_domain "$domain" ||
           [[ ! "$shortid" =~ ^([0-9a-fA-F]{2}){0,8}$ || ( "$flow" != "" && "$flow" != xtls-rprx-vision ) ||
              ( "$method" != raw && "$method" != tcp ) ]] ||
           ! jq -e '.settings.decryption == "none" and .streamSettings.security == "reality" and
               (.streamSettings.realitySettings.shortIds | type == "array" and length > 0)' >/dev/null <<< "$vless_inbound"; then
            error "VLESS 配置不完整或不支持导出，未生成订阅。"
            return 1
        fi
        public_key=$(get_reality_public_key "$vless_inbound") || return 1
        pqv=$(get_reality_pqv "$vless_inbound") || return 1

        if [[ -z "$public_key" ]]; then
            error "VLESS配置不完整，可能已损坏。"
        else
            display_ip=$ip && [[ "$ip" =~ ":" ]] && display_ip="[$ip]"
            link_name_raw="$host X-reality"
            link_name_encoded=$(printf '%s' "$link_name_raw" | jq -sRr @uri) || return 1
            vless_url="vless://${uuid}@${display_ip}:${port}?${flow:+flow=$flow&}encryption=none&type=tcp&security=reality&sni=${domain}&fp=chrome&pbk=${public_key}&sid=${shortid}${pqv:+&pqv=$pqv}#${link_name_encoded}"
            links_array+=("$vless_url")

            printf '%b\n' "${green} [ VLESS-Reality 配置 ]${none}"
            printf "    %s: ${cyan}%s${none}\n" "节点名称" "$link_name_raw"
            printf "    %s: ${cyan}%s${none}\n" "服务器地址" "$ip"
            printf "    %s: ${cyan}%s${none}\n" "端口" "$port"
            printf "    %s: ${cyan}%s${none}\n" "UUID" "${uuid}"
            printf "    %s: ${cyan}%s${none}\n" "加密" "none"
            printf "    %s: ${cyan}%s${none}\n" "流控" "${flow:-无}"
            printf "    %s: ${cyan}%s${none}\n" "传输协议" "tcp"
            printf "    %s: ${cyan}%s${none}\n" "安全类型" "reality"
            printf "    %s: ${cyan}%s${none}\n" "SNI" "$domain"
            printf "    %s: ${cyan}%s${none}\n" "指纹" "chrome"
            printf "    %s: ${cyan}%s${none}\n" "PublicKey" "${public_key}"
            printf "    %s: ${cyan}%s${none}\n" "ShortId" "$shortid"
        fi
    fi

    local ss_inbound
    ss_inbound=$(get_managed_inbound shadowsocks) || return 1
    if [[ -n "$ss_inbound" ]]; then
        local port method password user_password ss_url
        port=$(jq -r '.port' <<<"$ss_inbound") || return 1
        method=$(jq -r '.settings.method' <<<"$ss_inbound") || return 1
        password=$(jq -r '.settings.password' <<<"$ss_inbound") || return 1
        if ! is_valid_port "$port" || [[ "$method" != 2022-blake3-aes-128-gcm ]] || ! validate_ss2022_password "$password"; then
            error "Shadowsocks 配置不完整或不支持导出，未生成订阅。"
            return 1
        fi
        # AEAD-2022 multi-user clients need server-key:user-key, not the
        # server key alone. Preserve all users; export the first effective one.
        user_password=$(jq -er '
            (.settings.clients // .settings.users // []) as $users |
            if ($users | type) != "array" then error("invalid users")
            elif ($users | length) == 0 then ""
            elif $users[0].address != null then error("relay export unsupported")
            else $users[0].password | select(type == "string") end' <<< "$ss_inbound") || {
            error "Shadowsocks 用户配置无效或为中继模式，未生成订阅。"; return 1;
        }
        if [[ -n "$user_password" ]]; then
            validate_ss2022_password "$user_password" || { error "Shadowsocks 用户密钥配置无效，未生成订阅。"; return 1; }
            password+=":$user_password"
        elif [[ $(jq '(.settings.clients // .settings.users // []) | length' <<< "$ss_inbound") != 0 ]]; then
            error "Shadowsocks 用户密钥配置为空，未生成订阅。"
            return 1
        fi
        link_name_raw="$host X-ss2022"
        ss_url=$(generate_ss_url "$ip" "$port" "$password" "$method" "$link_name_raw") || return 1
        links_array+=("$ss_url")

        echo ""
        printf '%b\n' "${green} [ Shadowsocks-2022 配置 ]${none}"
        printf "    %s: ${cyan}%s${none}\n" "节点名称" "$link_name_raw"
        printf "    %s: ${cyan}%s${none}\n" "服务器地址" "$ip"
        printf "    %s: ${cyan}%s${none}\n" "端口" "$port"
        printf "    %s: ${cyan}%s${none}\n" "加密方式" "$method"
        printf "    %s: ${cyan}%s${none}\n" "密码" "${password}"
    fi

    if [ ${#links_array[@]} -gt 0 ]; then
        draw_divider
        local subscription_tmp
        subscription_tmp=$(mktemp "${subscription_file}.XXXXXX") || return 1
        if ! printf "%s\n" "${links_array[@]}" > "$subscription_tmp" ||
           ! mv -fT -- "$subscription_tmp" "$subscription_file"; then
            rm -f "$subscription_tmp"
            error "保存订阅失败。"
            return 1
        fi
        success "所有订阅链接已汇总保存到: $subscription_file"
        printf '%b\n\n' "\n${yellow} --- V2Ray / Clash 等客户端可直接导入以下链接 --- ${none}"
        for link in "${links_array[@]}"; do
            printf '%b\n\n' "${cyan}${link}${none}"
        done
        draw_divider
    else
        info "当前未安装任何协议，无订阅信息可显示。"
    fi
}

# --- 核心安装逻辑函数 ---
run_install_transaction() {
    [[ -z "$transaction_backup" && "$config_written" == false ]] || { error "上次恢复未完成，请先处理保留材料。"; return 1; }
    validate_install_paths || return 1
    if "$@" && restore_enablement; then
        commit_transaction || return 1
        success "Xray 安装成功！"
        return 0
    fi
    [[ -z "$transaction_backup" ]] || rollback_transaction
    return 1
}

run_install_vless() {
    run_install_transaction install_vless_transaction "$@"
}

run_install_ss() {
    run_install_transaction install_ss_transaction "$@"
}

run_install_dual() {
    run_install_transaction install_dual_transaction "$@"
}
install_vless_transaction() {
    local port="$1" uuid="$2" domain="$3"
    is_port_available_for "$port" vless || return 1
    if [[ -z "$(get_public_ip)" ]]; then
        error "无法获取公网 IP 地址，安装中止。请检查您的网络连接。"
        return 1
    fi
    begin_transaction || return 1
    local core_options=()
    [[ ! -f /etc/systemd/system/xray.service ]] || core_options+=(--no-update-service)
    run_core_install "${core_options[@]}" || return 1
    info "正在生成 Reality 密钥对..."
    local private_key public_key vless_inbound
    if ! generate_reality_keys; then
        error "生成 Reality 密钥对失败！请检查 Xray 核心是否正常，或尝试卸载后重装。"
        return 1
    fi
    private_key="$reality_private_key"
    public_key="$reality_public_key"

    vless_inbound=$(build_vless_inbound "$port" "$uuid" "$domain" "$private_key" "$public_key") || return 1
    # 合并保留已存在的 Shadowsocks managed inbound（与交互"追加"语义一致），避免单协议安装擦除另一协议
    local existing_ss_inbound
    existing_ss_inbound=$(get_managed_inbound shadowsocks) || return 1
    if [[ -n "$existing_ss_inbound" ]]; then
        write_config "[$vless_inbound, $existing_ss_inbound]" || return 1
    else
        write_config "[$vless_inbound]" || return 1
    fi

    apply_config_and_restart || return 1

    view_all_info
}

install_ss_transaction() {
    local port="$1" password="$2"
    is_port_available_for "$port" shadowsocks || return 1
    if [[ -z "$(get_public_ip)" ]]; then
        error "无法获取公网 IP 地址，安装中止。请检查您的网络连接。"
        return 1
    fi
    begin_transaction || return 1
    local core_options=()
    [[ ! -f /etc/systemd/system/xray.service ]] || core_options+=(--no-update-service)
    run_core_install "${core_options[@]}" || return 1
    local ss_inbound existing_vless_inbound
    ss_inbound=$(build_ss_inbound "$port" "$password") || return 1
    # 合并保留已存在的 VLESS managed inbound，避免单协议安装擦除另一协议
    existing_vless_inbound=$(get_managed_inbound vless) || return 1
    if [[ -n "$existing_vless_inbound" ]]; then
        write_config "[$existing_vless_inbound, $ss_inbound]" || return 1
    else
        write_config "[$ss_inbound]" || return 1
    fi

    apply_config_and_restart || return 1

    view_all_info
}

install_dual_transaction() {
    local vless_port="$1" vless_uuid="$2" vless_domain="$3" ss_port="$4" ss_password="$5"
    validate_distinct_ports "$vless_port" "$ss_port" || return 1
    # Both managed inbounds are replaced: validate the final ports, not their
    # old assignment (which may legitimately be swapped during reinstall).
    is_port_available_for "$vless_port" vless shadowsocks || return 1
    is_port_available_for "$ss_port" shadowsocks vless || return 1
    if [[ -z "$(get_public_ip)" ]]; then
        error "无法获取公网 IP 地址，安装中止。请检查您的网络连接。"
        return 1
    fi
    begin_transaction || return 1
    local core_options=()
    [[ ! -f /etc/systemd/system/xray.service ]] || core_options+=(--no-update-service)
    run_core_install "${core_options[@]}" || return 1
    info "正在生成 Reality 密钥对..."
    local private_key public_key vless_inbound ss_inbound
    if ! generate_reality_keys; then
        error "生成 Reality 密钥对失败！请检查 Xray 核心是否正常，或尝试卸载后重装。"
        return 1
    fi
    private_key="$reality_private_key"
    public_key="$reality_public_key"

    vless_inbound=$(build_vless_inbound "$vless_port" "$vless_uuid" "$vless_domain" "$private_key" "$public_key") || return 1
    ss_inbound=$(build_ss_inbound "$ss_port" "$ss_password") || return 1
    write_config "[$vless_inbound, $ss_inbound]" || return 1

    apply_config_and_restart || return 1

    view_all_info
}

# --- 主菜单与脚本入口 ---
main_menu() {
    while true; do
        draw_menu_header
        printf "  ${green}%-2s${none} %s\n" "1." "安装 Xray"
        printf "  ${cyan}%-2s${none} %s\n" "2." "更新 Xray"
        printf "  ${red}%-2s${none} %s\n" "3." "卸载 Xray"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "4." "修改配置"
        printf "  ${cyan}%-2s${none} %s\n" "5." "重启 Xray"
        printf "  ${magenta}%-2s${none} %s\n" "6." "查看 Xray 日志"
        printf "  ${green}%-2s${none} %s\n" "7." "查看订阅信息"
        draw_divider
        printf "  ${yellow}%-2s${none} %s\n" "0." "退出脚本"
        draw_divider

        read -r -p " 请输入选项 [0-7]: " choice || return 0

        if [[ "${recovery_pending:-false}" == true && "$choice" == [1-57] ]]; then
            error "恢复未完成，请先处理保留材料: ${transaction_backup:-${config_backup:-$xray_config_path}}"
            continue
        fi
        local needs_pause=true

        case "$choice" in
            1) install_menu || true ;;
            2) update_xray || true ;;
            3) uninstall_xray || true ;;
            4) modify_config_menu || true ;;
            5) restart_xray || true ;;
            6) view_xray_log || true; needs_pause=false ;;
            7) view_all_info || true ;;
            0) success "感谢使用！"; exit 0 ;;
            *) error "无效选项。请输入0到7之间的数字。" ;;
        esac

        if [ "$needs_pause" = true ]; then
            press_any_key_to_continue || return 0
        fi
    done
}

# --- 非交互式安装逻辑 ---
non_interactive_usage() {
    cat << EOF

非交互式安装用法:
  ./$(basename "$0") install --type <vless|ss|dual> [选项...]

  通用选项:
    --type <type>      安装类型 (必须: vless=VLESS-Reality, ss=Shadowsocks-2022, dual=双协议)
    -h, --help         显示本帮助

  VLESS 选项:
    --vless-port <p>   VLESS 端口 (默认: 443)
    --uuid <uuid>      UUID (默认: 随机生成)
    --sni <domain>     Reality 目标域名/SNI (默认: www.sega.com)

  Shadowsocks 选项:
    --ss-port <p>      Shadowsocks 端口 (默认: 8388；dual 且 VLESS 非 443 时为 VLESS 端口 + 1)
    --ss-pass <pass>   16 字节标准 Base64 密钥 (24 字符，以 == 结尾；默认随机生成)
                      加密方式: 2022-blake3-aes-128-gcm

  端口须为 1-65535 的十进制整数，无前导零；双协议端口不能相同。
  dual 且 VLESS 端口为 65535 时必须显式指定 --ss-port。
  单协议安装会覆盖该协议配置、保留另一协议；dual 会重配两个托管协议。

  示例:
    # 安装 VLESS (使用默认值)
    ./$(basename "$0") install --type vless

    # 安装双协议并指定 VLESS 端口和 UUID
    ./$(basename "$0") install --type dual --vless-port 2053 --uuid 'your-uuid-here'
EOF
}

non_interactive_dispatcher() {
    if [[ $# -eq 0 ]]; then
        if [[ ! -t 0 ]]; then
            error "交互式菜单需要终端。非交互安装用法: install --type <vless|ss|dual>"
            non_interactive_usage
            exit 1
        fi
        pre_check || return 1
        main_menu
        return
    fi
    [[ "$1" == install ]] || { error "未知参数: $1"; return 2; }
    shift

    local type="" vless_port="" uuid="" sni="" ss_port="" ss_pass="" help=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                help=true
                shift ;;
            --type|--vless-port|--uuid|--sni|--ss-port|--ss-pass)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || {
                    error "参数 $1 缺少有效值。"
                    non_interactive_usage
                    exit 2
                }
                case "$1" in
                    --type) type="$2" ;; --vless-port) vless_port="$2" ;;
                    --uuid) uuid="$2" ;; --sni) sni="$2" ;;
                    --ss-port) ss_port="$2" ;; --ss-pass) ss_pass="$2" ;;
                esac
                shift 2 ;;
            *) error "未知参数: $1"; non_interactive_usage; exit 2 ;;
        esac
    done

    if "$help"; then non_interactive_usage; return 0; fi
    case "$type" in vless|ss|dual) ;; *) error "必须指定有效 --type"; return 2 ;; esac
    if [[ "$type" == vless && -n "$ss_port$ss_pass" ]]; then
        error "--ss-port 和 --ss-pass 仅用于 ss 或 dual。"
        return 2
    fi
    if [[ "$type" == ss && -n "$vless_port$uuid$sni" ]]; then
        error "--vless-port、--uuid 和 --sni 仅用于 vless 或 dual。"
        return 2
    fi

    case "$type" in
        vless)
            [[ -z "$vless_port" ]] && vless_port=443
            [[ -z "$uuid" ]] && uuid=$(< /proc/sys/kernel/random/uuid)
            [[ -z "$sni" ]] && sni="www.sega.com"
            if ! is_valid_port "$vless_port" || ! is_valid_uuid "$uuid" || ! is_valid_domain "$sni"; then
                error "VLESS 参数无效。请检查端口、UUID 或 SNI 域名。" && non_interactive_usage && exit 1
            fi
            pre_check || return 1
            info "开始非交互式安装 VLESS..."
            run_install_vless "$vless_port" "$uuid" "$sni"
            ;;
        ss)
            [[ -z "$ss_port" ]] && ss_port=8388
            if ! is_valid_port "$ss_port" || { [[ -n "$ss_pass" ]] && ! validate_ss2022_password "$ss_pass"; }; then
                error "Shadowsocks 参数无效。请检查端口或 SS 密钥。" && non_interactive_usage && exit 1
            fi
            pre_check || return 1
            if [[ -z "$ss_pass" ]]; then ss_pass=$(generate_ss_key) || return 1; fi
            info "开始非交互式安装 Shadowsocks..."
            run_install_ss "$ss_port" "$ss_pass"
            ;;
        dual)
            [[ -z "$vless_port" ]] && vless_port=443
            [[ -z "$uuid" ]] && uuid=$(< /proc/sys/kernel/random/uuid)
            [[ -z "$sni" ]] && sni="www.sega.com"
            is_valid_port "$vless_port" || { error "VLESS 端口无效。"; return 1; }
            if [[ -z "$ss_port" ]]; then
                if [[ "$vless_port" == 65535 ]]; then
                    error "VLESS 使用 65535 端口时必须显式指定 --ss-port。"
                    non_interactive_usage
                    exit 1
                fi
                ss_port=$(default_ss_port_for "$vless_port")
            fi
            if ! is_valid_port "$vless_port" || ! is_valid_uuid "$uuid" || ! is_valid_domain "$sni" || ! is_valid_port "$ss_port" || { [[ -n "$ss_pass" ]] && ! validate_ss2022_password "$ss_pass"; } || ! validate_distinct_ports "$vless_port" "$ss_port"; then
                error "双协议参数无效。请检查端口、UUID、SNI 域名或 SS 密钥。" && non_interactive_usage && exit 1
            fi
            pre_check || return 1
            if [[ -z "$ss_pass" ]]; then ss_pass=$(generate_ss_key) || return 1; fi
            info "开始非交互式安装双协议..."
            run_install_dual "$vless_port" "$uuid" "$sni" "$ss_port" "$ss_pass"
            ;;
    esac
}

# --- 脚本主入口 ---
main() {
    if [[ $# -gt 0 && ( "$1" == "-h" || "$1" == "--help" ) ]]; then
        if [[ $# -ne 1 ]]; then
            error "选项 $1 不接受多余参数"
            non_interactive_usage
            exit 2
        fi
        non_interactive_usage
        exit 0
    fi
    non_interactive_dispatcher "$@"
}

# 兼容 bash <(curl ...)、直接执行与 curl ... | bash 管道方式；
# 被 source（如回归测试）时不进入 main。
# ${BASH_SOURCE[0]:-} 兼容 set -u 下管道模式的空数组。
if [[ "${BASH_SOURCE[0]:-}" == "$0" || -z "${BASH_SOURCE[0]:-}" ]]; then
    main "$@"
fi
