# luci-app-online-upgrade

ImmortalWrt / OpenWrt LuCI 插件 —— 从 `openwrt-actions` 发布的 OTA 清单检查并升级固件。

![Screenshot](screenshot.png)

## 设计

插件不再搜索 GitHub Actions、Release HTML 或 GitHub API。构建侧在固定的 `ota-channel` Release 中为每台设备发布一个清单：

```text
https://github.com/<owner>/<repo>/releases/download/ota-channel/manifest-<设备名>.json
```

清单字段（`schema=1`）：`device`、`tag`、`run_id`、`build_ts`、`image`、`url`、`sha256`、`size`。插件只请求这一个固定文件，然后按清单里的 `url` 下载固件。

流程只有三段：

1. **check**：读取清单，比较本地 `/etc/firmware-build-info` 的 `run_id`（优先）或构建时间戳
2. **download**：下载到 `/tmp/firmware.bin.part`，校验大小、SHA256 与 `sysupgrade -T`，原子改名为 `/tmp/firmware.bin`
3. **flash**：按「保留配置」选项调用 `sysupgrade`（保留 = 不加 `-n`，不保留 = 加 `-n`）

## 功能

- 自动识别设备型号，读取对应设备的 OTA 清单
- 版本判断以 `run_id` 为准，避免「刚刷完同一构建又提示有新固件」
- 下载校验：文件大小、SHA256、`sysupgrade -T` 格式检查
- 保留配置交给 `sysupgrade` 自身，不再手工备份/恢复 UCI
- 同时支持 opkg（.ipk）与 apk（.apk）两种包格式

## 固件仓库要求

默认仓库为 [QC3284/immortalwrt-actions](https://github.com/QC3284/immortalwrt-actions)。构建侧需要：

- 成功构建后上传正式 Release，资产中包含 `*sysupgrade*.bin`（带不带时间戳均可）
- 运行 `script/gen-ota-manifest.py`，把 `manifest-<设备名>.json` 上传到固定 tag `ota-channel`
- OTA 清单 Release 不能被清理动作删除（工作流使用 `releases_keep_keyword: ota-channel` 保留）
- 设备名与 `/etc/board.json` 中 `model.id` 的规范化结果一致（逗号/空格/斜杠转下划线、转小写）

## 使用方法

1. 安装后，在 LuCI 菜单 **系统 → 在线升级** 进入
2. 点击 **检查更新**：读取固定清单并比较 `run_id`
3. 点击 **下载并升级**：下载、校验后自动刷写；也可以先下载，再点 **刷写已下载固件**
4. 勾选或取消 **保留配置**，由 `sysupgrade` 决定是否保留 `/etc/config`

> 固件升级后插件本身不一定会保留在系统中，需要重新安装；只有 `/etc/config/online-upgrade` 通过 `/lib/upgrade/keep.d` 保留。

## 编译

```bash
# 将本插件放到 openwrt/package/luci-app-online-upgrade/
cd openwrt
make package/luci-app-online-upgrade/compile V=s
```

仓库自带 GitHub Actions 工作流（`.github/workflows/build.yml`）：push 后先运行 shell 流程测试，再用 ImmortalWrt 23.05 与 25.12 两个 SDK 分别编译 .ipk 与 .apk，并发布到 Release。

## 手动安装

**opkg（ImmortalWrt 23.05 及更早）：**

```bash
opkg install luci-app-online-upgrade_2.1.0_all.ipk
```

**apk（ImmortalWrt 25.12+）：**

```bash
apk add --allow-untrusted luci-app-online-upgrade-2.1.0-r1.apk
```

## 依赖

- curl
- jsonfilter
- LuCI（luci-base）

## 配置

UCI 配置文件 `/etc/config/online-upgrade`：

```bash
config online-upgrade 'settings'
    option repo 'QC3284/immortalwrt-actions'   # GitHub 仓库 owner/repo
    option device ''                            # 留空自动检测，可手动指定设备名
```

`device` 为空时，`uci-defaults` 从 `/etc/board.json` 的 `model.id` 或 `/proc/device-tree/compatible` 自动写入。

## 工作原理

- **设备识别**：UCI `device` 优先，其次 `/etc/board.json` 的 `model.id`，最后回退 `/proc/device-tree/compatible`
- **获取清单**：`curl` 拉取 `ota-channel/manifest-<设备名>.json`，校验 `schema/device/tag/url/sha256/size` 后才使用
- **版本比较**：本地第 3 字段是非数字时才回退比较 12 位时间戳；`run_id` 相同即视为同一构建
- **download**：后台下载，进度写入 `/tmp/online-upgrade-status`；完成后校验大小、SHA256、`sysupgrade -T`
- **flash**：先 `sysupgrade -T` 再启动刷写；状态文件只写真实状态，页面不再按固定秒数伪造进度
- **锁**：`/tmp/online-upgrade.download.lock` 防止两个页面同时下载

## 许可证

GNU GENERAL PUBLIC LICENSE v2（GPL-2.0）
