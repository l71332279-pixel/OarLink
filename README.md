# OarLink

<p align="center">
  <img src="assets/AppIconPreview.png" width="108" alt="OarLink icon" />
</p>

轻量、现代、原生体验的 **H3C SSL VPN** 桌面客户端壳子（当前版本 **`v1.1.4`**，支持 **macOS Apple Silicon** 与 **Windows x64**），基于开源内核 [VocabVictor/inode-cli](https://github.com/VocabVictor/inode-cli)（MIT）。

- **零额外依赖**：macOS 原生 SwiftUI 菜单栏（`arm64`，无 Rosetta 2）；Windows 基于系统自带 PowerShell 5.1 + WPF（无需安装 Python / .NET 运行库）。
- **一键连断**：大号圆形状态按钮、连接中可点击取消、菜单栏/托盘状态指示、断开自动回收路由并还原 DNS。
- **凭据安全**：密码分别托管于 **macOS Keychain（钥匙串）** 与 **Windows DPAPI**，不落明文；macOS 密码经匿名管道直传内核，全程零落盘。
- **证书指纹固定**：支持在设置中一键探测并核对网关 TLS 证书 SHA-256 指纹（兼容 H3C 老套件、OpenSSL 冒号/空格/连字符格式粘贴）。
- **DNS 精准恢复**：macOS 跨重启持久化备份与自愈；Windows 读取网卡注册表精准区分 DHCP 与静态 DNS，关机/注销自动还原。
- **无后台偷跑**：断开状态零常驻守护进程。

> **免责声明**：本项目不是 H3C / 新华三官方 iNode 客户端，仅用于学习交流与个人合法接入授权网关。使用前请遵守所在单位的网络与安全规范。

## 适用范围

- 仅支持标准 **H3C SSL VPN 账号密码登录**（不含 802.1X、EAD 终端准入、短信/动态口令、客户端证书及图形验证码 UI）。
- **macOS**：Apple Silicon（M1–M4），macOS 14+。
- **Windows**：Windows 10 / 11（64 位 x64）。

## 下载即用（Releases）

可直接从本仓库 **Releases** 页面下载对应平台的通用预编译包（附 `SHA256SUMS.txt`）：
- `OarLink_v1.1.4_macOS_arm64.zip`
- `OarLink_v1.1.4_Windows_x64.zip`

## macOS 从源码构建与使用

```bash
cd macos
chmod +x build.sh
./build.sh
# 构建产物：macos/build/OarLink.app
```

> `build.sh` 会在 `macos/bin/inode` 不存在时自动下载 `VocabVictor/inode-cli` `v0.3.2` 官方 `arm64` 二进制并校验 SHA-256。编译开启 `-strict-concurrency=complete -warnings-as-errors`。

首次使用：
1. 将 `OarLink.app` 拖入「应用程序」；如为下载的未公证签名版本，执行：
   ```bash
   xattr -cr "/Applications/OarLink.app"
   ```
2. 点击菜单栏双桨图标 → **「立即授权」**（一次性安装 `/Library/PrivilegedHelperTools/oarlink-helper` 及受限 `/etc/sudoers.d/oarlink`；后续版本更新会在界面提示「一键更新」）。
3. 进入设置填入 **网关地址** → 点 **「获取」** 读取并核对 SHA-256 指纹 → 按需填写 DNS 与直连网段前缀。
4. 回到首页输入账号密码，一键连接。

卸载免密组件：
```bash
sudo "/Applications/OarLink.app/Contents/Resources/uninstall-helper.sh"
```

## Windows 使用

1. 若从源码使用：将官方 [inode-cli v0.3.2](https://github.com/VocabVictor/inode-cli/releases/tag/v0.3.2) 的 `inode-v0.3.2-x86_64-pc-windows-msvc.exe` 重命名为 `inode.exe`，与同包内的 `wintun.dll` 一并放入 `windows\bin\`。（Releases 通用包已内置。）
2. 完整解压到固定目录（如 `D:\OarLink`），双击 `创建桌面图标.bat` 生成桌面快捷方式（带交叉船桨图标）。
3. 双击桌面 **OarLink**（UAC 授权点「是」），在设置填入网关并点击「获取」指纹，保存后回到首页输入账号密码即可一键连接。

## 致谢与许可

- 本项目以 **MIT License** 开源，详见 [LICENSE](LICENSE)。
- 底层 H3C SSL VPN 协议实现与内核来自 [VocabVictor/inode-cli](https://github.com/VocabVictor/inode-cli)（MIT）。
- 协议研究亦参考了 [OpenConnect H3C 草案 MR 397](https://gitlab.com/openconnect/openconnect/-/merge_requests/397)。
