# MacAppUpdaterLab

[English](README.md) · 简体中文

需要 macOS 15+、Swift 6、Python 3，使用仓库根目录的本地 Swift 包。先退出正在运行的 MacAppUpdaterLab，然后执行以下命令。

```sh
python3 lab.py build
open dist/MacAppUpdaterLab.app
```

构建会重置 dist 中的测试 App 为 1.0.0 (1)，在同级 Releases 生成 1.0.1 (2) 的 ZIP 和签名描述文件。选择“检查更新”、下载、重启安装。要验证回滚，在重启安装之前勾选模拟启动失败。回滚后可手动检查并确认重试。请将 App 和 Releases 保持在同一可写目录中。只使用本机 ad hoc 代码签名。

`python3 lab.py test` 使用已构建的 dist 和三个临时主目录运行真实 App，验证默认命名和自定义命名下的安装、新版提前退出后的回滚、失败版本抑制、安装事务清理和源文件完整性。运行测试前请确保 dist 内仍为初始版本。测试无需连接线上服务。

## 固定测试签名密钥

默认每次 build 生成临时 Ed25519 密钥。要在多次构建之间保留密钥，可以在项目外生成一次测试私钥，文件权限 0600，已有文件不会被覆盖。

```sh
python3 lab.py keygen "$HOME/.updaterlab-test.key"
export LAB_SIGNING_KEY_FILE="$HOME/.updaterlab-test.key"
python3 lab.py build
```

后续在新终端重新 export 该路径。密钥文件内容为 Base64 编码的 32 字节原始私钥。构建时自动派生公钥并写入两个版本的 MacAppUpdaterPublicKey，私钥不会打包。不要使用生产密钥。固定密钥也会保留相同的更新存储目录，便于复现失败版本抑制。取消固定可执行 `unset LAB_SIGNING_KEY_FILE`，再重新构建。
