# Xray 双协议一键安装脚本

版本：`v26.12.29`

## 使用

适用于 Debian、Ubuntu 及其衍生系统。以 **root** 在交互终端运行，需 Bash、`curl` 和 systemd。

**重装前请备份配置。** 单协议重装保留另一协议，双协议重装会重新配置两者。

```bash
curl -fsSLo xray-dual.sh https://raw.githubusercontent.com/yahuisme/xray-dual/main/install.sh && bash xray-dual.sh
```

选择 `1` 安装，可选单协议或双协议。**双协议须使用不同端口。**

- **VLESS-Reality**：默认 TCP `443`，客户端须支持 REALITY + Vision。服务端导出链接需要支持 X25519 的 OpenSSL（1.1.1+），已有 ML-DSA-65 种子时需要 OpenSSL 3.5+。SNI 填服务器可访问且支持 TLS 1.3 的域名（443），无需自有域名或证书。
- **Shadowsocks-2022**：新装默认 TCP/UDP `8388`，客户端须支持 `2022-blake3-aes-128-gcm`。

在防火墙和云安全组放行所选端口，再将链接导入支持对应协议的客户端。

## 管理

在下载目录执行 `bash xray-dual.sh` 返回菜单。重装后请重新导入对应链接。 **配置和链接包含凭据，请勿公开。**

| 项目 | 位置或命令 |
| --- | --- |
| 配置文件 | `/usr/local/etc/xray/config.json` |
| 客户端信息 | `/root/xray_subscription_info.txt` |
| 查看日志 | `journalctl -u xray -n 50 --no-pager` |
| 参数与非交互安装 | `bash xray-dual.sh install --help` |

核心缺失但保留原服务和配置时，重装需 `python3`。恢复失败时，保留脚本报出的备份，手动恢复后再重试。

### 卸载

**卸载会清除 Xray 的所有协议、配置、备份、订阅和日志，含自定义内容。输入 `y` 或 `Y` 确认，回车取消。**
