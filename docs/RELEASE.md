# 构建与发布

CampusLink（超级链路）面向 macOS 13 及以上版本，提供本机 IPv4 系统聚合、局域网 HTTP／HTTPS CONNECT／SOCKS5 TCP 代理和“仅创建出口”三个互斥入口。内置 mihomo 用于直连多出口调度，不包含远端代理节点或订阅。PF 与 Network Extension 的历史实现仍在源码和打包结构中，当前 UI 与菜单不提供这些入口。

## v0.3.0 实验预览

[GitHub Releases](https://github.com/youzi-studio/CampusLink/releases) 提供 Apple Silicon 和 Intel 两种架构的应用 ZIP、SHA-256 校验文件及对应源码材料。普通用户只需下载与 Mac 架构匹配的应用 ZIP；源码附件供审查、修改和重新构建使用，运行应用不需要额外下载核心或源码。

| 应用资产 | 适用设备 |
| --- | --- |
| `CampusLink-0.3.0-arm64.zip` | Apple Silicon Mac |
| `CampusLink-0.3.0-x86_64.zip` | Intel Mac |
| `CampusLink-0.3.0-source.tar.gz` | 此版本 CampusLink 源码 |
| `mihomo-v1.19.33-CampusLink-source.tar.gz` | 应用内自编译核心的对应源码和重建材料 |
| 每个 ZIP／源码包对应的 `.sha256` 文件 | 校验下载文件 |

应用使用 ad hoc 临时签名，**尚未经过 Apple 公证**，Gatekeeper 可能阻止首次打开。运行时创建出口和启动 TUN／LAN 服务仍需管理员授权。Intel 包在 Apple Silicon 主机上交叉构建，尚未在 Intel 真机验收；macOS 13 为目标部署版本，不代表已在所有 macOS 版本和设备上完成测试。真实系统转发、LAN 客户端、持续运行和故障恢复的验证范围见[验证记录](VALIDATION.md)。

## 本地构建

需要 macOS 13 或更高版本、Swift 5.9 或以上工具链及 macOS SDK、Python 3，以及 `codesign`、`plutil`、`ditto`、`tar`、`shasum`、`iconutil`、`xattr` 和 `lipo`。可安装 Xcode 或 Apple Command Line Tools。默认构建在缺少缓存时需要联网获取固定核心、许可证与上游源码归档。

```sh
bash scripts/build.sh --arch arm64
bash scripts/build.sh --arch x86_64
```

省略 `--arch` 时使用主机原生架构。脚本生成 Release 应用包、ZIP、校验文件和项目源码归档：

```text
dist/arm64/CampusLink.app
dist/x86_64/CampusLink.app
dist/CampusLink-0.3.0-<arch>.zip
dist/CampusLink-0.3.0-<arch>.zip.sha256
dist/source/CampusLink-0.3.0-source.tar.gz
```

同一架构的旧应用与同名 ZIP 会被替换，另一架构的产物保留。脚本不会安装应用、启动网络接管或上传 GitHub。直接执行 `swift build` 只生成 Swift 可执行文件，不会生成内置核心、许可证和签名清单齐全的 `.app`。

## v0.3.0 核心构建

源码开发的默认路径仍由 `scripts/fetch-core.py` 下载固定的 mihomo `v1.19.33` 官方资产；其官方资产 SHA-256 只校验该下载输入，**不代表本次预发布应用内的自定义核心**。

v0.3.0 发布核心从 MetaCubeX/mihomo `v1.19.33` 源码构建，固定使用 Go `1.26.10`、`with_gvisor,no_easytier` 标签和 vendor 依赖。`no_easytier` 排除带有可选 WASM 对应源码缺口的 EasyTier 组网路径；CampusLink 没有该功能入口，也不使用 EasyTier，因此本项目的本机多出口调度、TUN 转发和局域网代理行为不变。`with_gvisor` 保留本项目所需的 gVisor 协议栈。构建使用 `CGO_ENABLED=0`、`GOTOOLCHAIN=local`、`-mod=vendor`、`GOPROXY=off` 和 `GOSUMDB=off`，Intel 核心同时设置 `GOAMD64=v1`。

使用 Release 中提供的核心源码及 vendor 材料、匹配的 Go 工具链，执行：

```sh
bash scripts/build-mihomo-core.sh \
  --source-dir /path/to/mihomo-source \
  --arch arm64 \
  --output /path/to/core/arm64/mihomo \
  --go /path/to/go/bin/go
```

Intel 构建将 `--arch` 改为 `x86_64`。脚本为核心生成构建信息及 JSON 清单；随后通过 `scripts/build.sh --core-dir` 指定发布用本地核心目录，目录要求与参数以 `bash scripts/build.sh --help` 为准。`CAMPUSLINK_CORE_BUILD_TIME` 可固定核心版本信息中的构建时间；相同源码和参数并不意味着 Apple 签名后的应用归档逐字节相同。

## 核心完整性与签名

打包前检查核心清单与目标架构，核心被复制至 `Contents/Resources/mihomo`。签名顺序为：

1. 签名 Worker、mihomo 和保留的历史系统扩展。
2. 严格校验核心，将实际已签名核心 SHA-256 写入 `mihomo-manifest.json` 的 `bundled_binary_sha256`。
3. 签名宿主应用，再执行严格深度验证。

核心构建清单描述未签名构建结果，应用 manifest 中的 `bundled_binary_sha256` 描述实际分发文件。官方资产哈希、自定义构建哈希和签名后哈希不能互换。不要使用 `codesign --deep` 重新签名宿主，它可能改变子程序并使 manifest 失效；`--deep` 仅用于最终验证。管理员工作进程执行前还会检查核心副本的实际哈希和签名。

脚本保留正式签名参数，供具备对应 capability、证书和 provisioning profile 的发布者使用，详见 `bash scripts/build.sh --help`。该路径尚未在本项目当前环境完成验收，脚本也不会自动提交 Apple 公证。当前运行入口无需启用 Network Extension；管理员网络授权和 Apple 分发签名是不同前提。

## 对应源码与许可证

项目和 mihomo 均采用 GPL-3.0。与应用 ZIP 同次发布的材料包括 CampusLink 对应源码、mihomo `v1.19.33` 源码及匹配的 vendor 依赖、Go `1.26.10` runtime 对应源码与许可、核心构建脚本和必要构建材料。核心源码材料移除未用于此构建、仅含二进制的 `.wasm`／`.dll` 文件，保留对应源码和许可证；不应把这些文件描述成可审查的源代码。

发布时须核对归档内容与实际核心的依赖及构建清单一致。上游链接、`go.mod`、`go.sum` 和哈希本身不能代替完整对应源码。默认 `fetch-core.py` 只准备上游主源码归档，不自动汇集全部依赖，因此不能仅凭默认构建输出就认为满足了所有二进制分发要求。用户配置、日志、签名证书和 provisioning profile 不加入公开源码附件。

其他许可与来源见[第三方声明](../THIRD_PARTY_NOTICES.md)；网络实现及验收范围见[网络设计](NETWORK_DESIGN.md)、[局域网代理](LAN_PROXY.md)和[验证记录](VALIDATION.md)。
