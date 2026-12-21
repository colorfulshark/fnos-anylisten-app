# Any Listen for fnOS

将 [Any Listen Web Server](https://github.com/any-listen/any-listen-web-server) 官方发行包打包为飞牛原生应用，使用飞牛官方 Node.js 运行，无需 Docker。支持 x86_64，要求 fnOS 1.2.0701 及以上。

## 构建

构建机需安装 Bash 4 及以上、GNU Make、curl、unzip、tar、sha256sum、ripgrep 和 jq。

组件版本及 SHA256 在 `versions.conf` 中统一配置；应用描述和更新说明分别在 `desc.txt`、`changelog.txt` 中维护。

```sh
make                # 默认执行 make debug
make debug          # 构建无签名调试包
make release        # 使用 fnpack 已导入的开发者证书签名
make cert-status    # 查看本地证书状态、有效期和文件位置
make cert-import    # 导入开发者私钥和证书
make update         # 联网更新 versions.conf 中的组件版本和 SHA256
make OFFLINE=1      # 使用已有缓存离线构建
make clean          # 清理构建产物和下载缓存
```

如需构建 Any Listen 最新稳定版，先运行 `make update`，成功后再运行 `make`。更新命令会同步匹配的原生库版本、上游构建使用的 Node.js 主版本和飞牛官方发布的 fnpack 版本。更新失败时，`versions.conf` 保持不变。

安装包和校验文件输出到 `dist/`。调试包名为 `anylisten-<版本>-x86-debug.fpk`，签名包名为 `anylisten-<版本>-x86.fpk`。下载缓存保存在 `.cache/`，可通过 `ANYLISTEN_CACHE` 指定其他目录。

## 签名与发布

日常调试只需运行 `make`，无签名包不能提交上架。正式发布前，先用 `make cert-status` 查看当前用户的 fnpack 证书。已有有效证书时，直接运行 `make release` 即可。签名失败会终止构建。

首次申请请按[飞牛应用签名指南](https://developer.fnnas.com/docs/quick-started/app-signing/)在仓库外的独立目录生成私钥和证书请求。只向开发者中心上传 `developer.csr`。下载签发的证书后，将 `developer.crt` 和配套私钥 `developer.key` 放在同一目录。

默认导入目录为 `~/.config/fnos/signing`。准备好文件后执行以下命令。

```sh
chmod 700 "$HOME/.config/fnos/signing"
chmod 600 "$HOME/.config/fnos/signing/developer.key"
make cert-import
make cert-status
make release
```

已有签名文件时，可直接指定所在目录，无需复制到默认目录。更换证书后，使用对应的私钥和新证书重新导入。

```sh
make cert-import CERT_DIR="$HOME/My Certificates/fnOS"
```

两个证书命令都会按 `versions.conf` 校验 fnpack。首次使用会下载缺失的 fnpack，缓存就绪后可加 `OFFLINE=1`。导入会更新当前用户的 fnpack 签名配置，其他使用同一配置的项目也会受影响。本地状态不反映平台是否已注销证书。

请加密备份私钥，避免将签名文件放入仓库或应用目录。构建只复制指定的适配文件，检测到签名文件、环境配置文件或符号链接时会中止。私钥泄露时，请立即在开发者中心注销证书并使用新私钥重新申请。

## 安装

1. 在飞牛应用中心启用手动安装，上传 `dist/` 中对应的 FPK。仅在本地测试时使用带 `-debug` 后缀的包。
2. 按提示安装或启用所需的官方 Node.js 运行时，版本见 `versions.conf`。
3. 设置服务端口（默认 `9500`）和登录密码（8–256 个字符），完成安装。

升级时通过应用中心上传新版本安装包，配置和用户数据会保留。卸载默认保留数据，选择“永久删除”才会清理。

## 使用

从飞牛桌面或应用中心打开 **Any Listen**，输入安装时设置的密码登录。

播放本地音乐前，在应用设置的**访问权限**中授权音乐目录，再在 Any Listen 列表菜单中添加本地歌曲。文件选择器中的目录需双击进入。

端口和密码可在应用的**运行设置**中修改，密码留空则保持原密码；提交后，运行中的服务会自动重启。
