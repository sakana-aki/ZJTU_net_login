# Apollo 校园网分流策略（wan1 + LTE eth2）

> 本 README 仅属于 `net-policy` 分支，介绍 `net_policy/` 分流套件；main 分支的 README 是校园网登录套件说明，两者互不混合。

> 已验证环境：GL-MT3600BE / 固件 4.9.2（OpenWrt 21.02，fw3/iptables）/ mihomo v1.19.33。

2026-11-14 上线。目标：校园网 wan1 作为默认出口，所有 LAN 流量先经过 Clash 规则；需要代理的流量走机场节点隧道。机场节点端点被校园网按目标 IP 封锁（瞬云 GCP 端口全超时；吹雪云部分节点 TCP 能连但 TLS 被 reset），所以**只在 wan1 打不通的节点**上，把该 proxy 的出口绑到 USB LTE `eth2`，其余节点仍走 wan1（“能走 wan1 走 wan1”）。

## 行为

- 运行模式：兼容 OpenClash 的 fake-ip / redir-host / TUN / mix；代理链与路由检查统一由 `np_chain_ok` 按当前 `en_mode` 判断。
- 规则：`GEOIP,CN` 直连，其余命中代理组；最终 `MATCH` 永远指向代理组，不回落 DIRECT（fail-closed）。
- 模式联动：`openclash.config.proxy_mode=global` 时自动把 `china_ip_route` 置 0（国内 IP 不再在防火墙层被 RETURN，TCP/UDP 全部交给 Clash）；切回 `rule` 等模式自动恢复为 1。由 `np_mode_guard.sh` 每分钟校正，面板切换模式后最多 1 分钟生效。
- 主选择组默认指向 `自动选择`（url-test），自动组内剔除“剩余流量/套餐到期/官网/超时”等公告伪节点。
- 每个节点独立分类：临时 mihomo 实例通过 delay API 做**完整协议/TLS 握手**（不是 TCP 探测），失败节点写入 `/etc/openclash/np_eth2_nodes.txt`；OpenClash 生成配置时由 hook 给这些 proxy 注入 `interface-name: eth2`。
- DNS：fake-ip 保留；`nameserver` 统一为 `doh.pub` + Ali DoH，删除不可达的 Cloudflare DoH `nameserver-policy`/`fallback`，`respect-rules=false`；`proxy-server-nameserver` 保留机场下发的私有 DoH（瞬云）或国内 DNS（吹雪云）。
- 路由器自身不代理（`router_self_proxy=0`）。
- geo 各库自动更新已关闭；机场订阅日更保留。

## 本机文件

```
net_policy/
├── scripts/
│   ├── npctl                      三态控制入口
│   ├── gen_probe_config.rb        生成隔离的探测配置
│   └── probe_delay.sh             并行调用 delay API 分类节点
└── runtime/                       部署到路由器的运行时组件
    ├── openclash_custom_overwrite.sh   OpenClash 配置 hook
    ├── np_lib.sh                       共享函数（模式识别/代理链判断）
    ├── np_chain_ok                     独立链路检查器（供 OpenClash 补丁调用）
    ├── np_probe.sh                     探测并写入节点名单
    ├── np_watchdog.sh                  cron 看门狗（探测/路由/链）
    ├── np_mode_guard.sh                cron：全局模式联动 china_ip_route
    ├── np_wan_guard.sh                 wan1 健康检查 + LTE 故障转移
    ├── np_wan_link.sh                  hotplug：WAN 物理链路断开/接回即时告警
    ├── np_diag.sh                      告警诊断片段（路由/链路/Top 会话）
    ├── np_notify.sh                    通知（钉钉/webhook/msmtp）
    ├── np_wan.conf                     故障转移参数
    └── np_notify.conf.example          通知配置模板（真实配置放本机 ~/.config/net_policy/）
```

独立仓库版本（`~/Projects/net_policy/`）结构与上面的 `net_policy/` 目录相同；`.last_backup_ts`（最近一次基线时间戳）只在本机生成，不入库。

路由器的基线、清理产物等备份统一放在 `~/Projects/Apollo/`（不放在本仓库）：

- `npctl-baseline-<时间戳>/`：上线前基线，`npctl on/off/pause` 依赖（`NP_BACKUP_ROOT` 可覆盖根目录）；
- `router-cleanup-<日期>/`：从路由器移除的旧备份、旧配置副本。

路由器侧：

- hook：`/etc/openclash/custom/openclash_custom_overwrite.sh`
- 运行时脚本：`/usr/share/openclash/np/`（含 `np_lib.sh`、`np_chain_ok`）
- OpenClash 补丁：`openclash_watchdog.sh` 与 `/etc/init.d/openclash` 的链检查已改为调用 `np_chain_ok`，首次修改前的原件备份为 `*.np_bak`
- 配置：`/etc/openclash/np/np_wan.conf`、`/etc/openclash/np/np_notify.conf`（600）
- 节点名单：`/etc/openclash/np_eth2_nodes.txt`（600，root）
- cron：
  - `*/15 * * * * /usr/share/openclash/np/np_watchdog.sh >/dev/null 2>&1 # NP_POLICY`（探测 + 路由兜底）
  - `* * * * * /usr/share/openclash/np/np_watchdog.sh chain >/dev/null 2>&1 # NP_POLICY`（代理链兜底，按当前模式判断，fw3 重载后 1 分钟内恢复）
  - `* * * * * /usr/share/openclash/np/np_mode_guard.sh >/dev/null 2>&1 # NP_POLICY`（全局模式联动 china_ip_route）
  - `* * * * * /usr/share/openclash/np/np_wan_guard.sh >/dev/null 2>&1 # NP_POLICY`（wan1 健康检查/LTE 故障转移）
- 日志：`/var/log/np_watchdog.log`、`/var/log/np_mode_guard.log`、`/var/log/np_wan_guard.log`、`/var/log/np_notify.log`
- 探测临时端口：17899 / 19090 / 17853（与 OpenClash 自身端口不冲突），临时文件跑完即删。

## 使用办法

```sh
cd net_policy        # 本仓库根目录下；独立仓库版本则 cd 到其根目录

./scripts/npctl on       # 安装运行时、探测节点、启用并启动 OpenClash
./scripts/npctl apply    # 同步运行时脚本+cron、幂等修补 OpenClash 链检查（不探测、不重启），并校正当前模式
./scripts/npctl pause    # 停 OpenClash，删除 hook/cron/watchdog/运行时文件，回到纯校园直连
./scripts/npctl off      # pause + 把 /etc/config/openclash 与 root crontab 还原到基线
./scripts/npctl probe    # 重新分类节点；名单变化时自动重载配置
./scripts/npctl notify   # 推送通知配置并发一条测试消息
./scripts/npctl status   # 查看 enable/core/防火墙链/cron/hook/名单/bindings/出口/failover
```

- `npctl` 通过 SSH (`Apollo`) + sudo 执行；sudo 密码从环境变量 `$NP_SUDO_PASS` 或本机 `~/.config/net_policy/sudo_pass`（600）读取，脚本不内置密码，缺失时直接报错。可用 `NP_HOST=... ./scripts/npctl status` 指向其他主机。
- `pause` / `off` 之后若要恢复策略，执行 `npctl on`（会重新上传并探测）。
- 所有备份只存在于本机；基线时间戳在 `.last_backup_ts`。

## 切换机场

1. 在 LuCI / UCI 里改 `openclash.config.config_path`（或通过订阅切换），OpenClash 会重启并重新生成配置。
2. 立刻执行一次 `./scripts/npctl probe`，让节点名单适配新机场（探测 + 自动重载）。
3. 若不手动执行，watchdog 最多 15 分钟内会发现“配置比名单新”并自动探测；期间新机场中 wan1 打不通的节点会暂时不可用。

切换后可以用 `npctl status` 确认 `eth2 node map` 的行数与该机场节点数匹配、`eth2 bindings` 非 0（若该机场全部节点 wan1 可达则为 0，属正常）。

## 自愈与触发时机

- watchdog 每 15 分钟运行：
  - wan1 默认路由被标 `dead` 且网关可达 → 重新下发路由（2026-11-16 事故兜底，见下）；
  - 实际默认出口不是 wan1 时写日志告警（`effective default dev=...`）；
  - 名单超过 6 小时未更新 → 重新探测；wan1 为默认出口且名单非空时，阈值缩短为 3 小时（TUN 下主表出口为 utun 同样适用，wan_guard 处于 LTE 故障转移时不缩短）；
  - 运行配置 mtime 比名单新超过 120 秒（订阅更新 / 切换机场 / 重新生成）→ 重新探测；
  - 当前模式的代理链/路由缺失 → `/etc/init.d/openclash reload manual`（`np_chain_ok` 判断，兼容 TUN）；
  - 名单非空但运行配置里没有 `interface-name: eth2` → 强制重建配置。
- 每分钟的 `chain` 模式按当前运行模式检查代理链，缺失就 `reload manual`（fw3 reload 冲链后最多 1 分钟恢复，不用等 15 分钟）；OpenClash 正在 start/reload 时跳过，避免叠加重载。
- `chain_ok` 用 `iptables -w 2` 等 xtables 锁并最多重试 3 次：多个 cron 实例在整点同时检查时，锁竞争会让 `iptables -S` 返回空（rc=4），曾造成每 15 分钟一次的假“代理链已自愈”和不必要的 reload（2026-11-17 修正）。
- `np_probe.sh` 的临时实例现在**显式绑定 eth0**（`genconfig.rb ... eth0`）做节点分类，不再跟随默认路由。否则默认路由一旦落到 eth2，探测会把“经 LTE 可达”误判为“wan1 可达”，名单失真。
- `np_probe.sh` 在名单变化时会重启 OpenClash；重启后按当前模式等待并检查代理链（fake-ip 等 nat 链，TUN 等 utun + mangle 链），缺失则自动 `reload manual`（fw3 reload 冲链的已知问题）。重启会重新生成运行配置，因此脚本最后会再 `touch` 一次名单，避免“配置永远比名单新”导致每 15 分钟重复探测。
- watchdog 只把 `/etc/openclash/*.yaml` 当运行配置，不会误把探测时临时实例的 `/tmp/np_probe/config.yaml` 当成主配置。
- 探测失败（控制器未起来、结果不全）时保留旧名单，不覆盖。

## 运行模式联动（np_mode_guard.sh，每分钟）

目标：**全局模式就全交给 Clash，规则模式恢复国内直连**。

- `proxy_mode=global` → `openclash.config.china_ip_route=0`：OpenClash 生成的 nat/mangle `openclash` 链里不再有
  `-m set --match-set china_ip_route dst -j RETURN`，所有 LAN 的 TCP/UDP（含 QUIC，`enable_udp_proxy=1` 时 tproxy）
  都进入 Clash，由 GLOBAL 组决定出口。此时国内域名即使拿到真实 IP，也会被 REDIRECT/TPROXY。
- `proxy_mode=rule`（或 direct 等）→ `china_ip_route=1`：恢复防火墙层国内 IP 直连，避免让国内流量进 Clash。
- 只在取值不一致时 `uci commit` + `/etc/init.d/openclash reload manual`；OpenClash 正在 start/stop/reload 时跳过本轮，
  下一分钟重试。日志 `/var/log/np_mode_guard.log`。
- 面板/ LuCI 切换运行模式后，OpenClash 会先用旧值重建一次规则；guard 在 1 分钟内把它们纠正，期间会有一次短暂重载。
- 注意：全局模式下 QUIC 对非国内 IP 仍被 `disable_udp_quic=1` 拒绝（回落 TCP 进 Clash），国内 UDP 也会被 tproxy 进 Clash；
  P2P、游戏 UDP、RustDesk 这类对 fake-ip/代理敏感的应用在全局模式下可能异常，需要时切回规则模式。

## TUN 模式兼容（2026-12-02）

OpenClash 的运行模式有两套完全不同的防火墙布局：

| `en_mode` | nat `openclash` 链 | 代理链判断依据 |
|---|---|---|
| `fake-ip` / `redir-host` | 有 | `iptables -t nat -S PREROUTING` 里的 `-j openclash` |
| `fake-ip-tun` / `redir-host-tun` | **没有**（设计如此） | `utun` 存在 + table 354 默认路由 + mangle `openclash` 链 |
| `fake-ip-mix` / `redir-host-mix` | 有（`en_mode_tun=2`） | 同 fake-ip |

本策略的所有链检查统一走 `np_lib.sh` 的 `np_chain_ok`，不再假设 nat 链：

- `np_watchdog.sh chain`、15 分钟看门狗、`np_probe.sh` 重启后的等待、`np_mode_guard.sh` 的事后校验、`npctl status` 都已模式感知。
- `npctl on/apply` 会幂等修补 OpenClash 自带的两处 nat 硬编码检查：
  - `/usr/share/openclash/openclash_watchdog.sh` 的 “Firewall Rules Missing” 块
  - `/etc/init.d/openclash` 里 `RELOAD_COUNT=0` 的重载计数复位
  改后二者调用 `/usr/share/openclash/np/np_chain_ok`；首次修改前备份为 `*.np_bak`。若补丁文件未找到（上游改版），会跳过并保留原逻辑，不会破坏启动。
- `np_watchdog.sh` 和 `np_wan_guard.sh` 在 TUN 模式下把主表的 `utun` 视为**预期出口**，不再误报“直连流量在走 LTE”。
- 校园网健康检查不再直接解析域名：先用 `dig -b <校园网IP> @223.5.5.5`（源地址绑定，走 table 17001，不受默认路由/LTE 影响）拿真实 A 记录，再 `curl --resolve` 固定地址。这样即使域名被 fake-ip 命中，也不会把探测带进 Clash/TUN，始终测的是 `ip rule 90 → table 17001 → wan1`。
- policy 核心在 TUN 下不变：CN IP 由 mangle 链 `RETURN` 走 wan1；代理节点仍按 `interface-name: eth2` 走 LTE；Tailscale 的 100.64/10 在 `localnetwork` 里 RETURN，table 52 规则保留。

- `np_wan_guard.sh` 带目录锁（180 秒过期），慢速故障转移不会被下一分钟 cron 叠加。
- `npctl pause/off` 会按模式等待 utun/mangle 链清理、清 table 354，并把 `openclash_watchdog.sh` 与 `/etc/init.d/openclash` 从 `*.np_bak` 还原（随后删除备份）；`npctl status` 新增 `oc tun patch` 行显示补丁是否在位。
- 建议使用 `fake-ip-tun`，不建议 `redir-host-tun`：hook 把 nameserver 固定为国内 DoH 且删除 fallback，redir-host 下被污染/黑洞的国内解析结果会命中 `china_ip_route`/`localnetwork` 直接 RETURN，绕过 utun。

切换 TUN 后建议跑一次：

```sh
./scripts/npctl status          # run mode / proxy chain / utun / bindings
ssh Apollo 'tail -20 /var/log/np_watchdog.log'
ssh Apollo 'iptables -t mangle -S openclash | head'   # 需 root
```

回滚到 fake-ip：在 LuCI 把运行模式改回“增强模式”，配置会重建 nat 链；`np_chain_ok` 自动切回 nat 判断，无需再改脚本。

## wan1 健康检查与 LTE 故障转移（np_wan_guard.sh，每分钟）

校园网封公网 ICMP，`ping 223.5.5.5` 不可作为健康判据；这里用 HTTP 204 探测（默认 `wifi.vivo.com.cn` / `connectivitycheck.platform.hicloud.com`，与 net_watch 一致）。

- 探测本身通过“校园网源地址 + 独立路由表 17001”强制走 wan1（`ip rule priority 90 from <campus_ip> lookup 17001`），因此默认路由已经切到 LTE 时仍能测到真实的校园网状态。
- 连续 `FAIL_N=3` 次失败 → 临时加一条 `default via <LTE gw> dev eth2 metric 1` 覆盖路由，直连走 LTE；连续 `OK_N=3` 次通过 → 删除覆盖，切回 wan1。状态存 `/var/run/np_wan.state`。
- **物理链路**：`/etc/hotplug.d/iface/30-np-wan-link` 监听 `wan` 接口事件，延迟 3 秒确认 `eth0` 载波，真断/接回各推一次钉钉；guard 每分钟也检查载波兜底，两者共用 `/var/run/np_wan_linkdown` 防重复。手动 `ifup wan` 不会误报。
- **默认出口静默走 LTE**：guard 每分钟检查 `ip route get 8.8.8.8`。若健康检查正常（FAILC=0）但主默认路由连续 2 分钟不是 `eth0`，立即告警并附诊断（原因、路由、链路、Top 会话），恢复后再通知一次。专门覆盖“探测走独立路由表所以看着正常、直连流量却悄悄用 SIM”的情况（2026-11-16 的 90GB 事故）。
- **诊断片段**：`np_diag.sh` 输出原因分类（载波断开 / 路由 dead / 路由缺失 / guard 切换）、基础路由与链路状态、以及按累计字节排名的 Top 3 LAN 会话（带 DHCP 主机名），挂到切 LTE、LTE 流量异常、路由修复等告警里。
- 每次切换、路由修复、nat 链自愈都会发通知；另外每分钟采样 eth2 接收字节，单次超过 `LTE_ALERT_MB_PER_MIN`（默认 200MB）才告警——只抓大流量下载，日常视频/更新（约 50–150MB/min）不打扰。
- 慢速泄漏窗口告警默认关闭（`LTE_WINDOW_ALERT_MB=0`）；需要时把 `LTE_WINDOW_MIN`/`LTE_WINDOW_ALERT_MB` 设回正数即可。
- 每日总量：`LTE_DAY_ALERT_MB` 默认只留 `10240`（10GB）一个高位安全阀，防止 kmwan/路由类事故跑爆 SIM；正常日用不会触发。留空 = 关闭。状态在 `/var/run/np_lte_day`。
- 单分钟突发节流：`LTE_SURGE_THROTTLE_MIN`（默认 10）分钟内最多一条，避免一次下载刷屏（日志仍逐分钟记录）。
- `npctl status` 会显示 `wan guard mode: wan1/lte (ok/fail)`。

## 通知配置（钉钉 / webhook / 邮件）

本机 `~/.config/net_policy/np_notify.conf`（`chmod 600`，模板见 `runtime/np_notify.conf.example`），填好后：

```sh
./scripts/npctl notify   # 推到路由器 /etc/openclash/np/np_notify.conf 并发测试消息
```

- 钉钉：群设置 → 智能群助手 → 添加机器人 → 自定义，安全设置建议“加签”，把 webhook 和 `SEC...` 填进 `DINGTALK_WEBHOOK` / `DINGTALK_SECRET`；用“自定义关键词”则填 `DINGTALK_KEYWORD`。2026-11-16 已用加签模式实测通过（`/var/log/np_notify.log` 里 `dingtalk ok errcode=0`）。
- 邮件：固件已预装 ssmtp（`/usr/sbin/sendmail → ssmtp`），在 `/etc/ssmtp/ssmtp.conf` 填 SMTP 认证即可；也可 `opkg install msmtp` 后填 `MAIL_TO` / `MAIL_FROM`。
- 也支持 `GENERIC_WEBHOOK`（POST `{"title","text"}`），可接 n8n 等。
- 钉钉消息使用 markdown（`### 标题` + `- **字段**：值` 列表），标题会作为会话列表预览；同一内容 30 分钟内只发一次（基于标题+正文的 md5，时间为分钟粒度）。未配置渠道时只写 `/var/log/np_notify.log`。
- 通知统一模板：断线/接回/切 LTE/切回/路由修复/链自愈/LTE 流量异常；LTE 相关告警自动附带 `np_diag.sh` 的诊断字段。

## 校园网 ICMP 与 GL 多 WAN（kmwan）—— 2026-11-16 停用

GL 固件的 kmwan 是 ICMP 探测型多 WAN（`mode failover`）。校园网对公网 ICMP 全部丢弃（TCP 正常），2026-11-14 曾把 wan 探测目标改成校园网关并保持启用，但它并不可靠：

- 2026-11-16 10:45 wan DHCP 续租后，kmwan 把 wan 重加为 cell，但探测（`ping 10.20.1.1`）始终 0 回复（`/proc/gl-kmwan/status` 里 `TX packets=1 RX packets=0 online:false`，用户态 ping 网关却正常），于是把默认路由标成 `dead`，所有流量（包括 `GEOIP,CN` 直连，例如当天的守望先锋 ~90GB 下载）静默走了 LTE/SIM。
- 结果：eth2 44 小时收 96.8GB，机场订阅只用了 28.6GB（瞬云）/ 未变（吹雪云），差额全是直连流量。

处理：**停用 kmwan**，路由交给 netifd 的 metric（wan1=2，eth2=4）和看门狗兜底：

```sh
uci set kmwan.global.enable=0
uci commit kmwan
/etc/init.d/kmwan stop
```

`npctl on` 会自动做这一步，`npctl off` 会恢复 `enable=1`。

代价与边界：

- kmwan 的 L3 探测由本项目接管：`np_wan_guard.sh` 用 HTTP 204（而不是 ICMP）判断 wan1，连续失败后临时切 LTE 并通知；wan1 网线断开时 netifd 仍会按 metric 直接走 eth2。代理节点仍由 `np_probe` 分类，走不通的绑 eth2。
- 排查"直连出口变成 SIM"：`ip route show default` 看 `dead`、`ip route get 110.242.69.21` 看 dev、`/proc/gl-kmwan/status`（kmwan 停用后不再变）、`tail /var/log/np_watchdog.log`。

## 验证记录（2026-11-14）

分类（wan1 上做完整协议握手）：

| 机场 | wan1 可达 | eth2 可达 |
|---|---|---|
| 瞬云（30 节点） | 0 | 28 → 重试后 30 |
| 吹雪云（25 节点） | 0（上午） | 16 |
| 吹雪云（切换后复测） | 18 | 7 个绑定 eth2 |

端到端（本机作为 LAN 客户端，瞬云）：

- `google.com/generate_204` → 204，`github.com` → 200，`youtube.com` → 200，`baidu.com` → 200
- 代理出口由自动选择节点决定（出口 IP 略）
- 国内直连出口为校园 wan1 NAT 地址；SIM 出口为运营商 NAT 地址（eth2）
- DNS 返回 fake-ip（198.18.0.x）

复原验证：

- `pause` 后 GitHub 超时、百度正常，`/usr/share/openclash/np` 与名单文件均已删除；
- hook 与 `/etc/crontabs/root` 的 sha256 与基线完全一致；
- `off` 后 `uci show openclash` 的关键键值与基线一致（enable=0，geo 更新标志恢复为 1）。

重启验证（2026-11-14 16:36 重启）：

- `enable=1` + `S99openclash` 使 OpenClash 自动启动，hook/cron/名单均持久化；
- 重启后配置切换到了吹雪云，执行 `npctl probe` 后自动适配并恢复，LAN 访问正常（代理出口正常）。

## 已知限制

- 订阅若使用 `proxy-providers` 而不是内联 `proxies`，当前 hook 不会给 provider 条目注入 `interface-name`；换到这类机场时需要补充 provider 文件注入逻辑。
- 名单按节点名匹配；机场改节点名会导致旧名单失效，靠下一次探测刷新。
- 若探测时校园网整体故障，所有节点都会被判为 wan1 不可达而绑定 eth2；链路恢复后最多 3 小时（或手动 `npctl probe`）纠正。
- 直连流量不会被静态绑到 eth2：wan1 真实故障时由 `np_wan_guard.sh` 探测后临时切 LTE，并发送通知；SIM 异常大流量也会告警。
- SIM 为计费流量，策略没有额外限速/配额逻辑。

## 故障排查

```sh
./scripts/npctl status
# 核心/链/cron/hook/名单/bindings 一眼可见

ssh Apollo 'tail -100 /tmp/openclash.log'
# hook 输出: "NP overwrite: eth2=N proxies=M changes=..."

# 本机作为 LAN 客户端测试
curl -s -o /dev/null -w '%{http_code}\n' https://www.google.com/generate_204
curl -s https://api.ipify.org                 # 代理出口
curl -s https://myip.ipip.net                 # 国内直连出口（应为校园 IP）

# 防火墙链被冲掉时
ssh Apollo 'sudo /etc/init.d/openclash reload manual'
```

常用 UCI：`openclash.config.enable`、`openclash.config.config_path`、`openclash.config.router_self_proxy=0`、`openclash.config.en_mode=fake-ip`、`urltest_interval_mod=300`。

## 还原到上线前状态

```sh
./scripts/npctl off
```

这一步会：停止并禁用 OpenClash、删除本策略的 hook/cron/watchdog/运行时文件、恢复基线 `/etc/config/openclash` 与 root crontab。若需要连其他文件一起还原，可用 `~/Projects/Apollo/npctl-baseline-20261114-155355/baseline.tar.gz`（需在路由器 `/` 下解包，谨慎操作）。
