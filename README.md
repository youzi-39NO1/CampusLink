<div align="center">
  <img src="docs/assets/app-icon.png" width="112" alt="CampusLink 图标" />
  <h1>CampusLink · 超级链路</h1>
  <p><strong>把多个独立网络出口，组织成一张清晰可见的连接图。</strong></p>
  <p>一张有线网卡 · 多个虚拟出口 · 新连接轮询分流</p>
  <p>
    <a href="https://github.com/youzi-studio/CampusLink/releases/tag/v0.3.0"><img alt="最新版本" src="https://img.shields.io/github/v/release/youzi-studio/CampusLink?include_prereleases&display_name=tag&style=flat-square&color=34b69a" /></a>
    <a href="https://github.com/youzi-studio/CampusLink/releases"><img alt="macOS" src="https://img.shields.io/badge/platform-macOS%2013%2B-1d6470?style=flat-square" /></a>
    <a href="LICENSE"><img alt="GPL-3.0" src="https://img.shields.io/github/license/youzi-studio/CampusLink?style=flat-square&color=486bba" /></a>
    <a href="https://github.com/youzi-studio/CampusLink/stargazers"><img alt="Stars" src="https://img.shields.io/github/stars/youzi-studio/CampusLink?style=flat-square&color=d48b38" /></a>
  </p>
  <p>
    <a href="https://github.com/youzi-studio/CampusLink/releases/tag/v0.3.0"><strong>下载 macOS 版本 →</strong></a>
    &nbsp;·&nbsp;
    <a href="使用说明.md">使用说明</a>
    &nbsp;·&nbsp;
    <a href="docs/NETWORK_DESIGN.md">工作原理</a>
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero.svg" alt="CampusLink 超级链路：独立出口、连接调度、实时可见" width="100%" />
</p>

<p align="center">
  <a href="#下载安装"><strong>获取应用</strong></a> ·
  <a href="#功能一览">功能一览</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#工作方式">工作方式</a> ·
  <a href="#常见问题">常见问题</a>
</p>

> **实验预览**：真实局域网客户端、完整系统转发、长期运行和异常恢复尚未完成全面验收。请在可恢复的测试网络中使用，不要把离线测试或构建成功当作网络可用性保证。已验证范围见[验证记录](docs/VALIDATION.md)。

## 下载安装

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>Apple Silicon</h3>
      <p>适用于 M1、M2、M3、M4 系列 Mac</p>
      <p><a href="https://github.com/youzi-studio/CampusLink/releases/tag/v0.3.0"><strong>查看最新版本与下载文件 →</strong></a></p>
      <p>下载名称包含 <code>arm64</code> 的 ZIP，并校验配套 <code>.sha256</code> 文件。</p>
    </td>
    <td width="50%" valign="top">
      <h3>Intel</h3>
      <p>适用于支持 macOS 13+ 的 Intel Mac</p>
      <p><a href="https://github.com/youzi-studio/CampusLink/releases/tag/v0.3.0"><strong>查看最新版本与下载文件 →</strong></a></p>
      <p>下载名称包含 <code>x86_64</code> 的 ZIP，并校验配套 <code>.sha256</code> 文件。尚未在 Intel 真机上验收。</p>
    </td>
  </tr>
</table>

**首次打开：** 下载并解压 ZIP，将 `CampusLink.app` 移至“应用程序”。本预览采用本地临时签名，尚未通过 Apple 公证；macOS 首次拦截时，可在 Finder 中按住 Control 点按应用并选择“打开”。运行网络功能时，系统会请求管理员授权。

每个版本的发布说明、校验值及对应源码见 [GitHub Releases](https://github.com/youzi-studio/CampusLink/releases)。

## 功能一览

| 出口配置 | 本机聚合 | 局域网共享 | 即时观测 |
| --- | --- | --- | --- |
| 虚拟出口可增删与批量管理 | IPv4 TCP/UDP 新连接轮询分流 | HTTP、HTTPS CONNECT、SOCKS5 TCP | 端口状态、IP 与实时流量 |
| 每出口独立 MAC 与手动 IPv4 | 直连出口，无需远端节点 | 认证默认开启、密码存入钥匙串 | 最多 128 个出口同屏链路图 |
| ARP 冲突探测后自动填入空 IP | IPv6 保持系统原路径 | 单局域网地址，限制来源网段 | 物理协商速率与入池数量 |
| 档位调整时保留备用 IP 配置 | 需管理员授权创建系统网络资源 | 不接管 Mac 的系统网络流量 | 实际收发驱动的链路动画 |

### 一张网卡，多条独立路径

<p align="center">
  <img src="docs/assets/topology.svg" alt="物理网卡分支到独立虚拟出口，由轮询调度新连接供本机或局域网设备使用" width="100%" />
</p>

### 三档出口规模

| 档位 | 最多出口 | 本机 TUN 协议栈 | 适合场景 |
| --- | ---: | --- | --- |
| 低功耗 | 10 | gVisor | 降低界面刷新与动画开销 |
| 标准 | 32 | gVisor | 默认选项，兼顾规模与资源 |
| 暴力聚合（实验） | 128 | mixed：TCP 系统协议栈、UDP gVisor | 实验较大连接池，效果需实测 |

新连接按轮询方式选取出口，连接建立后固定。**单条 TCP 连接不会拆分到多个出口；增加出口也不会提高网卡的协商速率。** 实际多连接吞吐受物理链路、服务器、上游策略、可用地址和并发数限制。本方案不等同于 LACP，也不保证带宽线性增加。

## 快速开始

1. 在“网络设置”选择连接有线网络的物理网卡。
2. 填写真实网关和掩码，为启用的出口手动设置同网段 IPv4，或使用“自动配置 IP”按钮进行 ARP 冲突探测。
3. 需要本机使用时，点击“启动聚合”；需要其他局域网设备显式接入时，在高级面板配置并启动“局域网分流代理”。
4. 首次授权后，等待出口连通性检查完成；使用结束后点击停止，并等待资源清理完成。

**上游网络必须允许同一物理端口使用多个 MAC 和 IPv4。** ARP 无回应不代表 DHCP 租约或地址获得上游授权；CampusLink 不提供 DHCP。完整步骤与排障见[使用说明](使用说明.md)。

## 工作方式

<details>
  <summary><strong>本机系统聚合</strong></summary>

创建专用 TUN，将新建的 IPv4 TCP/UDP 连接交给内置固定版本的 mihomo，并在通过 HTTPS 连通性检查的直连出口间轮询。应用无需设置 HTTP/SOCKS 代理，也无需安装 Clash 或导入远端节点。IPv6 不由该 TUN 接管。

</details>

<details>
  <summary><strong>局域网分流代理</strong></summary>

macOS 在所选私有 IPv4 与端口上开放 HTTP、HTTPS CONNECT 和 SOCKS5 TCP 代理。其他设备需在各自系统或应用内手动填写该地址和端口。默认启用认证，连接来源限定在所选接口的实际子网。该模式不修改 Mac 系统代理，不自动代理局域网设备上的所有应用，不支持 SOCKS5 UDP。

</details>

<details>
  <summary><strong>仅创建出口</strong></summary>

只创建并展示虚拟接口，不启动转发核心，也不接管本机流量。已经创建出口并不意味着普通应用会自动使用它们。

</details>

三个入口互斥。PF 与 Network Extension 仅保留为历史底层代码，当前界面没有这些入口。

## 从源码构建

需要 macOS 13+、Swift 5.9+、Xcode 或 Command Line Tools、Python 3，以及对应 SDK。

```sh
git clone https://github.com/youzi-studio/CampusLink.git
cd CampusLink

# Apple Silicon
bash scripts/build.sh --arch arm64

# Intel（交叉构建不等同于 Intel 真机验证）
bash scripts/build.sh --arch x86_64
```

脚本在本地生成 `.app`、ZIP、SHA-256 和项目源码归档。默认开发构建从 mihomo 官方项目获取固定版本核心，核对哈希和 CPU 架构。**v0.3.0 发布包使用从同一固定源码自行编译的核心**，启用 `with_gvisor,no_easytier`；重建发布核心请使用配套源码附件与[核心构建步骤](docs/RELEASE.md)。临时签名包不会自动安装、启动网络服务或提交公证。

## 项目文档

| 文档 | 内容 |
| --- | --- |
| [使用说明](使用说明.md) | IP 配置、批量操作、运行与故障排查 |
| [局域网代理](docs/LAN_PROXY.md) | 认证、来源限制、客户端接入 |
| [网络设计](docs/NETWORK_DESIGN.md) | 出口、TUN、路由、检查与清理 |
| [验证记录](docs/VALIDATION.md) | 执行过的检查与待验收范围 |
| [构建与发布](docs/RELEASE.md) | 架构、签名、发布材料与限制 |
| [第三方声明](THIRD_PARTY_NOTICES.md) | mihomo 版本、来源与许可 |
| [参与贡献](CONTRIBUTING.md) | 开发环境、验证和贡献流程 |

## 常见问题

<details>
  <summary><strong>需要 mihomo 配置、订阅或 Clash 客户端吗？</strong></summary>

不需要。mihomo 是随应用打包的网络转发核心，CampusLink 只向它提供本机直连出口，不导入节点、订阅或翻墙配置。

</details>

<details>
  <summary><strong>自动配置 IP 会申请 DHCP 地址吗？</strong></summary>

不会。按钮执行 ARP 冲突探测，为空 IP 的启用出口挑选候选地址；它不会向 DHCP 服务器申请或续租地址。请确认网关、掩码及上游网络的地址分配规则。

</details>

<details>
  <summary><strong>为什么单个下载连接没有成倍提速？</strong></summary>

每条新连接选择一个出口后会固定使用它。单连接不会切成多个网络流量片段；更高总吞吐需要应用实际并发建立多个连接，并取决于上游和服务端限制。

</details>

<details>
  <summary><strong>预览版适合长期或生产使用吗？</strong></summary>

不适合。发布构建和离线回归尚不能证明真实网络行为。128 出口持续运行、完整 UDP/TCP、局域网客户端认证、多流性能与故障后恢复仍待验收。请在可恢复的网络中测试，检查并保留运行日志。

</details>

## 参与贡献

欢迎通过 GitHub Issues 报告问题、通过 Pull Request 提交改进。提交问题时请提供 macOS 版本、芯片、运行入口、出口数量、复现步骤和停止后的网络状态。分享诊断文件前，请检查其中是否还包含个人网络信息。

## 许可证

CampusLink 采用 [GNU GPL v3](LICENSE)。应用捆绑 GPL-3.0 的 mihomo 核心。若再分发编译包，须一并遵守 GPL 对应源码、依赖源码、许可证和构建材料要求，具体范围见[第三方声明](THIRD_PARTY_NOTICES.md)。

<p align="center">
  <a href="https://github.com/youzi-studio/CampusLink/releases"><strong>前往 Releases 获取超级链路 →</strong></a>
</p>
