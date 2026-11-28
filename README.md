# Mac Studio Setup

现场人员运行一次的 SwiftUI 小程序：检查并打通远程访问（SSH、ARD、Tailscale），全部通过后一键复制报告。

## 构建与发布（团队）

```bash
./build.sh
gh release create v1.x dist/MacStudioSetup.tar.gz dist/macstudio-setup.sh --title v1.x --notes "..."
```

产物在 `dist/`：
- `MacStudioSetup.tar.gz`：程序本体，里面打包了从源码编译的 `tailscale` 和 `tailscaled`（支持 macOS 13 及以上）。
- `macstudio-setup.sh`：启动脚本，已经写入 sha256 校验值。

两个文件必须发在同一个 Release 里，启动脚本始终从 `releases/latest` 下载。文件里没有任何密钥。

## 现场人员要做的

1. 开机走完设置向导。创建管理员账号，**不要打开 FileVault**，插上网线。
2. 打开“终端”，粘贴下面一行后回车：
   ```bash
   curl -fsSL https://github.com/BIM-Engine/remote-mac-setup/releases/latest/download/macstudio-setup.sh | bash -s -- --authkey tskey-auth-XXXX
   ```
   也可以不带 `--authkey`，在程序里粘贴密钥。
3. 按窗口里的提示，把 ❌ 逐项修成 ✅。全部完成后点 Copy，把报告发回团队。账号密码另走安全渠道发送。

## 各项检查

| 项 | 检查方式（不需要 sudo） | 修复 |
|---|---|---|
| 有线网 | `networksetup` + `ifconfig`，只有 Wi-Fi 时为 ⚠️（不阻塞） | 打开网络设置 |
| FileVault 关闭 | `fdesetup status`，解密进行中显示 ⏳ | 打开设置页，附一行提示 |
| SSH | 127.0.0.1:22 端口是否开放 | 打开共享设置页，附一行提示 |
| 远程管理 | 127.0.0.1:5900 端口 + `ARDAgent` 进程 | 打开共享设置页，附一行提示 |
| 电源 | `pmset -g`：sleep 0、disksleep 0、autorestart 1 | 输入密码后自动执行 `pmset`（顺带开启 womp 1） |
| Tailscale | `tailscale status --json`，在线且拿到 100.x IP | 输入密码后自动安装守护进程并执行 `tailscale up` |

## 说明

- **Gatekeeper**：curl 下载的文件不会被打隔离标记，程序又做了 ad-hoc 签名，所以不会弹“无法验证开发者”。启动脚本还会额外执行一次 `xattr -dr com.apple.quarantine`。
- **Tailscale** 以开源版 `tailscaled` 的 LaunchDaemon 方式安装，登录前就会启动。密钥通过 `--auth-key=file:` 传入，用完即删，不会出现在进程列表里。
- 如果 Mac 上已经装了 Tailscale.app，安装会停下，并提示先删掉它。
- 远程排查：`~/Applications/"Mac Studio Setup.app"/Contents/MacOS/MacStudioSetup --check` 会打印同一份报告。
- 接手后建议在 Tailscale 管理后台关掉这台机器的 key expiry。
