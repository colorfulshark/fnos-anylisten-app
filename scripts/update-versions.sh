#!/bin/bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
VERSIONS_FILE="$ROOT/versions.conf"
WEB_REPO="any-listen/any-listen-web-server"
API="https://api.github.com/repos"
RAW="https://raw.githubusercontent.com"
declare -A versions=()

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

fetch() {
    curl -fsSL --proto '=https' --retry 2 --connect-timeout 15 --max-time 120 \
        "$1" -o "$WORK/$2" || die "下载失败: $1"
}

# 只接受构建脚本实际使用的发布附件及其 GitHub SHA256。
asset_sha256() {
    local digest
    digest="$(jq -er --arg name "$2" '.assets[] | select(.name == $name) | .digest' "$WORK/$1")" \
        || die "缺少发布附件或 SHA256: $2"
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "无效的 SHA256: $2"
    printf '%s\n' "${digest#sha256:}"
}

resolve_anylisten() {
    local tag commit native node
    printf '正在查询 Any Listen 最新稳定版及配套依赖…\n'
    fetch "$API/$WEB_REPO/releases/latest" web.json
    tag="$(jq -er '.tag_name' "$WORK/web.json")" || die '无法读取 Any Listen 发布标签'
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "无效的稳定版标签: $tag"
    versions[ANYLISTEN_VERSION]="${tag#v}"
    versions[ANYLISTEN_SHA256]="$(asset_sha256 web.json "any-listen-web-server_$tag.zip")"

    # 读取发布标签下实际启用的 Node.js 配置，忽略已注释的构建任务。
    fetch "$RAW/$WEB_REPO/$tag/.github/workflows/release.yml" release.yml
    node="$(rg '^[[:blank:]]*node-version:' "$WORK/release.yml")" || die '未找到 Node.js 构建版本'
    local node_pattern="^[[:blank:]]*node-version:[[:blank:]]*['\"]?([1-9][0-9]*)(\.[0-9]+){0,2}['\"]?[[:blank:]]*$"
    [[ "$node" =~ $node_pattern ]] || die "无法确定唯一的 Node.js 构建版本: $node"
    versions[NODE_VERSION]="${BASH_REMATCH[1]}"

    # Web 发行版锁定了 any-listen 子模块，原生库必须与该提交匹配。
    fetch "$API/$WEB_REPO/git/trees/$tag" tree.json
    commit="$(jq -er '.tree[] | select(.path == "any-listen" and .type == "commit") | .sha' "$WORK/tree.json")" \
        || die "未找到 $tag 对应的 any-listen 子模块"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "无效的子模块提交: $commit"
    fetch "$RAW/any-listen/any-listen/$commit/packages/shared/common/constants.ts" constants.ts
    native="$(rg '^export const NATIVE_VERSION\b' "$WORK/constants.ts")" || die '未找到原生库版本'
    [[ "$native" =~ ^export\ const\ NATIVE_VERSION[[:blank:]]*=[[:blank:]]*([0-9]+)\;?[[:blank:]]*$ ]] \
        || die "无法解析原生库版本: $native"
    native="v${BASH_REMATCH[1]}"
    versions[NATIVE_VERSION]="$native"
    fetch "$API/$WEB_REPO-native-lib/releases/tags/$native" native.json
    versions[NATIVE_SHA256]="$(asset_sha256 native.json "linux_x64_$native.tar.gz")"
}

resolve_fnpack() {
    local url digest
    printf '正在查询飞牛官方 fnpack 并计算 SHA256…\n'
    fetch 'https://developer.fnnas.com/docs/cli/fnpack' fnpack.html
    url="$(rg -ao 'https://static2\.fnnas\.com/fnpack/fnpack-[0-9]+\.[0-9]+\.[0-9]+-linux-amd64' "$WORK/fnpack.html" | sort -u)" \
        || die '未找到 fnpack Linux amd64 下载地址'
    [[ "$url" != *$'\n'* ]] || die '发现多个 fnpack 版本，无法确定下载地址'
    fetch "$url" fnpack
    # 防止把下载站返回的 HTML 错误页面当成可执行文件。
    [[ "$(head -c 4 "$WORK/fnpack")" == $'\x7fELF' ]] || die 'fnpack 不是有效的 ELF 文件'
    digest="$(sha256sum < "$WORK/fnpack")"
    versions[FNPACK_VERSION]="${url##*/fnpack-}"
    versions[FNPACK_VERSION]="${versions[FNPACK_VERSION]%-linux-amd64}"
    versions[FNPACK_SHA256]="${digest%% *}"
}

write_versions() {
    local line key prefix suffix newline
    local assignment='^([[:blank:]]*([A-Z_0-9]+)[[:blank:]]*=[[:blank:]]*)[^[:space:]]*([[:space:]]*)$'
    # 仅替换值，保留注释、缩进、行尾空白及原有换行方式。
    while true; do
        newline=$'\n'
        IFS= read -r line || { [[ -n "$line" ]] || break; newline=''; }
        if [[ ! "$line" =~ ^[[:space:]]*(#|$) ]]; then
            [[ "$line" =~ $assignment ]] || die "无法解析配置: $line"
            prefix="${BASH_REMATCH[1]}"
            key="${BASH_REMATCH[2]}"
            suffix="${BASH_REMATCH[3]}"
            [[ -n "${versions[$key]:-}" ]] || die "未知或重复的配置项: $key"
            line="$prefix${versions[$key]}$suffix"
            unset 'versions[$key]'
        fi
        printf '%s%s' "$line" "$newline"
    done < "$WORK/original" > "$WORK/updated"
    [[ ${#versions[@]} -eq 0 ]] || die "缺少配置项: ${!versions[*]}"

    cmp -s "$VERSIONS_FILE" "$WORK/original" || die '更新期间 versions.conf 已被修改，请重试'
    if cmp -s "$WORK/original" "$WORK/updated"; then
        printf 'versions.conf 已是最新版本。\n'
        return
    fi
    chmod --reference="$VERSIONS_FILE" "$WORK/updated"
    mv -- "$WORK/updated" "$VERSIONS_FILE"
    printf '已更新 versions.conf。\n'
}

main() {
    local tool
    [[ $# -eq 0 ]] || die "用法: bash scripts/update-versions.sh"
    for tool in curl jq rg sha256sum; do
        command -v "$tool" >/dev/null || die "缺少工具: $tool"
    done
    WORK="$(mktemp -d "$ROOT/.update-versions.XXXXXX")"
    trap 'rm -rf -- "$WORK"' EXIT
    cp -- "$VERSIONS_FILE" "$WORK/original"
    resolve_anylisten
    resolve_fnpack
    printf 'Any Listen %s，原生库 %s，Node.js %s，fnpack %s\n' \
        "${versions[ANYLISTEN_VERSION]}" "${versions[NATIVE_VERSION]}" \
        "${versions[NODE_VERSION]}" "${versions[FNPACK_VERSION]}"
    write_versions
}

main "$@"
