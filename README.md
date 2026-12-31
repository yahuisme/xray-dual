# Xray 双协议一键安装脚本

版本：`v26.12.31`

可单独安装 VLESS-Reality 或 Shadowsocks-2022，也可同时运行两种协议。适用于 Debian、Ubuntu 及其衍生系统。

## 安装

请以 **root** 在交互终端运行，需 Bash、`curl` 和 systemd。**重装前请先备份 Xray 配置。** 单协议重装保留另一协议，双协议重装会重新配置两者。

```bash
curl -fsSLo xray-dual.sh https://raw.githubusercontent.com/yahuisme/xray-dual/main/install.sh && bash xray-dual.sh
```

首次安装时，在主菜单选 `1`，再选择协议：

| 选项 | 协议 | 端口与客户端要求 |
| --- | --- | --- |
| `1` | VLESS-Reality | 默认 TCP `443`，客户端须支持 REALITY 和 Vision |
| `2` | Shadowsocks-2022 | 默认 TCP/UDP `8388`，客户端须支持 `2022-blake3-aes-128-gcm` |
| `3` | 双协议 | 两个端口必须不同。VLESS 用 `443` 或 `65535` 时，菜单建议 SS 用 `8388`，否则建议用 VLESS 端口加一 |

Xray-core `v26.12.31` 仍可解析上述 Shadowsocks-2022 配置，但会提示 Shadowsocks 已弃用，未来版本可能移除支持。

使用 REALITY 时，SNI 填服务器能通过 TCP `443` 访问、支持 TLS 1.3 的目标域名，无需自有域名或证书。导出链接需支持 X25519 的 OpenSSL 1.1.1+；若配置含 ML-DSA-65 种子，则需支持该算法的 OpenSSL 3.5+。

在防火墙和云安全组放行实际选用的端口和协议，再将对应链接导入客户端。

## 管理

在下载目录运行 `bash xray-dual.sh`。选 `4` 修改配置，选 `7` 查看订阅。重装后请重新导入对应链接。**配置和链接含凭据，请勿公开。**

双协议共用一个公网地址。若 `::` 监听启用了 `sockopt.v6only`，该入站仅使用 IPv6。两个入站没有共同地址族时，查看订阅会保留原订阅文件。

| 项目 | 位置或命令 |
| --- | --- |
| 配置文件 | `/usr/local/etc/xray/config.json` |
| 订阅信息 | `/root/xray_subscription_info.txt` |
| 最近日志 | `journalctl -u xray -n 50 --no-pager` |
| 参数说明 | `bash xray-dual.sh --help` |

非交互安装使用 `install --type`，类型为 `vless`、`ss` 或 `dual`。双协议模式下，VLESS 端口为 `65535` 时必须指定 `--ss-port`。

若核心缺失但仍有服务和配置，重装需 `python3`。恢复失败时，请保留提示中的备份，手动恢复后再重试。

### 卸载

**卸载会删除所有协议、配置、订阅和日志。** 完整安装还会删除整个配置目录，包括其中的备份和自定义文件。菜单选 `3`，输入 `y` 或 `Y` 确认，回车取消。
