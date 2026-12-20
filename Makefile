.DEFAULT_GOAL := debug

# 组件版本统一维护在 versions.conf 中。
OFFLINE ?= 0
export OFFLINE ANYLISTEN_CACHE CERT_DIR

.PHONY: debug release build cert-status cert-import update clean help

debug release cert-status cert-import:
	bash scripts/build.sh $@

# 兼容原有构建命令。
build: debug

update:
	bash scripts/update-versions.sh

# 清理项目内的构建产物和默认下载缓存。
clean:
	rm -rf -- build dist .cache

help:
	@printf '%s\n' \
		'make 或 make debug            构建无签名调试包（默认）' \
		'make release                  使用 fnpack 已导入的开发者证书签名' \
		'make cert-status              查看 fnpack 的本地证书状态和有效期' \
		'make cert-import              从 ~/.config/fnos/signing 导入私钥和证书' \
		'make cert-import CERT_DIR="目录"  从指定目录导入私钥和证书' \
		'make OFFLINE=1                使用缓存离线构建' \
		'make ANYLISTEN_CACHE="目录"    指定下载缓存目录' \
		'make update                   更新 versions.conf 中的组件版本和 SHA256' \
		'make clean                    清理 build/、dist/ 和 .cache/'
