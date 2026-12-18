# MacAppUpdater

[English](README.md) · 简体中文

MacAppUpdater 为 macOS 15 及以上、可由当前用户写入的独立发行 App 提供签名 ZIP 更新。Swift Package 包含 `MacAppUpdater` 库和 `MacAppUpdaterHelper` 可执行文件，无第三方依赖。Helper 只在安装或恢复时启动，不注册登录项、LaunchAgent 或 LaunchDaemon。

想先跑一次升级？[MacAppUpdaterLab](Examples/MacAppUpdaterLab/README.zh-CN.md) 可以在本机用临时密钥验证正常安装和失败回滚。App 与更新存储目录必须位于同一文件系统。

## 接入

在宿主的 Package.swift 中添加依赖 `.package(url: "https://github.com/vczyh/mac-app-updater.git", from: "0.2.0")`，并在 App target 依赖中添加 `.product(name: "MacAppUpdater", package: "mac-app-updater")`。在 Info.plist 配置以下字段。

| 字段 | 用途 |
| --- | --- |
| MacAppUpdaterPublicKey | 必需。Base64 编码的 32 字节 Ed25519 公钥，缺失时关闭更新 |
| MacAppUpdaterProductName | 默认使用 CFBundleName，再回退到 CFBundleExecutable。决定 ZIP 文件名和包内的 .app 目录名 |
| MacAppUpdaterStorageName | 默认使用 CFBundleIdentifier。升级数据位于当前用户 Application Support 下的该目录内的 Updates 子目录 |
| MacAppUpdaterRequiredFiles | 可选字符串数组。相对于 .app 的额外必需文件路径 |
| MacAppUpdaterRequiredExecutables | 可选字符串数组。相对于 .app 的额外可执行文件路径 |

保持 Bundle ID、可执行文件名、产品名、存储名和更新公钥跨版本一致。把 Helper 放入 App 并在签名宿主前单独签名。在宿主 Swift 包的根目录运行以下命令。将 `APP` 设为已构建的 .app 路径，`IDENTITY` 设为代码签名身份。

```bash
swift package resolve
pkg=.build/checkouts/mac-app-updater
swift build --package-path "$pkg" -c release --product MacAppUpdaterHelper
bin=$(swift build --package-path "$pkg" -c release --show-bin-path)
mkdir -p "$APP/Contents/Helpers"
cp "$bin/MacAppUpdaterHelper" "$APP/Contents/Helpers/"
codesign --force --sign "$IDENTITY" "$APP/Contents/Helpers/MacAppUpdaterHelper"
```

在入口尽早调用 `AppUpdater.prepareForLaunch()`，确保从 Helper 接收的专用 FD 不会被后续 exec 继承。普通启动时此调用不操作任何 FD。为每个进程保留一个更新管理器，在主窗口的启动任务中调用一次 `start()`。

```swift
import MacAppUpdater

@MainActor
final class Updates {
    let updater = AppUpdater(source: GitHubReleaseSource(repository: "owner/releases"))

    func start() async {
        guard await updater.start() else { return }
        // 此处再开始依赖安装结果的工作。
    }

    func check() { updater.check() }

    func performCurrentAction() {
        if let action = updater.action { updater.perform(action) }
    }
}
```

管理器支持 Observation。界面读取 `action`、`busy`、`status`、`downloadedBytes`、`totalBytes`、`lastChecked` 和 `automatic`。用户分别确认下载和重启，下载时可以调用 `cancelDownload()`。自动检查默认每 24 小时执行一次。可自行实现 `UpdateSource`，提供 HTTPS 描述文件和下载 URL。

- `beforeInstall` 可检查未保存工作并取消本次安装。
- `prepareForReadiness` 等待宿主的关键初始化。`isReady` 在主线程上确认就绪，默认要求存在可见主窗口。菜单栏应用应提供自己的判断。
- `afterInstall` 在提交后执行，可抛错并重试。通过 `needsRepair`、`confirmRepair` 和 `didRepair` 接入修复逻辑。
- `onRollback` 可替代默认回滚提示。首次迁移自直接启动新版的旧升级器时，用 `legacyArgument` 指定旧版参数前缀。旧版事务缺少 phase，只有启动参数与事务 UUID 匹配时才继续安装。

## 发布格式

GitHub 更新源默认读取 latest release 的 `update-darwin-<arch>.json`，按标签 `v<version>` 下载 `<product>-<version>-darwin-<arch>.zip`。ZIP 根目录必须包含 `<product>.app`。架构取 arm64 或 amd64。

描述文件的 `payload` 和 `signature` 都是 Base64 字符串。使用 Ed25519 签署原始 payload 字节。payload 为 JSON，包含字符串 version、build、os、arch，整数 minimumOS、bytes，以及 Base64 编码的 SHA256 digest。每个产品应使用独立密钥。私钥只用于发布签名。安装时还会校验应用代码签名和宿主身份。

[签名脚本](scripts/sign-macos-update.swift) 从环境变量 `APP_UPDATE_PRIVATE_KEY` 和 `APP_UPDATE_PUBLIC_KEY` 读取同一对密钥，格式为原始 32 字节的 Base64 编码。只在签名步骤提供私钥。以 Apple Silicon 上的 Sample 1.0.1、构建号 2 为例，在框架仓库根目录执行以下命令，然后把两个文件上传到 `v1.0.1` 的 GitHub Release。

```sh
swift scripts/sign-macos-update.swift Sample-1.0.1-darwin-arm64.zip 1.0.1 2 arm64 update-darwin-arm64.json
```

### 自定义发布命名

以下配置从 v0.2.0 起可用。每个参数都可单独省略，也可以填写固定名称或模板。本地示例的 `directory` 为目录的文件 URL。

```swift
let github = GitHubReleaseSource(
    repository: "owner/releases",
    descriptor: "{product}-{arch}.json",
    tag: "release-{version}-{build}",
    archive: "{product}-{version}.zip"
)

let local = LocalDirectorySource(
    directory: directory,
    descriptor: "update.json",
    archive: "{product}.zip"
)
```

| 参数 | 默认值 | 可用占位符 |
| --- | --- | --- |
| `descriptor` | `update-{os}-{arch}.json` | `{product}`、`{os}`、`{arch}` |
| `tag`（仅 GitHub） | `v{version}` | 全部五个 |
| `archive` | `{product}-{version}-{os}-{arch}.zip` | 全部五个，含 `{version}` 和 `{build}` |

以 Apple Silicon 上的 Sample 为例，GitHub 示例会先在最新 Release 查找 `Sample-arm64.json`。若验签后得到版本 1.0.1、构建号 2，则从标签 `release-1.0.1-2` 下载 `Sample-1.0.1.zip`。本地示例从同一目录读取 `update.json` 和 `Sample.zip`。两种 ZIP 内仍需包含 `Sample.app`。

更新器自动传入宿主产品名。若直接获取 URL 且模板包含 `{product}`，请调用 `descriptorURL(product:)`。读取描述文件之后才知道版本号和构建号。生成 URL 时会拒绝未知或当前不可用的占位符、不配对的花括号、空名称及路径分隔符。标签必须是单段 Git 引用名。同一个 Release 有多个架构的资源时，建议使用 `{arch}` 区分。

模板只改变查找规则。发布时应使用匹配的名称，并为仍在使用旧规则的客户端保留原下载路径。签名内容和本地缓存布局不变。已有自定义更新源仍可实现原来的 `descriptorURL()`。

## 进程协议与恢复

旧 App 和 Helper、Helper 和新版 App 各使用一对匿名 Unix 流套接字。posix_spawn 将子进程端映射到 FD 3，正常保留标准流。协议使用换行分帧的 JSON，单帧上限 8192 字节，协议版本与 App 版本独立。每条消息都携带事务 UUID。

1. 旧 App 发送 install 或 recover。Helper 持有升级锁，完成准备后发送 prepared。收到 proceed 且旧进程退出后才交换目录。
2. Helper 通过 kqueue 监控退出。新版存活 5 秒后发送 probe，主线程就绪后回送带 PID、版本和构建号的 ready。启动确认限时 30 秒。
3. Helper 先将事务原子写为 committed，再发送同名通知并退出。若通知丢失，新 App 可从事务文件确认提交结果。启动失败会尝试停止该子进程、验证并恢复旧 App，记录失败构建。
4. 临时通信无需信号文件。下载包、锁、升级事务、失败记录和未完成的备份存于磁盘。如果断电且新版完全无法执行，需要手动恢复旧应用。

回滚后，自动检查会跳过失败的版本和构建号组合。手动检查可确认重试。相同版本的新构建仍可推荐。回滚只恢复 App，宿主负责保持用户数据兼容。

### 备份保留与清理

App 升级成功后，更新器立即删除本次事务的备份，再尝试获取一次升级锁并清理历史备份。锁被占用或已有其他事务日志时，等下次升级成功再尝试。普通启动、回滚和单独修复不会触发这次扫描。

仅清理由 UUID 命名且创建时间、最后修改时间均早于七天前的目录。目录内必须只有一个 App，产品名、Bundle ID 和可执行文件必须匹配。旧备份可以没有 Helper。遇到检查路径含符号链接、目录中有其他文件或备份无法识别时会跳过。历史清理失败不会影响已完成的升级。

## 测试

`swift test` 覆盖独立模块。可在仓库根目录运行以下命令，使用不依赖宿主服务的 [TestHost](Examples/TestHost/UpdateApp.swift) 做隔离升级测试。

```bash
swift build --product MacAppUpdaterHelper
python3 scripts/test_macos_updater.py .build/debug/MacAppUpdaterHelper
```

## 本地目录测试

[MacAppUpdaterLab](Examples/MacAppUpdaterLab/README.zh-CN.md) 直接依赖本地源码。修改框架后，执行以下命令重建测试 App 和签名更新包。自动测试在临时目录启动真实 GUI，覆盖成功和回滚。也可以打开 dist 中的 App 手动操作。

```sh
cd Examples/MacAppUpdaterLab
python3 lab.py build
python3 lab.py test
open dist/MacAppUpdaterLab.app
```

宿主可按以下方式指定本地更新源。

```swift
let directory = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Releases")
let updater = AppUpdater(source: LocalDirectorySource(directory: directory))
updater.automatic = false
```

在同一个目录放置签名描述文件和 ZIP。例如在 Apple Silicon 上，Sample 1.0.1 对应 `update-darwin-arm64.json` 和 `Sample-1.0.1-darwin-arm64.zip`。Intel 对应的架构名是 `amd64`。文件名可用 `AppRelease.descriptorFilename` 和 `release.filename(product:)` 获取。使用普通文件，描述文件最大 1 MiB。下载操作直接把本地 ZIP 复制到暂存区并校验，保留源文件。公钥、版本、平台、摘要和安装检查与在线更新一致，其他更新源仍需 HTTPS。
