#!/bin/bash
set -euo pipefail
umask 077

# 构建时填入配置对应的官方依赖；target 注册入口负责解析实际安装卷。
NODE_APP=@NODE_APP@
NODE_BIN_DIR="/var/apps/$NODE_APP/target/bin"
NODE="$NODE_BIN_DIR/node"
UPSTREAM="$TRIM_APPDEST/upstream"
START_ENTRY="$TRIM_APPDEST/start.cjs"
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
    # 安装早期或日志目录损坏时，仍应把原因交给应用中心。
    printf '%s\n' "$*" > "$TRIM_TEMP_LOGFILE" || printf '%s\n' "$*" >&2
    if [ -d "$LOG_DIR" ]; then
        log "ERROR: $*" || true
    fi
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

# 安装必须提供新密码。配置时可保留原值，启动时只校验磁盘上的配置。
validated_settings() {
    local mode="$1" settings
    settings="$(read_settings)" || return
    printf '%s\n' "$settings" | jq -e --arg mode "$mode" '
        (env.wizard_port // "") as $port
        | (env.wizard_password // "") as $password
        | if $mode == "install" and ($password == "" or $port == "") then
              error("安装时必须设置服务端口和登录密码")
          elif $mode == "start" then .
          else
              (if $port != "" then .port = $port else . end)
              | (if $password != "" then .password = $password else . end)
              | .bindIp //= "0.0.0.0"
          end
        | if (.password | type) != "string" or (.password | length) < 8 or (.password | length) > 256
          then error("登录密码长度必须为 8–256 个字符") else . end
        | if (.port | tostring | test("^[1-9][0-9]{3,4}\\z")) then .port |= tonumber
          else error("服务端口必须为 1024–65535 的整数") end
        | if .port < 1024 or .port > 65535 then error("服务端口必须为 1024–65535 的整数") else . end
    '
}

save_settings() {
    local settings
    settings="$(validated_settings "$1")" || return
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
    settings="$(validated_settings start)" || return
    directories="$(jq -n '
        (env.TRIM_DATA_ACCESSIBLE_PATHS // "") | split(":") | map(select(length > 0))
    ')" || return

    settings="$(printf '%s\n' "$settings" | jq --argjson directories "$directories" '
        # 每次刷新飞牛授权，空列表也覆盖旧值，防止恢复已撤销的权限。
        .allowPublicDir = $directories
    ')" || return
    write_private_file "$SETTINGS_FILE" "$settings"
}

# 只检查本次启动追加的日志，忽略上次启动的成功或端口冲突记录。
startup_log_contains() {
    local offset="$1" message="$2"
    tail -c "+$offset" -- "$LOG_FILE" | grep -aE "startup - .*$message$" >/dev/null
}

# 上游先监听 HTTP，再初始化数据库。初始化完成后还需核对本实例的 ID。
probe_service() {
    local url="$1" id response
    [ -s "$DATA_DIR/serverInfo.json" ] || return 1
    id="$(jq -er '.serverId | strings | select(length > 0)' "$DATA_DIR/serverInfo.json")" || return 1
    response="$(curl --silent --noproxy '*' --max-time 1 --write-out ':%{http_code}' "$url/api/ipc/id")" || return 1
    [[ "$response" == *"$id:200" ]]
}

check_runtime() {
    local item
    [ -x "$NODE" ] && [ -f "$NODE" ] || fail "请安装或启用飞牛官方 Node.js 运行时 $NODE_APP，缺少 $NODE"
    for item in "$START_ENTRY" "$UPSTREAM"/{index.cjs,server/{index.js,nodejs.js,envPrepare.js,app.js},public/index.html}; do
        [ -f "$item" ] && [ -r "$item" ] || fail "程序文件缺失或不可读: $item"
    done
}

# 安装时确认适配层工具可用，避免写入配置后才发现依赖缺失。
check_install_dependencies() {
    local item

    for item in jq curl stat tail grep; do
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
    local attempt directory message port host log_offset

    if running; then
        return 0
    fi
    rm -f -- "$PID_FILE"
    # 启动时只检查目录，不重建官方目录或安装时创建的应用目录。
    for directory in "$DATA_DIR" "$LOG_DIR"; do
        [ -d "$directory" ] && [ -w "$directory" ] && [ -x "$directory" ] \
            || fail "应用目录不存在或不可写: $directory"
    done
    check_runtime
    message="$(update_authorized_directories 2>&1)" || fail "$message"
    port="$(jq -r '.port' "$SETTINGS_FILE")"
    host="$(jq -r '.bindIp // "127.0.0.1"' "$SETTINGS_FILE")"
    case "$host" in
        0.0.0.0) host=127.0.0.1 ;;
        ::) host='[::1]' ;;
        *:*) host="[$host]" ;;
    esac

    log "启动 Any Listen" || fail "无法写入服务日志: $LOG_FILE"
    log_offset="$(stat -c %s -- "$LOG_FILE")" || fail "无法读取服务日志: $LOG_FILE"
    # tail -c +N 从第 N 个字节开始，首字节编号为 1。
    log_offset=$((log_offset + 1))
    (
        cd -- "$UPSTREAM"
        # 避免继承的端口和监听地址覆盖 settings.json。
        unset wizard_password LOGIN_PWD ALLOW_PUBLIC_DIR PORT BIND_IP
        export NODE_ENV=production
        export CONFIG_PATH="$SETTINGS_FILE"
        export DATA_PATH="$DATA_DIR" LOG_PATH="$LOG_DIR"
        exec nohup "$NODE" "$START_ENTRY" \
            </dev/null >> "$LOG_FILE" 2>&1
    ) &
    PID=$!
    printf '%s\n' "$PID" > "$PID_FILE"

    for ((attempt = 0; attempt < 30; attempt++)); do
        if startup_log_contains "$log_offset" "App initialized successfully" \
            && probe_service "http://$host:$port" && running; then
            log "服务已就绪，PID $PID"
            return 0
        fi
        if ! check_process "$PID"; then
            break
        fi
        sleep 1
    done

    stop_app
    # 由上游实际绑定地址和端口，允许不同网卡使用相同端口。
    if startup_log_contains "$log_offset" "Port $port is already in use"; then
        fail "服务端口 $port 已被占用，请更换端口"
    fi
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
