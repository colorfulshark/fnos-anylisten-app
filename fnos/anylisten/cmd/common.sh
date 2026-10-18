#!/bin/bash
set -euo pipefail
umask 077

# 构建时填入配置对应的官方依赖；target 注册入口负责解析实际安装卷。
NODE_APP=@NODE_APP@
NODE_BIN_DIR="/var/apps/$NODE_APP/target/bin"
NODE="$NODE_BIN_DIR/node"
UPSTREAM="$TRIM_APPDEST/upstream"
UPSTREAM_ENTRY="$UPSTREAM/index.cjs"
SETTINGS_FILE="$TRIM_PKGETC/settings.json"
DATA_DIR="$TRIM_PKGVAR/data"
PID_FILE="$TRIM_PKGVAR/anylisten.pid"
LOG_DIR="$TRIM_PKGVAR/logs"
LOG_FILE="$LOG_DIR/service.log"

export PATH="$NODE_BIN_DIR:$PATH"

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

fail() {
    log "ERROR: $*"
    printf '%s\n' "$*" > "$TRIM_TEMP_LOGFILE"
    exit 1
}

# 向导和上游共用同一份配置，所有上游选项均保存在顶层。
read_settings() {
    if [ -e "$SETTINGS_FILE" ]; then
        # 拒绝空文件、多个 JSON 值和非对象配置，避免意外覆盖已有数据。
        jq -es '
            if length == 1 and (.[0] | type) == "object" then .[0]
            else error("settings.json 必须包含一个 JSON 对象") end
        ' "$SETTINGS_FILE"
    else
        printf '{}\n'
    fi
}

read_service_port() {
    local settings

    settings="$(read_settings)" || return
    printf '%s\n' "$settings" | jq -r '.port'
}

write_private_file() (
    local destination="$1" contents="$2" temporary_file

    # 子 Shell 隔离清理 trap，避免服务进程继承配置临时文件的清理逻辑。
    # 同目录创建私有临时文件并原子替换，失败时不覆盖原配置。
    temporary_file="$(mktemp -- "$destination.tmp.XXXXXX")" || return
    trap 'rm -f -- "$temporary_file"' EXIT
    printf '%s\n' "$contents" > "$temporary_file" || return
    chmod 600 -- "$temporary_file" || return
    mv -f -- "$temporary_file" "$destination"
)

save_settings() {
    local settings

    settings="$(read_settings)" || return
    # 从环境读取密码，通过标准输入传递配置，不把密码放入 jq 命令行。
    settings="$(printf '%s\n' "$settings" | jq '
        (env.wizard_port // "") as $port
        | (env.wizard_password // "") as $password
        | if $port != "" then .port = ($port | tonumber)
          elif .port == null then .port = (env.TRIM_SERVICE_PORT | tonumber)
          else . end
        # 向导密码留空时保留旧密码，同时保留未被向导管理的字段。
        | if $password != "" then .password = $password else . end
        # 新安装默认监听所有网卡，已有的自定义监听地址保持不变。
        | .bindIp //= "0.0.0.0"
    ')" || return
    write_private_file "$SETTINGS_FILE" "$settings"
}

# 按目录集合比较，忽略顺序、重复项和空项，不解析或改写路径。
# 返回值：0 一致，1 不一致，2 配置读取或解析失败。
authorized_directories_match() {
    local settings matches

    settings="$(read_settings)" || return 2
    matches="$(printf '%s\n' "$settings" | jq -r '
        (env.TRIM_DATA_ACCESSIBLE_PATHS // ""
            | split(":") | map(select(length > 0)) | unique) as $directories
        | (if .allowPublicDir == null then [] else .allowPublicDir end)
        | if type != "array" then
            error("allowPublicDir 必须是目录字符串数组")
          elif any(.[]; type != "string") then
            error("allowPublicDir 必须是目录字符串数组")
          else
            (map(select(length > 0)) | unique) == $directories
          end
    ')" || return 2

    [ "$matches" = true ]
}

update_authorized_directories() {
    local settings directories

    # 显式传递失败状态，确保调用方在条件判断中执行函数时也不会继续写入。
    settings="$(read_settings)" || return
    directories="$(jq -n '
        (env.TRIM_DATA_ACCESSIBLE_PATHS // "") | split(":") | map(select(length > 0))
    ')" || return

    settings="$(printf '%s\n' "$settings" | jq --argjson directories "$directories" '
        # 每次刷新飞牛授权，空列表也覆盖旧值，防止恢复已撤销的权限。
        .allowPublicDir = $directories
    ')" || return
    write_private_file "$SETTINGS_FILE" "$settings"
}

probe_service() {
    local port status

    port="$(read_service_port)" || return
    # 直接访问本机，不使用宿主代理；只有 HTTP 200 才算服务就绪。
    status="$(curl --silent --noproxy '*' --max-time 1 --output /dev/null \
        --write-out '%{http_code}' "http://127.0.0.1:$port/")" || return 1
    [ "$status" = 200 ]
}

# 安装时确认适配层工具可用，避免写入配置后才发现依赖缺失。
check_install_dependencies() {
    local item

    for item in jq curl; do
        command -v "$item" >/dev/null || fail "缺少配置适配工具: $item"
    done
}

check_process() {
    kill -0 "$1" 2>/dev/null
}

# 按 fnOS 官方示例检查 PID，并清理失效记录。
running() {
    [ -f "$PID_FILE" ] || return 1
    read -r PID < "$PID_FILE" || PID=
    if [[ "$PID" =~ ^[1-9][0-9]*$ ]] && check_process "$PID"; then
        return 0
    fi
    rm -f -- "$PID_FILE"
    return 1
}

start_app() {
    local attempt directory message

    if running; then
        return 0
    fi
    rm -f -- "$PID_FILE"
    # 启动时只检查目录，不重建官方目录或安装时创建的应用目录。
    for directory in "$DATA_DIR" "$LOG_DIR"; do
        [ -d "$directory" ] && [ -w "$directory" ] && [ -x "$directory" ] \
            || fail "应用目录不存在或不可写: $directory"
    done
    message="$(update_authorized_directories 2>&1)" || fail "$message"

    log "启动 Any Listen"
    (
        cd -- "$UPSTREAM"
        # 避免继承的端口和监听地址覆盖 settings.json。
        unset wizard_password LOGIN_PWD ALLOW_PUBLIC_DIR PORT BIND_IP
        export NODE_ENV=production
        export CONFIG_PATH="$SETTINGS_FILE"
        export DATA_PATH="$DATA_DIR" LOG_PATH="$LOG_DIR"
        exec nohup "$NODE" "$UPSTREAM_ENTRY" \
            </dev/null >> "$LOG_FILE" 2>&1
    ) &
    PID=$!
    printf '%s\n' "$PID" > "$PID_FILE"

    for ((attempt = 0; attempt < 30; attempt++)); do
        if running && probe_service; then
            log "服务已就绪，PID $PID"
            return 0
        fi
        if ! check_process "$PID"; then
            break
        fi
        sleep 1
    done

    stop_app
    fail "Any Listen 启动失败，请查看 $LOG_FILE"
}

stop_app() {
    local attempt

    if ! running; then
        rm -f -- "$PID_FILE"
        return 0
    fi

    log "停止 Any Listen，PID $PID"
    kill -TERM "$PID" 2>/dev/null || true
    for ((attempt = 0; attempt < 10; attempt++)); do
        if ! check_process "$PID"; then
            rm -f -- "$PID_FILE"
            return 0
        fi
        sleep 1
    done

    # 按官方示例，正常退出超时后强制停止并清理 PID 文件。
    if check_process "$PID"; then
        kill -KILL "$PID" 2>/dev/null || true
    fi
    rm -f -- "$PID_FILE"
}

restart_app() {
    if running; then
        stop_app
        start_app
    fi
}
