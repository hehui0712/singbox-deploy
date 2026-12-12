# singbox-deploy

Sing-box 服务端一键部署脚本。交互式选择协议、自动生成端口与凭据、自动配置系统服务开机自启，并附带 `peizhi` 管理面板，方便后续查看链接、改端口、更新和卸载。

## 支持的协议

- Shadowsocks（`2022-blake3-aes-128-gcm` / `aes-128-gcm`）
- Hysteria2
- TUIC
- VLESS Reality（`xtls-rprx-vision`）
- AnyTLS Reality

可多选同时部署，每个协议一个用户，密码 / UUID 自动生成。

## 支持的系统

- Debian / Ubuntu
- CentOS / RHEL / Fedora
- Alpine

架构支持 amd64 与 arm64。需要 root 权限运行。

## 一键安装

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/hehui0712/singbox-deploy/main/install.sh)"
```

## 安装流程说明

运行后按提示操作：

1. 输入节点名称后缀（可留空），会拼在客户端链接的节点名后面；
2. 选择要部署的协议，多个编号用空格分隔，如 `1 2 4`；
3. 如选了 SS，再选加密方式（默认推荐 2022 版）；
4. 输入节点连接 IP 或 DDNS 域名（留空自动检测出口 IP）；
5. 如选了 Reality 类协议，输入 SNI（留空默认 `addons.mozilla.org`）；
6. 逐个协议输入端口，留空则随机分配（随机端口会自动检查冲突，撞了自动换；手动输入的端口被占用时会提示重输）。

之后脚本自动完成：安装依赖 → 下载 sing-box 并校验 sha256 → 生成 Reality 密钥与 HY2/TUIC 自签证书 → 生成配置文件并校验 → 配置 systemd / OpenRC 服务并启动 → 安装 `peizhi` 管理面板 → 输出各协议客户端链接。

几个安全细节：

- Debian / RedHat 系不使用 curl | bash 官方安装脚本，而是从 GitHub Releases（SagerNet/sing-box）下载对应架构的 tar.gz，并用 GitHub API 返回的 sha256 digest 校验，校验失败中止安装；
- Alpine 走 https 的 edge 仓库安装 sing-box；
- 覆盖已有 `config.json` 和服务文件前会自动备份（带时间戳后缀）；
- 配置文件校验（`sing-box check`）不通过时恢复备份并中止，不会硬启动；
- 所有含密钥 / 链接的文件权限均为 600，配置目录为 700（见下文）。

也可以用环境变量预设端口，方便自动化部署：`SINGBOX_PORT_SS`、`SINGBOX_PORT_HY2`、`SINGBOX_PORT_TUIC`、`SINGBOX_PORT_REALITY`、`SINGBOX_PORT_ANYTLS`（预设端口若被占用，会自动改随机端口）。

## peizhi 管理面板

安装完成后，任意目录输入 `peizhi` 打开管理菜单：

- 查看协议链接（重新生成并显示，同时保存到链接文件）；
- 查看配置文件路径；
- 编辑配置文件（编辑前自动备份，校验通过才重启，校验失败自动恢复）；
- 重置各协议端口（查冲突，改完自动更新链接）；
- 启动 / 停止 / 重启 / 查看服务状态；
- 更新 sing-box（与安装时同一套下载 + sha256 校验逻辑）；
- 生成线路机中转脚本（见下节）；
- 卸载 sing-box。

## 线路机中转用法

适合「中转机 + 落地机」两台服务器的场景：客户端连中转机的 VLESS Reality，中转机再通过 SS 把流量转发到落地机出口。

1. 先在落地机用本脚本部署好（需要包含 SS 协议；没部署的话，生成线路机脚本时面板会询问是否补部署）；
2. 在落地机运行 `peizhi`，选择「生成线路机脚本」，会在 `/tmp/relay-install.sh` 生成脚本（内含落地机 SS 密码，权限 600）；
3. 把该文件复制到中转机（建议用 scp 等安全通道传输，用完删除），执行 `bash relay-install.sh`；
4. 按提示输入中转机监听端口（留空随机，自动查冲突），脚本自动安装 sing-box（同样校验 sha256）、生成 Reality 密钥、写配置并启动服务；
5. 完成后输出中转节点链接，链接同时保存在中转机的 `/etc/sing-box/relay_uri.txt`。

## 文件位置与权限

| 路径 | 说明 | 权限 |
| --- | --- | --- |
| `/etc/sing-box/` | 配置目录 | 700 |
| `/etc/sing-box/config.json` | sing-box 配置（含各协议密码 / Reality 私钥） | 600 |
| `/etc/sing-box/.config_cache` | 凭据缓存（供 peizhi 读取） | 600 |
| `/etc/sing-box/.protocols` | 已启用协议标记 | 600 |
| `/etc/sing-box/uris.txt` | 客户端链接 | 600 |
| `/etc/sing-box/certs/privkey.pem` | HY2/TUIC 自签证书私钥 | 600 |
| `/etc/sing-box/certs/fullchain.pem` | HY2/TUIC 自签证书 | 644 |
| `/etc/sing-box/.reality_pub` / `.reality_sid` | Reality 公钥 / ShortID | 600 |
| `/etc/sing-box/relay_uri.txt` | 线路机中转链接（仅中转机） | 600 |
| `/usr/bin/sing-box` | sing-box 二进制 | 755 |
| `/usr/local/bin/peizhi` | 管理面板（软链到 `/usr/bin/peizhi`） | 755 |
| `/etc/systemd/system/sing-box.service` | systemd 服务（Alpine 为 `/etc/init.d/sing-box`） | — |

备份文件形如 `config.json.bak.20261212120000`，权限同样为 600。

## 卸载

运行 `peizhi`，选择「卸载 sing-box」，确认后会停止并删除服务、配置目录、sing-box 二进制和 peizhi 管理面板。

也可以手动卸载：

```bash
systemctl stop sing-box && systemctl disable sing-box
rm -f /etc/systemd/system/sing-box.service && systemctl daemon-reload
rm -rf /etc/sing-box /usr/bin/sing-box /usr/local/bin/peizhi /usr/bin/peizhi
```

Alpine 则用 `rc-service sing-box stop`、`rc-update del sing-box default` 并删除 `/etc/init.d/sing-box`。

## 注意事项

- **防火墙 / 安全组需自行放行端口**：脚本不会修改系统防火墙和云厂商安全组。SS / VLESS Reality / AnyTLS 用 TCP，HY2 / TUIC 用 UDP，记得按协议放行对应端口；重置端口后也要同步放行新端口。
- **HY2 / TUIC 使用自签证书**：客户端链接中带 `insecure=1`，导入时需允许不安全连接（跳过证书验证），这是自签证书的正常现象。
- Reality 的 SNI 建议选一个真实存在、支持 TLS 1.3 且未被墙的域名，默认 `addons.mozilla.org` 一般可直接用。
- 每个协议只有一个用户，没有流量统计与限速；需要多用户管理请自行改配置或换面板类工具。
- 服务以 root 运行；含密钥的文件已收紧为 600，请勿把 `uris.txt`、`.config_cache`、`relay-install.sh` 等文件外发。
- sing-box 更新后如配置格式有变化，`peizhi` 更新前建议先备份 `/etc/sing-box` 目录。
