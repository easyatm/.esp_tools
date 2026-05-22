#!/usr/bin/env bash

IDF_PATH=$(python3 -c "import json; d=json.load(open('build/config.env')); print(d['IDF_PATH'])")
IDF_VERSION=$(python3 -c "import json; d=json.load(open('build/config.env')); print(d['IDF_VERSION'])")

ESPRESSIF_BASE="${IDF_PATH%/v*/esp-idf}"
IDF_SHORT_VER=$(echo "$IDF_VERSION" | cut -d. -f1,2)

ACTIVATE_FULL="${ESPRESSIF_BASE}/tools/activate_idf_v${IDF_VERSION}.sh"
ACTIVATE_SHORT="${ESPRESSIF_BASE}/tools/activate_idf_v${IDF_SHORT_VER}.sh"

if [[ -f "$ACTIVATE_FULL" ]]; then
    ACTIVATE="$ACTIVATE_FULL"
elif [[ -f "$ACTIVATE_SHORT" ]]; then
    ACTIVATE="$ACTIVATE_SHORT"
else
    echo "Error: activate script not found (tried $ACTIVATE_FULL and $ACTIVATE_SHORT)" >&2
    exit 1
fi

ARGS=${*:-build}

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
PROJECT_DIR="$(pwd)"
IDF_PY="${IDF_PATH}/tools/idf.py"

log_time() {
    date '+%H:%M:%S'
}

log() {
    echo "[${SCRIPT_NAME} $(log_time)] $*" >&2
}

warn() {
    echo "[${SCRIPT_NAME} $(log_time)] 警告: $*" >&2
}

error() {
    echo "[${SCRIPT_NAME} $(log_time)] 错误: $*" >&2
}

usage() {
    cat >&2 <<'EOF'
用法:
  tools/idf.sh                         # 默认执行 build
  tools/idf.sh build                   # 编译工程
  tools/idf.sh flash                   # 自动选择串口并烧录
  tools/idf.sh monitor                 # 自动选择串口并打开串口监视
  tools/idf.sh flash monitor           # 烧录后自动进入串口监视
  tools/idf.sh fm                      # flash monitor 的快捷写法
  tools/idf.sh bfm                     # build flash monitor 的快捷写法
  tools/idf.sh ports                   # 只列出当前可用串口

常用覆盖参数:
  ESPPORT=/dev/ttyUSB0 tools/idf.sh flash
  EASY_IDF_PORT_INDEX=1 tools/idf.sh monitor
    EASY_IDF_FLASH_BAUD=460800 tools/idf.sh flash

说明:
  - flash/monitor 会自动补充 -p <串口>。
        - flash 类命令未显式指定 -b/--baud 时，默认使用 921600，可用 EASY_IDF_FLASH_BAUD 或 ESPBAUD 覆盖。
        - monitor 类命令默认使用 115200，可用 IDF_MONITOR_BAUD 或 MONITORBAUD 覆盖。
        - 串口被占用时会显示占用进程，并自动结束占用进程后继续执行。
EOF
}

format_command() {
    printf '%q ' "$@"
}

read_sdkconfig_value() {
    local key="$1"

    if [[ -f sdkconfig ]]; then
        awk -F= -v key="$key" '$1 == key { gsub(/^"|"$/, "", $2); print $2; exit }' sdkconfig
        return 0
    fi

    return 1
}

serial_candidates() {
    local item target
    local -a ports=()
    declare -A seen=()
    declare -A labels=()

    while IFS= read -r item; do
        [[ -e "$item" ]] || continue
        target="$(readlink -f "$item" 2>/dev/null || printf '%s' "$item")"
        [[ -e "$target" ]] || continue

        if [[ -z "${seen[$target]:-}" ]]; then
            ports+=("$target")
            seen["$target"]=1
            labels["$target"]="$item -> $target"
        else
            labels["$target"]="${labels[$target]}, $item"
        fi
    done < <(compgen -G '/dev/serial/by-id/*' || true)

    for item in /dev/ttyUSB* /dev/ttyACM* /dev/tty.usbserial* /dev/tty.usbmodem*; do
        [[ -e "$item" ]] || continue
        target="$(readlink -f "$item" 2>/dev/null || printf '%s' "$item")"
        [[ -e "$target" ]] || continue

        if [[ -z "${seen[$target]:-}" ]]; then
            ports+=("$target")
            seen["$target"]=1
            labels["$target"]="$target"
        fi
    done

    for target in "${ports[@]}"; do
        printf '%s\t%s\n' "$target" "${labels[$target]}"
    done
}

list_serial_ports() {
    local row port label
    local index=1
    local found=0

    while IFS=$'\t' read -r port label; do
        [[ -n "${port:-}" ]] || continue
        found=1
        log "串口[$index]: $label"
        index=$((index + 1))
    done < <(serial_candidates)

    if [[ "$found" -eq 0 ]]; then
        warn "未发现串口设备，已扫描 /dev/serial/by-id、/dev/ttyUSB*、/dev/ttyACM*。"
        return 1
    fi

    return 0
}

normalize_args() {
    if [[ "$#" -eq 0 ]]; then
        IDF_ARGS=(build)
        return
    fi

    IDF_ARGS=("$@")

    case "${IDF_ARGS[0]}" in
        -h|--help|help)
            usage
            exit 0
            ;;
        port|ports|serial|serials)
            list_serial_ports || exit 1
            exit 0
            ;;
        f)
            IDF_ARGS=(flash "${IDF_ARGS[@]:1}")
            ;;
        m|mon)
            IDF_ARGS=(monitor "${IDF_ARGS[@]:1}")
            ;;
        fm|fmon|flash_monitor|flash-monitor)
            IDF_ARGS=(flash monitor "${IDF_ARGS[@]:1}")
            ;;
        bfm|build_flash_monitor|build-flash-monitor)
            IDF_ARGS=(build flash monitor "${IDF_ARGS[@]:1}")
            ;;
    esac

    local index
    for ((index = 0; index < ${#IDF_ARGS[@]}; index++)); do
        case "${IDF_ARGS[$index]}" in
            erase_flash)
                IDF_ARGS[$index]="erase-flash"
                ;;
            encrypted_flash)
                IDF_ARGS[$index]="encrypted-flash"
                ;;
            app_flash)
                IDF_ARGS[$index]="app-flash"
                ;;
            bootloader_flash)
                IDF_ARGS[$index]="bootloader-flash"
                ;;
            partition_table_flash)
                IDF_ARGS[$index]="partition-table-flash"
                ;;
        esac
    done
}

contains_action() {
    local expected="$1"
    local arg

    for arg in "${IDF_ARGS[@]}"; do
        [[ "$arg" == "$expected" ]] && return 0
    done

    return 1
}

needs_serial_port() {
    local arg

    for arg in "${IDF_ARGS[@]}"; do
        case "$arg" in
            flash|monitor|erase-flash|encrypted-flash|*-flash)
                return 0
                ;;
        esac
    done

    return 1
}

needs_flash_baud() {
    local arg

    for arg in "${IDF_ARGS[@]}"; do
        case "$arg" in
            flash|erase-flash|encrypted-flash|*-flash)
                return 0
                ;;
        esac
    done

    return 1
}

get_port_from_args() {
    local index arg

    for ((index = 0; index < ${#IDF_ARGS[@]}; index++)); do
        arg="${IDF_ARGS[$index]}"
        case "$arg" in
            -p|--port)
                if ((index + 1 >= ${#IDF_ARGS[@]})); then
                    error "参数 $arg 后缺少串口路径。"
                    exit 1
                fi
                printf '%s\n' "${IDF_ARGS[$((index + 1))]}"
                return 0
                ;;
            --port=*)
                printf '%s\n' "${arg#--port=}"
                return 0
                ;;
            -p*)
                printf '%s\n' "${arg#-p}"
                return 0
                ;;
        esac
    done

    return 1
}

remove_port_from_args() {
    local index arg
    local -a next_args=()

    for ((index = 0; index < ${#IDF_ARGS[@]}; index++)); do
        arg="${IDF_ARGS[$index]}"
        case "$arg" in
            -p|--port)
                index=$((index + 1))
                ;;
            --port=*|-p*)
                ;;
            *)
                next_args+=("$arg")
                ;;
        esac
    done

    IDF_ARGS=("${next_args[@]}")
}

get_baud_from_args() {
    local index arg

    for ((index = 0; index < ${#IDF_ARGS[@]}; index++)); do
        arg="${IDF_ARGS[$index]}"
        case "$arg" in
            -b|--baud)
                if ((index + 1 >= ${#IDF_ARGS[@]})); then
                    error "参数 $arg 后缺少烧录波特率。"
                    exit 1
                fi
                printf '%s\n' "${IDF_ARGS[$((index + 1))]}"
                return 0
                ;;
            --baud=*)
                printf '%s\n' "${arg#--baud=}"
                return 0
                ;;
            -b*)
                printf '%s\n' "${arg#-b}"
                return 0
                ;;
        esac
    done

    return 1
}

remove_baud_from_args() {
    local index arg
    local -a next_args=()

    for ((index = 0; index < ${#IDF_ARGS[@]}; index++)); do
        arg="${IDF_ARGS[$index]}"
        case "$arg" in
            -b|--baud)
                index=$((index + 1))
                ;;
            --baud=*|-b*)
                ;;
            *)
                next_args+=("$arg")
                ;;
        esac
    done

    IDF_ARGS=("${next_args[@]}")
}

read_vscode_port() {
    local settings_file="$PROJECT_DIR/.vscode/settings.json"

    if [[ ! -f "$settings_file" ]]; then
        error "串口未指定，且未找到 .vscode/settings.json: $settings_file"
        exit 1
    fi

    local err_tmp
    err_tmp=$(mktemp)

    local port
    port=$(python3 -c '
import re, json, sys
try:
    content = open(sys.argv[1]).read()
except OSError as e:
    sys.stderr.write("无法读取 settings.json: " + str(e) + "\n")
    sys.exit(1)
content = re.sub(r"//[^\n]*", "", content)
content = re.sub(r"/\*.*?\*/", "", content, flags=re.DOTALL)
try:
    data = json.loads(content)
except json.JSONDecodeError as e:
    sys.stderr.write(".vscode/settings.json JSON 解析失败: " + str(e) + "\n")
    sys.exit(1)
val = data.get("idf.port", "").strip()
if not val:
    sys.stderr.write(".vscode/settings.json 中未配置 idf.port\n")
    sys.exit(1)
print(val)
' "$settings_file" 2>"$err_tmp")
    local exit_code=$?

    if [[ $exit_code -ne 0 || -z "$port" ]]; then
        local err_msg
        err_msg=$(cat "$err_tmp" 2>/dev/null || true)
        rm -f "$err_tmp"
        error "从 .vscode/settings.json 读取 idf.port 失败: ${err_msg:-未知错误}"
        exit 1
    fi

    rm -f "$err_tmp"
    log "从 .vscode/settings.json 读取串口: $port"
    printf '%s\n' "$port"
}

resolve_port_path() {
    local port="$1"

    if [[ -e "$port" ]]; then
        readlink -f "$port" 2>/dev/null || printf '%s\n' "$port"
        return 0
    fi

    printf '%s\n' "$port"
}

ensure_port_exists() {
    local port="$1"

    if [[ ! -e "$port" ]]; then
        error "串口不存在: $port"
        list_serial_ports || true
        exit 1
    fi
}

detect_package_manager() {
    local manager

    for manager in apt-get dnf yum pacman apk zypper; do
        if command -v "$manager" >/dev/null 2>&1; then
            printf '%s\n' "$manager"
            return 0
        fi
    done

    return 1
}

install_packages() {
    local manager="$1"
    shift

    local -a packages=("$@")
    local -a cmd_prefix=()

    if (( ${#packages[@]} == 0 )); then
        return 0
    fi

    if [[ "$EUID" -ne 0 ]]; then
        if command -v sudo >/dev/null 2>&1; then
            cmd_prefix=(sudo)
        else
            error "需要 root 或 sudo 权限来自动安装依赖: ${packages[*]}"
            return 1
        fi
    fi

    case "$manager" in
        apt-get)
            log "使用 apt-get 自动安装依赖: ${packages[*]}"
            "${cmd_prefix[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update
            "${cmd_prefix[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
            ;;
        dnf)
            log "使用 dnf 自动安装依赖: ${packages[*]}"
            "${cmd_prefix[@]}" dnf install -y "${packages[@]}"
            ;;
        yum)
            log "使用 yum 自动安装依赖: ${packages[*]}"
            "${cmd_prefix[@]}" yum install -y "${packages[@]}"
            ;;
        pacman)
            log "使用 pacman 自动安装依赖: ${packages[*]}"
            "${cmd_prefix[@]}" pacman -Sy --noconfirm "${packages[@]}"
            ;;
        apk)
            log "使用 apk 自动安装依赖: ${packages[*]}"
            "${cmd_prefix[@]}" apk add --no-cache "${packages[@]}"
            ;;
        zypper)
            log "使用 zypper 自动安装依赖: ${packages[*]}"
            "${cmd_prefix[@]}" zypper --non-interactive install "${packages[@]}"
            ;;
        *)
            error "不支持的包管理器: $manager"
            return 1
            ;;
    esac
}

ensure_port_detection_tools() {
    local package_manager

    if command -v fuser >/dev/null 2>&1 || command -v lsof >/dev/null 2>&1; then
        return 0
    fi

    warn "未检测到 fuser 或 lsof，尝试自动安装串口占用检测依赖。"

    if ! package_manager="$(detect_package_manager)"; then
        warn "未找到可用包管理器，将改用 /proc 扫描串口占用。"
        return 1
    fi

    if ! install_packages "$package_manager" psmisc lsof; then
        warn "自动安装串口占用检测依赖失败，将改用 /proc 扫描。"
        return 1
    fi

    if command -v fuser >/dev/null 2>&1 || command -v lsof >/dev/null 2>&1; then
        log "串口占用检测依赖已就绪。"
        return 0
    fi

    warn "自动安装完成后仍未检测到 fuser 或 lsof，将改用 /proc 扫描。"
    return 1
}

proc_port_pids() {
    local port="$1"
    local fd_path pid target
    local nullglob_enabled=0
    declare -A seen=()

    if shopt -q nullglob; then
        nullglob_enabled=1
    fi
    shopt -s nullglob

    for fd_path in /proc/[0-9]*/fd/*; do
        [[ -L "$fd_path" ]] || continue
        target="$(readlink -f "$fd_path" 2>/dev/null || true)"
        [[ "$target" == "$port" ]] || continue

        pid="${fd_path#/proc/}"
        pid="${pid%%/*}"

        if [[ -z "${seen[$pid]:-}" ]]; then
            printf '%s\n' "$pid"
            seen["$pid"]=1
        fi
    done

    if [[ "$nullglob_enabled" -eq 0 ]]; then
        shopt -u nullglob
    fi
}

port_is_ready() {
    local port="$1"

    python3 - "$port" >/dev/null 2>&1 <<'PY'
import fcntl
import os
import sys

port = sys.argv[1]
fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
finally:
    os.close(fd)
PY
}

wait_for_port_ready() {
    local port="$1"
    local attempt

    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if port_is_ready "$port"; then
            return 0
        fi
        sleep 0.2
    done

    return 1
}

port_pids() {
    local port="$1"

    if command -v fuser >/dev/null 2>&1; then
        fuser "$port" 2>/dev/null | tr ' ' '\n' | awk '/^[0-9]+$/ { print }' || true
        return 0
    fi

    if command -v lsof >/dev/null 2>&1; then
        lsof -t -- "$port" 2>/dev/null | sort -u || true
        return 0
    fi

    log "系统中没有 fuser 或 lsof，改用 /proc 扫描串口占用。"
    proc_port_pids "$port"
}

kill_port_processes() {
    local pid
    local -a pids=("$@")
    local -a alive=()

    for pid in "${pids[@]}"; do
        if [[ "$pid" == "$$" || "$pid" == "$BASHPID" ]]; then
            continue
        fi
        log "发送 SIGTERM 到进程 $pid。"
        kill "$pid" 2>/dev/null || true
    done

    local attempt
    for attempt in 1 2 3; do
        alive=()
        for pid in "${pids[@]}"; do
            [[ "$pid" == "$$" || "$pid" == "$BASHPID" ]] && continue
            if kill -0 "$pid" 2>/dev/null; then
                alive+=("$pid")
            fi
        done

        (( ${#alive[@]} == 0 )) && break
        sleep 0.5
    done

    for pid in "${alive[@]}"; do
        warn "进程 $pid 未正常退出，发送 SIGKILL。"
        kill -9 "$pid" 2>/dev/null || true
    done
}

check_port_occupancy() {
    local port="$1"
    local resolved_port
    local -a pids=()
    local -a remaining=()

    resolved_port="$(resolve_port_path "$port")"
    ensure_port_detection_tools || true
    mapfile -t pids < <(port_pids "$resolved_port")

    if (( ${#pids[@]} == 0 )); then
        if ! wait_for_port_ready "$resolved_port"; then
            error "串口当前不可用或仍被锁定: $resolved_port"
            exit 1
        fi
        log "串口未被占用: $resolved_port"
        return 0
    fi

    warn "串口 $resolved_port 正被以下进程占用:"
    ps -o pid=,ppid=,stat=,comm=,args= -p "$(IFS=,; echo "${pids[*]}")" >&2 || true

    log "自动结束占用串口的进程后继续执行。"

    kill_port_processes "${pids[@]}"
    mapfile -t remaining < <(port_pids "$resolved_port")

    if (( ${#remaining[@]} > 0 )); then
        error "串口仍被占用: ${remaining[*]}"
        exit 1
    fi

    if ! wait_for_port_ready "$resolved_port"; then
        error "串口占用进程已退出，但串口仍未就绪: $resolved_port"
        exit 1
    fi

    log "串口占用已释放: $resolved_port"
}

needs_timing() {
    local arg
    for arg in "${IDF_ARGS[@]}"; do
        case "$arg" in
            build|flash|erase-flash|encrypted-flash|*-flash)
                return 0
                ;;
        esac
    done
    return 1
}

describe_timed_actions() {
    local has_build=0 has_flash=0 arg
    for arg in "${IDF_ARGS[@]}"; do
        case "$arg" in
            build)                              has_build=1 ;;
            flash|erase-flash|encrypted-flash|*-flash) has_flash=1 ;;
        esac
    done
    if [[ $has_build -eq 1 && $has_flash -eq 1 ]]; then
        echo "编译+烧录"
    elif [[ $has_build -eq 1 ]]; then
        echo "编译"
    elif [[ $has_flash -eq 1 ]]; then
        echo "烧录"
    fi
}

prepare_serial_args() {
    local selected_port=""
    local monitor_baud=""
    local flash_baud=""

    needs_serial_port || return 0

    if selected_port="$(get_port_from_args)"; then
        remove_port_from_args
        IDF_ARGS=(-p "$selected_port" "${IDF_ARGS[@]}")
        log "使用命令行传入串口: $selected_port"
    elif [[ -n "${ESPPORT:-}" ]]; then
        selected_port="$ESPPORT"
        IDF_ARGS=(-p "$selected_port" "${IDF_ARGS[@]}")
        log "使用 ESPPORT 指定串口: $selected_port"
    else
        selected_port="$(read_vscode_port)"
        IDF_ARGS=(-p "$selected_port" "${IDF_ARGS[@]}")
    fi

    ensure_port_exists "$selected_port"
    export ESPPORT="$selected_port"
    check_port_occupancy "$selected_port"

    if needs_flash_baud; then
        if flash_baud="$(get_baud_from_args)"; then
            remove_baud_from_args
            log "使用命令行传入烧录波特率: $flash_baud"
        else
            flash_baud="${EASY_IDF_FLASH_BAUD:-${ESPBAUD:-921600}}"
            log "烧录波特率: $flash_baud"
        fi
        IDF_ARGS=(-b "$flash_baud" "${IDF_ARGS[@]}")
        export ESPBAUD="$flash_baud"
    fi

    if contains_action monitor; then
        monitor_baud="${IDF_MONITOR_BAUD:-${MONITORBAUD:-115200}}"
        export IDF_MONITOR_BAUD="$monitor_baud"
        export MONITORBAUD="$monitor_baud"
        log "串口监视波特率: $monitor_baud"
    fi
}

normalize_args "$@"

log "项目路径: $PROJECT_DIR"
log "ESP-IDF 版本: $IDF_VERSION"
log "IDF_PATH: $IDF_PATH"
log "激活脚本: $ACTIVATE"
log "原始参数: $ARGS"

prepare_serial_args

log "idf.py 参数: $(format_command "${IDF_ARGS[@]}")"
log "开始执行 ESP-IDF 命令..."

_DO_TIMING=0
_TIME_START=0
if needs_timing; then
    _DO_TIMING=1
    _TIME_START=$(date +%s%3N)
fi

set +e +u +o pipefail
bash -c 'set +e +u +o pipefail; source "$1" && python3 "$2" "${@:3}"' bash "$ACTIVATE" "$IDF_PY" "${IDF_ARGS[@]}"
_EXIT_CODE=$?

if [[ "$_DO_TIMING" -eq 1 ]]; then
    _TIME_END=$(date +%s%3N)
    _ELAPSED_MS=$(( _TIME_END - _TIME_START ))
    _ELAPSED_SEC=$(( _ELAPSED_MS / 1000 ))
    _ELAPSED_FRAC=$(( (_ELAPSED_MS % 1000) / 10 ))
    _ACTION=$(describe_timed_actions)
    printf '[%s %s] %s 耗时: %d.%02d 秒\n' \
        "$SCRIPT_NAME" "$(log_time)" "$_ACTION" "$_ELAPSED_SEC" "$_ELAPSED_FRAC" >&2
fi

exit "$_EXIT_CODE"
