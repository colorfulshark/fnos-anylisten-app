.DEFAULT_GOAL := build

# 组件版本统一维护在 versions.conf 中。
OFFLINE ?= 0
export OFFLINE ANYLISTEN_CACHE

.PHONY: build update clean help

build:
	bash scripts/build.sh

update:
	bash scripts/update-versions.sh

# 清理项目内的构建产物和默认下载缓存。
clean:
	rm -rf -- build dist .cache

help:
	@printf '%s\n' \
		'make                          按 versions.conf 构建固定版本' \
		'make OFFLINE=1                使用缓存离线构建' \
		'make ANYLISTEN_CACHE="目录"    指定下载缓存目录' \
		'make update                   更新 versions.conf 中的组件版本和 SHA256' \
		'make clean                    清理 build/、dist/ 和 .cache/'
