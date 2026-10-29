# 第三方声明

CampusLink 使用本项目的 Swift 代码、macOS 系统组件，以及下述独立分发的 mihomo 核心。本项目采用 [GPL-3.0](LICENSE) 许可。

## mihomo v1.19.33

- 项目及版权归属：MetaCubeX/mihomo 项目及其贡献者。
- 官方仓库：https://github.com/MetaCubeX/mihomo
- 固定版本：`v1.19.33`。
- 官方发布：https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.33
- 许可证：GNU General Public License, Version 3（GPL-3.0）。
- 固定版本许可证：https://github.com/MetaCubeX/mihomo/blob/v1.19.33/LICENSE
- 固定版本源码：https://github.com/MetaCubeX/mihomo/tree/v1.19.33

CampusLink 将 mihomo 作为独立进程，用于 IPv4 TUN 接管或局域网 HTTP／SOCKS5 TCP 代理，并将新连接分配到绑定不同接口的 DIRECT 出口。不需要远端代理节点或订阅。构建时获取官方发行二进制，保留其内容后重新代码签名；当前不修改 mihomo 源码。CampusLink 不从其他代理客户端的安装目录复制核心，不采用这些客户端的名称或图标。

`scripts/fetch-core.py` 固定版本、官方来源和以下 SHA-256。获取阶段只检查数据，不运行下载的核心；构建工具校验所有四个可执行文件的目标架构。

| 架构 | 官方资产 | 压缩包 SHA-256 |
|---|---|---|
| Apple Silicon | `mihomo-darwin-arm64-v1.19.33.gz` | `060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6` |
| Intel | `mihomo-darwin-amd64-compatible-v1.19.33.gz` | `eefe967b74312f70b64efa0dfa54929d00c7af8e94416e1b12df09863a40f35b` |

这些哈希沿用 0.1 版本核对的官方 GitHub Release API `digest`。Intel 采用 `GOAMD64=v1` 的 compatible 构建；无后缀的 `darwin-amd64` 使用 v3 指令集，不能替代兼容构建。

对应源码归档来自固定官方标签：

`https://codeload.github.com/MetaCubeX/mihomo/tar.gz/refs/tags/v1.19.33`

归档 SHA-256：`e7c596b37ff27ec487d19b1920f73e0c97a78067ea35766530ee9659ade72711`。固定 `LICENSE` SHA-256：`3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986`。脚本检查归档中的 `LICENSE`、`go.mod`、`go.sum`、`Makefile`，并核对许可证全文。第三方 Go 模块的版权和许可声明以该版本源码、模块清单及其对应模块源码为准，发布方需要保留这些材料和义务。

生成应用内的 `Contents/Resources/Licenses/mihomo-LICENSE` 包含 GPL 全文；`Contents/Resources/mihomo-manifest.json` 记录上游版本、资产、架构、来源、源码及许可证哈希。`unpacked_binary_sha256` 描述签名前的上游输入；`bundled_binary_sha256` 描述应用实际分发的已签名核心，不能将两者混用。构建按“签名核心 → 写入实际哈希 → 签名宿主”的顺序封装。

发布二进制时，在同一发布位置同时提供 `dist/source/mihomo-v1.19.33.tar.gz`、CampusLink 对应源码、许可证和 [构建说明](docs/RELEASE.md)，并按 GPL 第 6 节提供完整对应源码及所需构建材料，包括所链接依赖的对应源码和许可证。上游链接、模块清单或校验哈希不能单独代替完整对应源码；不能仅发布应用 ZIP。若修改核心，应提供修改后的对应源码及修改说明。当前脚本准备上游主源码归档，不自动汇集所有 Go 依赖源码；正式发布前必须完成这一项。

## macOS 系统组件

CampusLink 调用 SwiftUI、AppKit、Foundation、Network、NetworkExtension、SystemExtensions、Security 和系统 libpcap 等 macOS 系统接口。libpcap 用于 ARP 冲突探测，通过系统动态库调用，不随应用分发其库二进制。系统框架与组件的版权属于各自权利人，使用公开接口不代表 Apple 认可本项目。

## 历史版本

当前恢复 mihomo，不恢复 Yams、CYaml 或 libyaml Swift 包依赖；配置由项目代码生成。0.1 历史版同时分发 Yams 6.1.0，对应归属和许可证保留在 [0.1 第三方声明](docs/THIRD_PARTY_NOTICES-0.1.md)。继续分发旧二进制时，仍须满足对应版本的源码与许可证义务。
