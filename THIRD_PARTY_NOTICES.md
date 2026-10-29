# 第三方声明

CampusLink 使用本项目的 Swift 代码、macOS 系统组件，以及下述独立进程形式的 mihomo 核心。本项目采用 [GPL-3.0](LICENSE) 许可。

## mihomo v1.19.33

- 项目及版权归属：MetaCubeX/mihomo 项目及其贡献者。
- 官方仓库：https://github.com/MetaCubeX/mihomo
- 固定源码版本：[v1.19.33](https://github.com/MetaCubeX/mihomo/tree/v1.19.33)。
- 许可证：[GNU General Public License, Version 3](https://github.com/MetaCubeX/mihomo/blob/v1.19.33/LICENSE)。

CampusLink 将 mihomo 作为独立进程，用于 IPv4 TUN 接管或局域网 HTTP／SOCKS5 TCP 代理，将新连接分配给绑定不同本机接口的 DIRECT 出口。不需要远端代理节点或订阅。项目不从其他代理客户端的安装目录复制核心，不采用这些客户端的名称或图标。

### v0.3.0 预发布核心

v0.3.0 应用内置从固定 mihomo `v1.19.33` 源码自行构建的核心，使用 Go `1.26.10`、`with_gvisor,no_easytier` 标签和 vendor 离线依赖。`no_easytier` 排除带有可选 WASM 对应源码缺口的 EasyTier 组网支持；CampusLink 不提供或使用 EasyTier，因此本机多出口调度、TUN 转发和局域网代理功能不变。`with_gvisor` 保留本项目使用的 gVisor 协议栈。构建参数、工具链、架构和未签名核心 SHA-256 记录在随构建生成的清单中。Intel 核心以 `GOAMD64=v1` 构建，但尚未在 Intel 真机验收。

核心使用 `scripts/build-mihomo-core.sh` 构建，经 `scripts/build.sh --core-dir` 纳入应用。发布时与应用 ZIP 一并提供 CampusLink 源码、mihomo 主源码及 vendor 依赖、Go runtime 对应源码及许可、核心构建脚本和必要构建材料。核心源码材料移除本次构建不使用、仅含二进制的 `.wasm`／`.dll` 文件，并保留对应源码和许可证。普通用户只需下载匹配架构的应用 ZIP；源码附件用于审查、修改与重新构建。

第三方模块及 Go runtime 的版权和许可归各自权利人；对应声明保留在源码附件中的 `LICENSE`、`NOTICE`、版权文件及相关目录中。发布者应核对这些材料覆盖实际链接的代码，不能仅以 `go.mod`、`go.sum`、上游链接或哈希代替完整对应源码。

### 官方资产下载路径

源码构建默认仍通过 `scripts/fetch-core.py` 获取固定的官方资产。以下 SHA-256 仅校验该路径的官方压缩输入，**不代表 v0.3.0 自定义核心或应用签名后的核心哈希**。

| 架构 | 官方资产 | 压缩包 SHA-256 |
| --- | --- | --- |
| Apple Silicon | `mihomo-darwin-arm64-v1.19.33.gz` | `060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6` |
| Intel | `mihomo-darwin-amd64-compatible-v1.19.33.gz` | `eefe967b74312f70b64efa0dfa54929d00c7af8e94416e1b12df09863a40f35b` |

这些哈希沿用 0.1 版本核对的官方 GitHub Release API `digest`。Intel 官方默认输入采用 `GOAMD64=v1` 的 compatible 构建；无后缀的 `darwin-amd64` 使用 v3 指令集，不能替代兼容构建。

固定上游源码归档来自：

`https://codeload.github.com/MetaCubeX/mihomo/tar.gz/refs/tags/v1.19.33`

其 SHA-256 为 `e7c596b37ff27ec487d19b1920f73e0c97a78067ea35766530ee9659ade72711`。固定 `LICENSE` SHA-256 为 `3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986`。下载脚本校验归档中的 `LICENSE`、`go.mod`、`go.sum`、`Makefile` 和许可证全文，获取阶段不会执行下载的核心。该脚本只准备主源码归档，不自动汇集全部 Go 依赖，不能替代自定义发布核心的完整对应源码材料。

### 应用内完整性记录

`Contents/Resources/Licenses/mihomo-LICENSE` 包含 GPL 全文。`Contents/Resources/mihomo-manifest.json` 记录固定版本、架构和核心来源；`bundled_binary_sha256` 校验实际内置的已签名核心。官方下载路径的 `unpacked_binary_sha256` 描述签名前的官方输入，自定义核心的构建清单描述自行构建结果，三者不能混用。应用按“签名核心 → 写入实际哈希 → 签名宿主”的顺序封装。

本项目与 mihomo 均采用 GPL-3.0；二进制分发须同时满足 GPL 第 6 节的完整对应源码及必要构建和安装材料要求。详细流程见[构建与发布](docs/RELEASE.md)。

## macOS 系统组件

CampusLink 调用 SwiftUI、AppKit、Foundation、Network、NetworkExtension、SystemExtensions、Security 和系统 libpcap 等公开系统接口。libpcap 用于 ARP 冲突探测，通过系统动态库调用，不随应用分发其库二进制。系统框架和组件的版权属于各自权利人，使用公开接口不表示 Apple 认可本项目。

## 历史版本

当前没有 Yams、CYaml 或 libyaml Swift 包依赖，配置由项目代码生成。0.1 历史版曾分发 Yams 6.1.0，对应归属和许可证保留在 [0.1 第三方声明](docs/THIRD_PARTY_NOTICES-0.1.md)。继续分发旧二进制时仍须满足其对应版本的源码与许可义务。
