# 参与贡献

感谢你愿意改进 CampusLink。项目仍处于实验预览阶段；提交代码前，请先阅读 [README](README.md)、[网络设计](docs/NETWORK_DESIGN.md) 和 [验证记录](docs/VALIDATION.md)，确认改动符合实际验收边界。

## 开发环境

- macOS 13 或更高版本。
- Swift 5.9 或更高版本，以及 Xcode 或 Apple Command Line Tools。
- Python 3 用于打包、验证和获取固定版本的 mihomo 核心。

克隆仓库并编译 Swift targets：

```sh
git clone https://github.com/youzi-studio/CampusLink.git
cd CampusLink
swift build --configuration debug
```

完整本地 `.app` 打包方式见 [构建与发布](docs/RELEASE.md)。启动运行入口可能申请管理员授权并改变网络状态。请先检查正在使用的网络与其他 VPN/TUN，使用可恢复的测试环境，并预先了解停止失败时的恢复记录位置。

## 验证

与网络配置和资源清理有关的改动，应在适当的隔离回归中验证。离线测试不会启动核心、不发送真实 ARP、不修改路由或开放监听：

```sh
bash scripts/test-lan-proxy-config.sh
bash scripts/test-lan-proxy-readiness.sh
bash scripts/test-tun-routes.sh
bash scripts/test-arp-probe.sh
```

完整 XCTest 需要具备 XCTest 模块的 Xcode 环境。不要将静态检查、模拟输入、签名验证或应用构建描述为真实网络验收。

## 提交改动

1. 将改动范围控制在当前问题，不包含本地构建文件、真实网络配置、日志、钥匙串数据、签名身份或 provisioning profile。
2. 界面功能尽量遵循已有 SwiftUI 和 AppKit 组件组织方式；网络命令须经过现有受控 worker 接口，并验证命令参数与清理归属。
3. 更新受影响的用户文档和验证记录，明确已测范围与未测边界。
4. 提交前运行相关离线回归、`git diff --check`，并在 Pull Request 中列出命令与结果。

问题报告请尽量提供 macOS 版本、CPU 架构、运行入口、档位与出口数量、预期行为、复现步骤和脱敏日志。请勿在 issue 中公开密码、完整网络配置或未检查的诊断文件。
