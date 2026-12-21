#!/bin/bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
CACHE="${ANYLISTEN_CACHE:-$ROOT/.cache}"
BUILD_DIR="$ROOT/build"
DIST_DIR="$ROOT/dist"
PACKAGE_SOURCE="$ROOT/fnos/anylisten/."
VERSIONS_FILE="$ROOT/versions.conf"
STAGE_TEMPLATE="$BUILD_DIR/package.XXXXXX"
OFFLINE_MODE="${OFFLINE:-0}"

# 缓存规范化、版本解析和暂存目录创建后，分别初始化依赖这些信息的路径。
initialize_cache_paths() {
    CACHE="$(cd -- "$CACHE" && pwd -P)"
}

initialize_release_paths() {
    UPSTREAM_ARCHIVE_FILE="$CACHE/$UPSTREAM_ARCHIVE"
    local suffix=''
    if [[ "$ACTION" == debug ]]; then
        suffix='-debug'
    fi
    PACKAGE_NAME="anylisten-$VERSION-x86$suffix.fpk"
    PACKAGE_FILE="$DIST_DIR/$PACKAGE_NAME"
    PACKAGE_CHECKSUM_FILE="$PACKAGE_FILE.sha256"
}

initialize_fnpack_paths() {
    FNPACK_ARCHIVE="fnpack-$FNPACK_VERSION-linux-amd64"
    FNPACK_URL="https://static2.fnnas.com/fnpack/$FNPACK_ARCHIVE"
    FNPACK_EXECUTABLE="$CACHE/$FNPACK_ARCHIVE"
}

initialize_package_paths() {
    STAGE_CMD_DIR="$STAGE/cmd"
    STAGE_COMMON_FILE="$STAGE_CMD_DIR/common.sh"
    STAGE_MANIFEST_FILE="$STAGE/manifest"
    STAGE_UPSTREAM_DIR="$STAGE/app/upstream"
    STAGE_PACKAGE_FILE="$STAGE/anylisten.fpk"
    PACKAGE_JSON_FILES=(
        "$STAGE/config/privilege"
        "$STAGE/config/resource"
        "$STAGE/app/ui/config"
        "$STAGE/wizard/install"
        "$STAGE/wizard/config"
        "$STAGE/wizard/uninstall"
    )
}

initialize_native_paths() {
    NATIVE_ARCHIVE_FILE="$CACHE/$NATIVE_ARCHIVE"
    NATIVE_DIR="$STAGE_UPSTREAM_DIR/native/$NATIVE_NAME"
    NATIVE_LIBRARY_FILE="$NATIVE_DIR/better_sqlite3.node"
}

usage() {
    cat <<'EOF'
用法: bash scripts/build.sh [debug|release|cert-status|cert-import]
组件版本及 SHA256 统一读取根目录 versions.conf。
设置 OFFLINE=1 可使用缓存离线构建。
debug 默认构建无签名调试包，release 使用 fnpack 已导入的开发者证书签名。
cert-status 查看本地证书状态，cert-import 从 CERT_DIR 导入私钥和证书。
CERT_DIR 默认为 ~/.config/fnos/signing。
EOF
}

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

parse_args() {
    [ "$#" -le 1 ] || die '只能指定一个操作'
    ACTION="${1-debug}"
    case "$ACTION" in
        debug|release|cert-status|cert-import) ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "未知操作: $ACTION" ;;
    esac

    case "$OFFLINE_MODE" in
        0|1) ;;
        *) die 'OFFLINE 必须为 0 或 1' ;;
    esac
}

prepare_workspace() {
    local tool
    local -a tools=(curl sha256sum)
    if [[ "$ACTION" == debug || "$ACTION" == release ]]; then
        tools+=(unzip tar rg find jq)
        mkdir -p -- "$BUILD_DIR" "$DIST_DIR"
    fi
    for tool in "${tools[@]}"; do
        if ! command -v "$tool" >/dev/null; then
            die "构建工具缺失: $tool"
        fi
    done

    mkdir -p -- "$CACHE"
    initialize_cache_paths
}

# 只下载配置指定的文件，已有缓存由 fetch_verified 重新校验。
fetch_file() {
    local name="$1" url="$2"
    local target partial_file

    target="$CACHE/$name"
    partial_file="$target.part"

    if [ -f "$target" ]; then
        printf '使用本地缓存: %s\n' "$name"
        return
    fi

    if [ "$OFFLINE_MODE" = 1 ]; then
        die "离线缓存缺少 $name"
    fi

    printf '正在下载: %s\n' "$name"
    curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 \
        "$url" -o "$partial_file"
    mv -- "$partial_file" "$target"
}

fetch_verified() {
    local name="$1" url="$2" expected_sha256="$3"
    local actual_sha256 archive_file

    if [[ ! "$expected_sha256" =~ ^[0-9a-fA-F]{64}$ ]]; then
        die "缺少有效的 SHA256: $name"
    fi

    fetch_file "$name" "$url"
    archive_file="$CACHE/$name"
    actual_sha256="$(sha256sum < "$archive_file")"
    actual_sha256="${actual_sha256%% *}"
    if [ "$actual_sha256" != "$expected_sha256" ]; then
        die "SHA256 校验失败: $name；请清理该缓存后重试"
    fi
    printf 'SHA256 校验通过: %s\n' "$name"
}

# 文本处理函数通过 REPLY 返回结果，避免命令替换丢失末尾换行。
trim_whitespace() {
    REPLY="${1#"${1%%[![:space:]]*}"}"
    REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
}

read_text_file() {
    local path="$1"

    # 哨兵保留原文件末尾换行；统一 CRLF 和 CR 为 LF。
    REPLY="$(cat -- "$path" && printf '.')" || die "无法读取文件: $path"
    REPLY="${REPLY%.}"
    REPLY="${REPLY//$'\r\n'/$'\n'}"
    REPLY="${REPLY//$'\r'/$'\n'}"
}

read_versions() {
    local line key value number=0 missing=''
    local version_pattern='[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?'
    local -a required=(
        ANYLISTEN_VERSION ANYLISTEN_SHA256 NATIVE_VERSION NATIVE_SHA256
        FNPACK_VERSION FNPACK_SHA256 NODE_VERSION
    )
    local -A values=() patterns=(
        [ANYLISTEN_VERSION]="$version_pattern"
        [NATIVE_VERSION]='v[0-9]+'
        [FNPACK_VERSION]='[0-9]+\.[0-9]+\.[0-9]+'
        [NODE_VERSION]='[1-9][0-9]*(\.[0-9]+){0,2}'
    )

    read_text_file "$VERSIONS_FILE"
    # 配置只作为文本解析，不 source、不展开变量或执行命令。
    while IFS= read -r line; do
        number=$((number + 1))
        trim_whitespace "$line"
        line="$REPLY"
        [[ -z "$line" || "$line" == \#* ]] && continue
        trim_whitespace "${line%%=*}"
        key="$REPLY"
        case "$key" in
            ANYLISTEN_VERSION|ANYLISTEN_SHA256|NATIVE_VERSION|NATIVE_SHA256|FNPACK_VERSION|FNPACK_SHA256|NODE_VERSION)
                [[ "$line" == *=* ]] || die "$VERSIONS_FILE:$number: 无效配置项 $key"
                ;;
            *) die "$VERSIONS_FILE:$number: 无效配置项 $key" ;;
        esac
        [[ ! -v values[$key] ]] || die "$VERSIONS_FILE:$number: 重复配置项 $key"
        trim_whitespace "${line#*=}"
        [[ -n "$REPLY" ]] || die "$VERSIONS_FILE:$number: 配置项 $key 不能为空"
        values[$key]="$REPLY"
    done <<< "$REPLY"

    for key in "${required[@]}"; do
        if [[ ! -v values[$key] ]]; then
            missing+="${missing:+, }$key"
        fi
    done
    [[ -z "$missing" ]] || die "缺少配置项: $missing"
    for key in "${!patterns[@]}"; do
        value="${values[$key]}"
        [[ "$value" =~ ^${patterns[$key]}$ ]] || die "无效的 $key: $value"
    done
    for key in "${required[@]}"; do
        if [[ "$key" == *_SHA256 ]]; then
            value="${values[$key]}"
            [[ "$value" =~ ^[0-9a-fA-F]{64}$ ]] || die "无效的 $key，需要 64 位十六进制 SHA256"
            values[$key]="${value,,}"
        fi
    done

    VERSION="${values[ANYLISTEN_VERSION]}"
    UPSTREAM_SHA256="${values[ANYLISTEN_SHA256]}"
    NATIVE_VERSION="${values[NATIVE_VERSION]}"
    NATIVE_SHA256="${values[NATIVE_SHA256]}"
    FNPACK_VERSION="${values[FNPACK_VERSION]}"
    FNPACK_SHA256="${values[FNPACK_SHA256]}"
    NODE_SPEC="${values[NODE_VERSION]}"
}

initialize_build_metadata() {
    NODE_APP="nodejs_v${NODE_SPEC%%.*}"

    UPSTREAM_TAG="v$VERSION"
    UPSTREAM_ARCHIVE="any-listen-web-server_$UPSTREAM_TAG.zip"
    UPSTREAM_URL="https://github.com/any-listen/any-listen-web-server/releases/download/$UPSTREAM_TAG/$UPSTREAM_ARCHIVE"
    initialize_release_paths

    printf 'Node.js 配置要求: %s；飞牛官方依赖: %s\n' \
        "$NODE_SPEC" "$NODE_APP"
}

replace_placeholders() {
    local remaining="$1" result='' token replacement
    local pattern='@(VERSION|UPSTREAM_TAG|NODE_APP|NODE_SPEC)@'
    if [ "$#" -eq 3 ]; then
        pattern='@(VERSION|UPSTREAM_TAG|NODE_APP|NODE_SPEC|DESC|CHANGELOG)@'
    fi

    # 仅扫描原始文本，替换结果不再递归解释为占位符。
    while [[ "$remaining" =~ $pattern ]]; do
        token="${BASH_REMATCH[0]}"
        case "$token" in
            @VERSION@) replacement="$VERSION" ;;
            @UPSTREAM_TAG@) replacement="$UPSTREAM_TAG" ;;
            @NODE_APP@) replacement="$NODE_APP" ;;
            @NODE_SPEC@) replacement="$NODE_SPEC" ;;
            @DESC@) replacement="$2" ;;
            @CHANGELOG@) replacement="$3" ;;
        esac
        result+="${remaining%%"$token"*}$replacement"
        remaining="${remaining#*"$token"}"
    done
    REPLY="$result$remaining"
}

render_copy() {
    local path="$1" content

    read_text_file "$path"
    content="$REPLY"
    while [[ "$content" == *$'\n' ]]; do
        content="${content%$'\n'}"
    done
    trim_whitespace "$content"
    [[ -n "$REPLY" ]] || die "文案文件内容为空: $path"
    replace_placeholders "$content"
    # fnpack 用反引号保护分号和井号，文案本身的特殊字符转为 HTML 实体。
    REPLY="${REPLY//&/'&amp;'}"
    REPLY="${REPLY//</'&lt;'}"
    REPLY="${REPLY//>/'&gt;'}"
    REPLY="${REPLY//\"/'&quot;'}"
    REPLY="${REPLY//\'/'&#x27;'}"
    REPLY="${REPLY//\`/'&#96;'}"
    REPLY="${REPLY//$'\n'/'<br>'}"
    REPLY="\`$REPLY\`"
}

render_package_metadata() {
    local description changelog

    render_copy "$ROOT/desc.txt"
    description="$REPLY"
    render_copy "$ROOT/changelog.txt"
    changelog="$REPLY"
    read_text_file "$STAGE_MANIFEST_FILE"
    replace_placeholders "$REPLY" "$description" "$changelog"
    printf '%s' "$REPLY" > "$STAGE_MANIFEST_FILE"

    # 共用辅助文件只需替换生命周期脚本使用的官方依赖名称。
    read_text_file "$STAGE_COMMON_FILE"
    printf '%s' "${REPLY//@NODE_APP@/"$NODE_APP"}" > "$STAGE_COMMON_FILE"
}

download_upstream() {
    printf '构建 Any Listen %s\n' "$VERSION"
    fetch_verified "$UPSTREAM_ARCHIVE" "$UPSTREAM_URL" "$UPSTREAM_SHA256"
}

download_fnpack() {
    printf '使用 fnpack: %s\n' "$FNPACK_VERSION"
    fetch_verified "$FNPACK_ARCHIVE" "$FNPACK_URL" "$FNPACK_SHA256"
    chmod +x "$FNPACK_EXECUTABLE"
}

import_certificate() {
    local dir="${CERT_DIR:-$HOME/.config/fnos/signing}"
    local key="$dir/developer.key" cert="$dir/developer.crt"

    [[ -f "$key" && -r "$key" ]] || die "私钥不存在或不可读: $key"
    [[ -f "$cert" && -r "$cert" ]] || die "证书不存在或不可读: $cert"

    # 仅传递文件路径，由 fnpack 校验配对关系并管理本地签名文件。
    umask 077
    "$FNPACK_EXECUTABLE" cert import -key "$key" -crt "$cert"
}

# 检查隐藏文件和被 Git 忽略的文件。软链接可能指向打包目录以外。
reject_sensitive_files() {
    local found
    found="$(find "$1" \( -type l -o -iname '*.key' -o -iname '*.pem' \
        -o -iname '*.p12' -o -iname '*.pfx' -o -iname '*.csr' -o -iname '*.crt' \
        -o -iname '*.env' -o -iname '.env.*' -o -iname 'id_rsa' -o -iname 'id_ed25519' \) \
        -print -quit)"
    [[ -z "$found" ]] || die "打包目录存在敏感文件或符号链接: $found"
}

prepare_package() {
    local item

    STAGE="$(mktemp -d "$STAGE_TEMPLATE")"
    trap 'rm -rf -- "$STAGE"' EXIT
    initialize_package_paths
    reject_sensitive_files "$PACKAGE_SOURCE"
    # 仅复制发布所需的适配文件，避免夹带编辑器备份和本地配置。
    (
        cd -- "$PACKAGE_SOURCE"
        cp --parents -- manifest ICON.PNG ICON_256.PNG config/{privilege,resource} \
            wizard/{install,config,uninstall} app/ui/config app/ui/images/icon_{64,256}.png \
            app/start.cjs cmd/{common.sh,main} cmd/{install,config,upgrade,uninstall}_{init,callback} \
            "$STAGE"
    )

    # 文案与版本信息仅写入暂存文件，不修改适配模板。
    render_package_metadata

    mkdir -p -- "$STAGE_UPSTREAM_DIR"
    unzip -q "$UPSTREAM_ARCHIVE_FILE" -d "$STAGE_UPSTREAM_DIR"

    # 解压后确认上游必要文件齐全，避免将缺失文件的程序打包。
    for item in index.cjs server/index.js server/nodejs.js public/index.html; do
        [ -f "$STAGE_UPSTREAM_DIR/$item" ] || die "上游归档缺少程序文件: $item"
    done
}

install_native_library() {
    # 当前 FPK 目标为 fnOS x86，原生库选择不依赖构建机平台或 Node.js。
    NATIVE_NAME="linux_x64_$NATIVE_VERSION"
    NATIVE_ARCHIVE="$NATIVE_NAME.tar.gz"
    NATIVE_URL="https://github.com/any-listen/any-listen-web-server-native-lib/releases/download/$NATIVE_VERSION/$NATIVE_ARCHIVE"
    fetch_verified "$NATIVE_ARCHIVE" "$NATIVE_URL" "$NATIVE_SHA256"
    initialize_native_paths
    mkdir -p -- "$NATIVE_DIR"
    tar -xzf "$NATIVE_ARCHIVE_FILE" -C "$NATIVE_DIR"
    [ -f "$NATIVE_LIBRARY_FILE" ] \
        || die '官方原生库归档缺少 better_sqlite3.node；实际加载在测试机验证'
}

validate_package() {
    local script json scan_status

    reject_sensitive_files "$STAGE"
    find "$STAGE_CMD_DIR" -type f -exec chmod 755 {} +
    for script in "$STAGE_CMD_DIR"/*; do
        bash -n "$script"
    done
    for json in "${PACKAGE_JSON_FILES[@]}"; do
        # 必须且只能包含一个 JSON 值，拒绝空文件和多个顶层值。
        jq -es 'length == 1' "$json" > /dev/null || die "JSON 配置无效: $json"
    done

    if rg -n '@(VERSION|UPSTREAM_TAG|NODE_APP|NODE_SPEC|DESC|CHANGELOG)@' \
        "$STAGE_MANIFEST_FILE" "$STAGE_CMD_DIR"; then
        die '安装包中存在未替换的构建占位符'
    fi

    # 按实际目录匹配字面量路径，同时区分“无匹配”和扫描失败。
    if LC_ALL=C rg --hidden --no-ignore -a -l -F -e "$ROOT/" -e "$CACHE/" -e "$STAGE/" "$STAGE"; then
        die '包内存在开发环境绝对路径'
    else
        scan_status=$?
        if [ "$scan_status" -ne 1 ]; then
            die '无法完成安装包路径检查'
        fi
    fi
}

build_fpk() {
    local help
    local -a args=(build)

    # 旧版 fnpack 只支持无签名打包，新版默认签名。签名失败时禁止降级。
    help="$("$FNPACK_EXECUTABLE" build --help 2>&1)" || die "$help"
    if [ "$ACTION" = release ]; then
        [[ "$help" == *--nosign* ]] || die '当前 fnpack 不支持签名，请更新 fnpack'
        printf '使用 fnpack 已导入的开发者证书签名\n'
    else
        [[ "$help" != *--nosign* ]] || args+=(--nosign)
        printf '构建无签名包，仅用于本地调试\n'
    fi

    (
        cd -- "$STAGE"
        "$FNPACK_EXECUTABLE" "${args[@]}"
    )
    cp -- "$STAGE_PACKAGE_FILE" "$PACKAGE_FILE"
    (
        cd -- "$DIST_DIR"
        sha256sum "$PACKAGE_NAME" > "$PACKAGE_CHECKSUM_FILE"
    )
    printf '安装包: %s\n' "$PACKAGE_FILE"
}

# 大写变量保存跨阶段共享的路径和构建元数据，临时变量使用 local。
main() {
    parse_args "$@"
    prepare_workspace
    read_versions
    initialize_fnpack_paths
    download_fnpack
    # 证书操作不下载应用组件，也不创建安装包。
    case "$ACTION" in
        cert-status) "$FNPACK_EXECUTABLE" cert status; return ;;
        cert-import) import_certificate; return ;;
    esac

    initialize_build_metadata
    download_upstream
    prepare_package
    install_native_library
    validate_package
    build_fpk
}

main "$@"
