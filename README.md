# 校园网 wan1 + USB LTE 分流与故障转移（OpenWrt）

> 本 README 属于 `net-policy` 分支，只介绍 `net_policy/` 分流套件；main 分支的 README 是校园网登录套件说明，两者互不混合。

在 OpenWrt / OpenClash 路由器上，把校园网 `wan1` 作为默认出口，USB LTE（`eth2`）
作为备用出口：国内流量直连，代理流量按规则走节点隧道；只有校园网打不通的代理节点，
才单独把出口绑到 LTE。wan1 故障时自动切换到 LTE，恢复后自动切回。

## 免责声明

本套件仅用于管理自己路由器上的多出口路由与代理分流。请遵守当地法律法规与学校
网络管理规定；LTE / SIM 属于计费流量，故障转移可能产生费用。因使用本套件造成的
一切后果由使用者自行承担；作者不对脚本的可用性与安全性作任何担保。不同意请勿使用。

## 测试设备

- GL-MT3600BE / 固件 4.9.2（OpenWrt 21.02，fw3/iptables）
- OpenClash + mihomo v1.19.33
- USB LTE 模块，网卡名 `eth2`

其他 OpenWrt + OpenClash 环境理论可用，网卡名、端口和防火墙实现（fw3/fw4）
请按实际环境调整。

## 目录结构

```
net_policy/
├── scripts/
│   ├── npctl                    控制入口（on/apply/pause/off/probe/notify/status）
│   ├── gen_probe_config.rb      生成隔离的节点探测配置
│   └── probe_delay.sh           并行调用 delay API 分类节点
└── runtime/                     部署到路由器的运行时组件
    ├── np_lib.sh                共享函数（模式识别 / 代理链判断）
    ├── np_chain_ok              独立链路检查器
    ├── np_probe.sh              探测并写入需要绑 eth2 的节点名单
    ├── np_watchdog.sh           cron 看门狗（探测 / 路由 / 代理链）
    ├── np_mode_guard.sh         cron：全局模式联动 china_ip_route
    ├── np_wan_guard.sh          wan1 健康检查 + LTE 故障转移
    ├── np_wan_link.sh           hotplug：WAN 物理链路断开 / 接回告警
    ├── np_diag.sh               告警诊断片段
    ├── np_notify.sh             通知（钉钉 / webhook / 邮件）
    ├── np_wan.conf              故障转移参数
    ├── np_notify.conf.example   通知配置模板
    └── openclash_custom_overwrite.sh   OpenClash 配置 hook
```

## 依赖

- 路由器：OpenClash（含 mihomo）、`ruby` + `ruby-yaml`、`jq`、`curl`、
  `openssl-util`、cron；`dig` 可选。
- 本机：`ssh`、`python3`（修补 OpenClash 链检查时使用）、`sh`。

## 快速开始

```sh
cd net_policy

# 1. sudo 密码：环境变量或本机文件二选一
export NP_SUDO_PASS='你的密码'
# 或
mkdir -p ~/.config/net_policy
printf '%s\n' '你的密码' > ~/.config/net_policy/sudo_pass
chmod 600 ~/.config/net_policy/sudo_pass

# 2. 通知配置（可选）
cp runtime/np_notify.conf.example ~/.config/net_policy/np_notify.conf
vi ~/.config/net_policy/np_notify.conf

# 3. 部署并查看状态
./scripts/npctl on
./scripts/npctl status
```

默认通过本机 ssh 别名连接路由器，可用 `NP_HOST=...` 覆盖。`npctl on` 会停用
GL 固件的 kmwan、部署运行时组件、探测节点、启用并启动 OpenClash。

## 常用命令

| 命令 | 作用 |
| --- | --- |
| `npctl on` | 安装运行时、探测节点、启用并启动 OpenClash |
| `npctl apply` | 只同步脚本 / cron 并修补链检查，不探测、不重启 |
| `npctl probe` | 重新分类节点；名单变化时自动重载配置 |
| `npctl notify` | 推送通知配置并发送一条测试消息 |
| `npctl status` | 查看模式、代理链、cron、hook、名单、出口与故障转移状态 |
| `npctl pause` | 停止 OpenClash 并移除本套件，回到纯校园直连 |
| `npctl off` | pause + 把 OpenClash 配置与 root crontab 还原到基线 |

## 工作原理

- 默认出口为校园网 `wan1`；Clash 规则中 `GEOIP,CN` 直连，其余命中代理组，
  最终 `MATCH` 永远指向代理组，不回落 `DIRECT`（fail-closed）。
- 每个代理节点单独分类：临时 mihomo 实例做完整协议 / TLS 握手，校园网不可达的
  节点写入名单；OpenClash 生成配置时由 hook 给这些节点注入 `interface-name: eth2`，
  其余节点仍走 `wan1`。
- 兼容 fake-ip、redir-host、TUN、mix 等运行模式，代理链与路由检查统一由
  `np_chain_ok` 按当前模式判断。
- 全局模式自动把 `china_ip_route` 置 0，规则模式恢复为 1，由 `np_mode_guard.sh`
  每分钟校正。
- DNS 使用国内 DoH，保留 fake-ip；路由器自身不代理。
- `np_wan_guard.sh` 每分钟用 HTTP 204 探测校园网，探测绑定校园网源地址和独立
  路由表，因此 LTE 接管默认路由时仍能测到真实状态。连续失败后临时把默认路由
  切到 LTE，连续成功后切回；网线断开 / 接回和 LTE 异常流量都会通知。
- GL 固件的 kmwan 按 ICMP 探测，校园网丢弃公网 ICMP 时容易误判并让流量静默
  走 SIM，因此 `npctl on` 会停用 kmwan，`npctl off` 恢复。

## 配置

- `runtime/np_wan.conf`：WAN / LTE 网卡名、健康检查地址、失败 / 成功次数阈值、
  LTE 临时路由 metric 与流量告警阈值。
- `~/.config/net_policy/np_notify.conf`：钉钉 webhook / secret、通用 webhook、
  邮件配置；权限 `600`，包含密钥，请勿提交到仓库。

## 已知限制

- 订阅使用 `proxy-providers` 而不是内联 `proxies` 时，hook 不会给 provider
  条目注入 `interface-name`。
- 名单按节点名匹配，机场修改节点名后需要重新 `npctl probe`。
- 探测时若校园网整体故障，所有节点会被误判为不可达并绑定 `eth2`；链路恢复后
  最多 3 小时自动纠正，或手动执行 `npctl probe`。
- SIM 为计费流量，策略没有额外的限速 / 配额逻辑。
- 路由器覆盖升级固件可能丢失 OpenClash 补丁和运行时组件，升级后重新执行
  `npctl apply`。

## 还原

```sh
./scripts/npctl pause   # 停用但保留可回滚的基线
./scripts/npctl off     # 额外恢复 OpenClash 配置与 root crontab
```

## License

仅用于学习交流，请遵守相关法律法规与学校网络管理规定。
