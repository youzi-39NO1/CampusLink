# 验证记录

记录日期：2026-10-29。当前验证覆盖离线生产逻辑、Swift 类型检查、arm64 debug 构建与空闲原生界面。实际局域网客户端、完整系统转发及故障恢复尚未完成验收；以下按证据范围记录。

## 2026-10-30 私有恢复目录修复

修复了 TUN 和历史 PF 代码中 `mkdtemp` 返回指针超出 Swift 数组借用生命周期后才转换为字符串的问题。优化后的 SIL 可见旧实现先释放缓冲区、再读取 C 字符串；读取出的空路径可使以 `/` 为工作目录的 Worker 将恢复目录错误定位到根目录。新实现使用共享的 `PrivateRuntimeDirectory`，在 `withUnsafeMutableBufferPointer` 闭包内复制路径，并在读写、权限更改及删除前校验专用路径、实际目录类型、0700 权限、有效用户及 device/inode 身份。

TUN 将网络资源与恢复文件残留分别记录：仅文件清理失败时保持失败诊断和恢复目录，但不再把核心标为活跃；恢复目录权限后可再次清理。接管路由已确认撤销后的恢复记录写入错误不会阻止后续核心停止。停止后清空旧 TUN 标识，已记录的接口索引不匹配时也不会把同名替换接口当作本轮资源。PF 同样保留文件清理失败诊断，规则／启用引用已撤销后不重复释放引用。

| 检查 | 结果 | 范围 |
| --- | ---: | --- |
| `bash scripts/test-private-runtime-directory.sh` | 12／12 通过，`swiftc -O` | 包含 256 轮创建、恢复记录读写、权限及删除；拒绝根路径、错误前缀、路径逃逸、符号链接、目录替换和权限变化；缺失目录可幂等清理，外部哨兵保持原样 |
| `bash scripts/test-tun-cleanup.sh` | 8／8 通过，`swiftc -O` | TUN／LAN 私有文件创建后取消、仅文件清理失败时 inactive、保留旧记录、拒绝覆盖、恢复权限后重试、缺失目录及创建失败；禁止外部命令 |
| `bash Tests/PFLifecycleValidation/run.sh` | 12／12 通过，Release 测试程序 | PF 命令全部模拟；新增文件清理失败回归，验证 inactive、保留记录和重试不重复释放 PF 引用 |
| `bash scripts/test-tun-routes.sh` | 68／68 通过 | 本轮重跑；精确路由归属、接口替换、撤销失败与撤销后复核均使用模拟输入 |
| Worker 集成类型检查、脚本语法及差异空白检查 | 通过 | `test-tun-cleanup.sh` 末尾对全部生产 Worker 源码执行 `swiftc -typecheck`；三份相关脚本通过 `bash -n`，`git diff --check` 通过 |

上述离线修复阶段仅在临时目录编译和运行测试程序，没有构建、打包、安装或启动新 App，没有启动代理核心、执行真实 PF／路由修改或删除现有网桥与虚拟接口。以上不代表旧版 App 的残留会话已恢复；实际管理员 Worker 的完整启动、停止和异常恢复仍待真实网络验收。

### 后续授权的本机安装验证

用户随后要求修复 `/Applications/CampusLink.app`。执行 `bash scripts/build.sh --arch arm64 --core-dir .build/release-custom-core/arm64`，arm64 Release 增量编译成功（Swift 构建阶段 8.13 秒），复用原发布的 mihomo `v1.19.33`、`with_gvisor,no_easytier` 核心。App、Worker、历史 provider 和核心均为 arm64；plist、严格深度签名及签名后核心哈希校验通过。

已替换 `/Applications/CampusLink.app` 并打开空闲概览，确认保留暴力聚合档及 128 个出口的配置，显示“系统聚合未启动”。安装后的 Worker 与新打包产物哈希一致，且不同于旧版 Worker；本地版本号仍为 `0.3.0`。再次核验安装签名和核心哈希后移除临时旧 App 备份。构建日志与安装回执保存在本地 `.build/install-fix-arm64.log` 和 `.build/local-install-receipt.json`，不作为公开源码内容。

本次安装没有启动 Worker／核心或启用网络接管，没有删除旧会话遗留的网桥、虚拟接口或恢复记录，真实清理与转发行为尚未在线验收。

### 后续授权的旧会话资源清理

用户随后授权删除遗留网络资源。依据旧会话 `D715361C` 的创建日志、128 个出口的 IP／MAC 记录以及当前接口索引、peer 配对和网桥成员，逐项核对并通过 macOS 管理员授权清理：`feth100`–`feth355` 共 256 个接口、`bridge102`、128 条作用域默认路由及 128 条作用域子网路由。只删除精确路径、root 归属、0700 和 device/inode 符合记录的空目录 `/private/var/run/campuslink-tun.XkGvbh`；保留恢复诊断日志和生产锁文件。

清理脚本在最后处理物理网卡前遇到 `en16` 接口状态变化，按身份保护规则暂停。重新核对后所有 feth 已消失、旧网桥已空、`en16` 身份及 MAC 与原记录一致，随后只销毁空网桥并以 `rmdir` 移除空目录，没有修改或销毁物理网卡。最终确认目标接口及其 IPv4 路由全部消失，所有保留接口的索引一致，默认路由继续通过 `en0`，原系统代理配置保持；`en16` 最终恢复 active、1000baseT。直连 HTTPS 检查返回 HTTP 200。

修复版 `/Applications/CampusLink.app` 已重新打开；没有启动 Worker／核心或再次接管网络。该次人工清理验证的是旧资源的归属和移除结果，不代表新 Worker 的完整启动／停止流程已经在线验收。详细清理日志、前后快照与结果保存在本地 `.build/stale-network-cleanup-20261030/`，不加入公开源码。

## 构建与静态检查

| 检查 | 结果 | 范围 |
| --- | --- | --- |
| `swift build --configuration debug --arch arm64` | 通过，该次构建 3.34 秒 | 当前包含 LAN 代理的 debug 版本；不代表干净构建耗时 |
| 可执行文件架构 | 全部为 arm64 | App、Worker、保留的 Network Extension provider、内置 mihomo |
| 应用签名检查 | `codesign --verify --deep --strict` 通过 | 本地临时签名预览，不代表 Developer ID 公证 |
| 核心完整性 | 签名后 SHA-256 与打包 manifest 一致 | 固定 mihomo `v1.19.33` |
| Swift 语法及类型检查 | 通过 | `CampusNetwork`、`CampusWorker`、`CampusLink`、`CampusFlowProvider` 全目标 |

当前 SDK 对兼容 macOS 13 的部分 SwiftUI `onChange` 用法及历史 Network Extension API 提示弃用警告；未出现类型错误。未将全套 XCTest、release 或 x86_64 构建记录为通过。

## 离线回归

| 命令 | 最近记录 | 验证内容 |
| --- | ---: | --- |
| `bash scripts/test-lan-proxy-config.sh` | 89／89 通过 | 生产配置生成、探测／最终监听、TCP-only、认证与冒号密码、CIDR／掩码／端口边界、旧配置兼容、三档容量和原 TUN 关键字段 |
| `bash scripts/test-lan-proxy-readiness.sh` | 67／67 通过 | 生产就绪 helper 对运行配置、认证用户名、来源网段和精确监听 PID／IP／端口的判断，含通配、多端点和畸形输出拒绝 |
| `bash scripts/test-tun-routes.sh` | 68／68 通过 | 生产精确路由组件的归属读取、合法回落、输出异常、接口替换、删除失败与删除后仍存在 |
| `bash scripts/test-arp-probe.sh` | 10／10 通过，前一阶段记录 | 生产 ARP 调度循环的 384 包延迟、限速、末包完整监听、预算、错误计数和取消 |

这些脚本在临时目录编译测试程序，使用生产源码和可控输入。路由与接口索引使用模拟值，ARP 使用可控时钟与注入的收发操作，监听检查使用文本 fixtures；不会启动应用／核心、发送 ARP、读取真实路由或开放网络监听。ARP 的 10 项结果属于此前同一实现的已执行记录，未在最近 LAN 构建时重跑。

可在 macOS 仓库根目录复跑上述四个脚本。独立回归不依赖 XCTest；其通过不等同于真实管理员 Worker 或网络服务验收。

## 原生界面观察

已打开当前 arm64 debug 应用，确认空闲概览可见已存出口与“系统聚合未启动”。高级面板仅显示“仅创建出口”和“局域网分流代理”，LAN 默认端口为 `18798`，认证开启，密码保持遮罩，未显示凭据读取错误；PF 和 Network Extension 入口已移除。

该次 UI 检查没有修改 IP、档位或认证设置，没有显示或编辑密码，没有点击网络启动。进程观察只有 GUI，没有启动管理员 Worker 或核心。它验证了新入口和空闲状态展示，未验证运行期流量动画、实际认证或转发。

## 已核验的实现约束

- 固定核心源码确认：显式 listener 省略 `users` 会继承顶层认证及来源网段过滤；`users: []` 会关闭该 listener 的认证，不能作为等价写法；`udp: false` 不创建 UDP listener。
- 核心 `/configs` 只回传认证用户名，不回传密码。就绪 helper 不把运行配置读回当作真实密码验证；还需确认精确监听属于本轮存活的核心。
- 系统 TUN 启动前保留全量路由冲突检查，运行与停止改为两条 `/1` 的精确查询。停止归属不明时不继续删除依赖资源。
- LAN 不创建 utun 或系统 `/1`，先以回环配置检查出口，再开放通过池的最终监听；仍需创建出口网桥与作用域路由。
- 密码不写入普通 UserDefaults。钥匙串操作在后台串行执行，密码编辑合并保存；退出时等待待保存任务，保存失败取消退出。异步凭据回填不参与 IP 探测配置冲突判断。
- 只有 LAN 启动请求携带完整代理密码；Worker 读入后删除一次性请求，App 在未启动或收到终态时兜底删除。恢复记录不保存密码，核心日志与诊断导出进行凭据脱敏。

以上为源码审查和离线证据。钥匙串权限提示、并发编辑及退出操作没有进行专门的真实故障注入测试。

## 尚未完成的网络验收

以下内容不得据上述构建、UI 或离线结果宣称通过：

- 真实 LAN 客户端的 HTTP、HTTPS CONNECT、SOCKS5 TCP、正确／错误密码以及跨子网拒绝。
- 多客户端、多连接的出口分布、单连接出口保持、有效吞吐、CPU 与能耗比较。
- 系统 TUN 的完整 TCP／UDP 回程、DNS 行为、本地网段访问和 IPv6 旁路；LAN 当前不支持 UDP 转发。
- 128 出口的持续运行、资源占用、取消及长期健康检查。此前曾观察到 384／384 ARP 和 127／128 出口通过 HTTPS 预检，但启动成功不是持续运行的验收。
- 核心异常退出、接口替换、地址变化、断网、睡眠唤醒、应用退出及工作进程意外结束后的完整恢复。
- 与其他 VPN／TUN、系统防火墙、不同 VLAN 或显式绑定 socket 的共存行为。

验收时应分别记录客户端业务结果、实际源 IPv4／MAC、连接分布和停止后资源归属。接口字节计数包含控制报文，单一 HTTPS 目标也不能代表所有协议或整个互联网的可达性。
