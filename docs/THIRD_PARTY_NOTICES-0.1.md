# 第三方声明

> 归档声明：本页适用于 0.1 历史版。当前版本的依赖与许可见 [第三方声明](../THIRD_PARTY_NOTICES.md)。

## mihomo

- 项目：mihomo，由 MetaCubeX 项目及各位贡献者开发。
- 官方仓库：https://github.com/MetaCubeX/mihomo
- 内置版本：`v1.19.33`。
- 官方发布：https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.33
- 许可证：GNU General Public License, Version 3（GPL-3.0）。
- 固定版本许可证：https://github.com/MetaCubeX/mihomo/blob/v1.19.33/LICENSE
- 固定版本源码：https://github.com/MetaCubeX/mihomo/tree/v1.19.33

CampusLink 将 mihomo 作为独立可执行进程启动，通过生成运行配置文件和管理进程生命周期控制代理。首版不使用 mihomo 控制接口。CampusLink 不从 Clash Verge、Bitz Net 或其他第三方客户端的安装目录复制内核，不使用这些客户端的名称或图标作为产品标识。

构建脚本从官方发布获取以下资产：

| 架构 | 官方资产 | 压缩包 SHA-256 |
|---|---|---|
| Apple Silicon | `mihomo-darwin-arm64-v1.19.33.gz` | `060b64b0f2c9a310831db0fe4adb2878de67bfa606c311813c1f13966aa504b6` |
| Intel | `mihomo-darwin-amd64-compatible-v1.19.33.gz` | `eefe967b74312f70b64efa0dfa54929d00c7af8e94416e1b12df09863a40f35b` |

以上哈希来自该版本官方 GitHub Release API 的 `digest`。Intel 选择 `GOAMD64=v1` 的兼容构建；官方无后缀 `darwin-amd64` 使用 v3 指令集，不能将其视为覆盖所有 Intel Mac 的构建。

对应源码归档来自：

`https://codeload.github.com/MetaCubeX/mihomo/tar.gz/refs/tags/v1.19.33`

该归档固定 SHA-256：`e7c596b37ff27ec487d19b1920f73e0c97a78067ea35766530ee9659ade72711`。构建工具同时验证归档中的 `LICENSE`、`go.mod`、`go.sum` 和 `Makefile`。上游依赖及其各自版权、许可证以该确切版本的源码和模块清单为准，重新分发时应保留这些声明。

生成应用内的 `Contents/Resources/Licenses/mihomo-LICENSE` 包含许可证全文；`Contents/Resources/mihomo-manifest.json` 记录内核资产、版本、架构、原始二进制哈希和源码来源。代码签名会改变二进制内容，因此清单中的原始二进制哈希用于描述签名前的上游输入，不能用于校验签名后的文件。

发布包时，应同时提供 `dist/source/` 中的内核源码归档、本项目对应源码、构建说明和必要的修改材料；不要只写“使用了 GPL 内核”而遗漏对应源码的获取方式。若修改 mihomo，需保留原有归属并明确提供修改后的对应源码。

## Yams 6.1.0 与 CYaml / libyaml

- Yams 项目：https://github.com/jpsim/Yams
- 固定版本：`6.1.0`，提交 `d41ba4e7164c0838c6d48351f7575f7f762151fe`，由 `Package.resolved` 记录。
- Yams 版权：Copyright (c) 2016 JP Simard，MIT License。
- Yams 许可证：https://github.com/jpsim/Yams/blob/6.1.0/LICENSE
- CYaml 是该版本 Yams 自带的 C target，包含 libyaml 的代码；libyaml 项目：https://github.com/yaml/libyaml。
- libyaml 版权：Copyright (c) 2017–2020 Ingy döt Net；Copyright (c) 2006–2016 Kirill Simonov，MIT License。

Yams 用于在原生应用内解析和生成 YAML，不需要外部 Ruby 或 Python。构建从本次 Swift Package checkout 的 `Yams/LICENSE` 复制完整许可证，并与仓库保留的原文核对。CYaml 的源码随 Yams 一起归档；不将 Yams 自带的 CYaml 声称为未经修改的某个 libyaml 发行版。

完整 MIT 原文保存在 `docs/licenses/Yams-LICENSE` 和 `docs/licenses/libyaml-LICENSE`，并复制到应用的 `Contents/Resources/Licenses/`。libyaml 版权与许可原文保留自官方固定 [0.2.5 标签的 License](https://github.com/yaml/libyaml/blob/0.2.5/License)。本次 Yams checkout 的源码归档为 `dist/source/Yams-6.1.0-source.tar.gz`；发布时应一同提供。
