# 构建与发布

CampusLink（超级链路）当前以源码形式公开。项目面向 macOS 13 及以上版本，内置 mihomo v1.19.33，负责 IPv4 多出口直连调度；不包含远端代理节点、订阅或翻墙配置。当前界面提供系统 IPv4 聚合、局域网 HTTP／HTTPS CONNECT／SOCKS5 TCP 代理和“仅创建出口”三个互斥入口。PF 与 Network Extension 的历史实现仍在源码和打包结构中，但当前 UI 与菜单不再提供这些入口。

本仓库不提供官方二进制或公证包。构建脚本会在本机生成应用、校验清单、ZIP 和源码归档；这些输出用于本地开发。分发二进制前，发布者还需完成第三方源码、许可证和分发验证。

## 构建前提

- macOS 13 或更高版本。
- Swift 5.9 及以上工具链和 Apple Command Line Tools。普通 `swift build` 可用于编译目标；完整 `.app` 由打包脚本生成。当前已执行验证的工具链见[验证记录](VALIDATION.md)。
- Python 3、`codesign`、`plutil`、`ditto`、`tar`、`shasum`、`iconutil`、`xattr` 和 `lipo`。
- 首次构建若本地没有固定核心缓存，需要联网从 MetaCubeX 官方 Release 获取 mihomo、许可证和固定版本源码归档。

应用运行时的 TUN 和局域网代理路径由管理员工作进程创建网络资源，需要用户在 macOS 授权提示中批准。普通预览包使用 ad hoc 签名，不需要付费 Apple Developer 账号即可在本机进行开发测试，但不提供 Developer ID、公证或 Gatekeeper 分发能力。TUN／LAN 的管理员授权与 Network Extension 的正式签名、profile 和系统批准是不同前提。

## 本地构建

```sh
bash scripts/build.sh --arch arm64
bash scripts/build.sh --arch x86_64
```

省略 `--arch` 时使用当前主机的原生架构。当前脚本版本为 `0.3.0`，输出为：

```text
dist/arm64/CampusLink.app
dist/x86_64/CampusLink.app
dist/CampusLink-0.3.0-arm64.zip
dist/CampusLink-0.3.0-x86_64.zip
dist/CampusLink-0.3.0-<arch>.zip.sha256
dist/source/CampusLink-0.3.0-source.tar.gz
```

同一架构的旧 `dist/<arch>/CampusLink.app` 和同名 ZIP 会被替换；脚本不会删除另一架构的包，也不会上传或发布文件。构建脚本执行 Release 构建，且会将打包所需的 `CampusFlowProvider` 历史系统扩展放入应用包；这不表示当前 UI 可激活 Network Extension。

直接执行 `swift build --configuration release --arch arm64` 只生成 Swift 可执行文件，不会生成完整应用包，也不会复制 mihomo、嵌入许可证或生成签名清单。

## 固定核心与签名

`scripts/fetch-core.py` 只接受固定的 mihomo `v1.19.33` 官方资产：Apple Silicon 使用 `mihomo-darwin-arm64-v1.19.33.gz`，Intel 使用 `mihomo-darwin-amd64-compatible-v1.19.33.gz`（`GOAMD64=v1`）。资产、源码归档和许可证的 SHA-256 固定在脚本和 [第三方声明](../THIRD_PARTY_NOTICES.md) 中；获取阶段不会执行下载的核心。

打包时核心复制到 `Contents/Resources/mihomo`，并生成 `mihomo-manifest.json`。签名顺序必须保持为：

1. 签名 `CampusWorker`、mihomo 和系统扩展。
2. 严格校验已签名的 mihomo。
3. 将已签名核心的 SHA-256 写入 manifest 的 `bundled_binary_sha256`。
4. 最后签名宿主应用，再执行严格的深度校验。

不要使用 `codesign --deep` 重新签名宿主；它可能重新签名子程序并使 manifest 中的核心哈希失效。`--deep` 只用于最终验证。管理员工作进程还会把核心复制到 root 所有的私有运行目录，核对清单中的实际哈希和代码签名后再执行，不能直接运行普通用户可替换的应用路径。

## 正式签名

脚本保留正式签名参数，供具备对应 Apple capability 的发布者使用：

```sh
bash scripts/build.sh --arch arm64 \
  --identity 'Developer ID Application: Your Name (TEAMID)' \
  --team-id TEAMID0000 \
  --app-profile /absolute/path/host.provisionprofile \
  --extension-profile /absolute/path/extension.provisionprofile
```

宿主和历史系统扩展需要匹配的 Team ID、App ID、capability 与 provisioning profile。`scripts/system-routing.py prepare` 会在构建前检查签名材料；只提供 identity 不足以完成该分支。正式签名路径尚未在本项目当前环境完成验收，不应据此声称已通过公证或可直接分发。脚本不会自动安装、激活 Network Extension、提交 Apple 公证或上传 GitHub。

## 验证边界

已执行的源码、配置、LAN 就绪、精确路由和本地签名检查，以及尚未完成的真实 LAN 客户端、UDP、持续 128 出口和 Intel 真机项目，均记录在 [当前验证记录](VALIDATION.md)。文档中的离线检查不等于真实系统接管已经验收；真实测试需要管理员授权并会改变网络状态。

当前默认标准模式为 10 个出口；低功耗、标准、暴力聚合分别支持 10、32、128 个出口。按连接分流不会拆分单条 TCP 连接，也不是 LACP，增加出口不保证单连接吞吐线性增加。

## GPL 与发布材料

项目代码采用 GPL-3.0，固定核心也为 GPL-3.0。发布任何包含 mihomo 的二进制时，必须同时提供与确切版本匹配的 CampusLink 源码、mihomo 主源码、所链接依赖的对应源码、版权与许可证，以及 GPL 第 6 节要求的构建和安装材料。上游链接、`go.mod`、`go.sum` 或校验哈希不能单独替代完整对应源码。构建脚本准备的是 mihomo 主源码归档，不会自动汇集全部 Go 依赖源码。

请同时阅读 [第三方声明](../THIRD_PARTY_NOTICES.md)、[网络设计](NETWORK_DESIGN.md)、[局域网代理说明](LAN_PROXY.md) 和 [当前验证记录](VALIDATION.md)。当前公开仓库只发布源码，不把本地构建产物、签名证书、profile、用户配置或私有测试记录加入源码归档。
