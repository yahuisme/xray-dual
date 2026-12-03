# Xray 双协议一键安装脚本

版本：`v26.12.04`

## 使用

以 **root** 在 Debian、Ubuntu 或其衍生系统的交互终端运行，需 Bash、`curl` 和 systemd：

```bash
curl -fsSLo xray-dual.sh https://raw.githubusercontent.com/yahuisme/xray-dual/main/install.sh && bash xray-dual.sh
```

选择 `1` 安装，可选单协议或双协议。在防火墙和云安全组放行所选端口，再将链接导入支持对应协议的客户端：

- **VLESS-Reality**：默认 TCP `443`，客户端须支持 REALITY + Vision。SNI 填服务器可访问且支持 TLS 1.3 的域名（443），无需自有域名或证书。
- **Shadowsocks-2022**：新装默认 TCP/UDP `8388`，客户端须支持 `2022-blake3-aes-128-gcm`。双协议须选不同端口。

## 管理

再次运行 `bash xray-dual.sh` 进入菜单。配置：`/usr/local/etc/xray/config.json`；链接：`/root/xray_subscription_info.txt`（含凭据，请勿公开）；日志：`journalctl -u xray -n 50 --no-pager`。

单协议重装保留另一个协议；双协议重装会重配两者。重装后请重新导入对应链接。

**卸载会清除整个 Xray 的协议、配置、链接和日志，含自定义内容。输入 `y` 或 `Y` 确认，回车取消。**

参数及无交互安装：`bash xray-dual.sh install --help`。核心缺失但保留原服务和配置时，重装需 `python3`。恢复失败时，保留脚本报出的备份，手动恢复后再重试。
