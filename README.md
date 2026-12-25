<div align="center">

<img src="Sources/ScrcpyApp/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" alt="iOS端安卓投屏助手">

# iOS端安卓投屏助手
### ScrcpyKit-120Hz · v2.3.0 (Build 230)

**让 iPhone 成为安卓设备的无线显示器、控制台与摄影取景器。**

![版本](https://img.shields.io/badge/版本-v2.3.0-007AFF)
![平台](https://img.shields.io/badge/iOS-16%2B-111111)
![语言](https://img.shields.io/badge/Swift-原生-F05138)
![许可](https://img.shields.io/badge/License-MIT-green)
![状态](https://img.shields.io/badge/真机验收-待完成-orange)

[版本发布](https://github.com/gjonnyl/iOS-Android-Screen-Mirroring/releases) · [构建工作流](https://github.com/gjonnyl/iOS-Android-Screen-Mirroring/actions) · [问题反馈](https://github.com/gjonnyl/iOS-Android-Screen-Mirroring/issues)

</div>

## 项目简介

面向 iPhone / iPad 的原生 Swift、SwiftUI 安卓局域网远控应用。以无线 ADB、scrcpy-server、VideoToolbox 与 Metal 为基础，在用户已授权的安卓设备上建立直接连接，不依赖 PC 中转、云服务器、Root 或 iOS 越狱。

主要研发目标为 iPhone ProMotion 与 Android 17 设备（研发测试机 iQOO Neo11 Pro+）。高刷、低延迟和触控体验是设计目标，不代表所有设备均可稳定达到 120 FPS。

## 功能概览

| 模块 | 功能与设计 |
| :--- | :--- |
| 无线连接 | 局域网发现、无线调试、六位配对码、原生扫码、受信任设备管理；可选 BoringSSL 支持 STLS / SPAKE2 |
| 屏幕投射 | H.264 / HEVC、原生或分档分辨率、30/60/120 FPS 目标帧率、硬件解码、Metal / DisplayLayer 渲染 |
| 操控体验 | 多点触控、键盘与剪贴板、返回/主页/多任务、手势与游戏模式、全屏工具栏 |
| 显示适配 | 原始等比显示、原主屏动态适配、独立虚拟屏幕适配；按设备支持能力降级、退出恢复 |
| 高刷增强 | 独立帧率指标、插帧策略、低延迟队列、可调整码率；实际效果取决于源帧率、解码和显示刷新率 |
| 摄影取景 | 相机与屏幕控制独立设置、镜头能力探测、前后置/外接镜头、分辨率/画幅、高速模式、镜像 |
| 摄影工具 | 网格线、水平仪、亮度直方图、麦克风、预览截图、MP4 录像 |
| 性能诊断 | 实际帧率与音频同步 HUD、可导出诊断日志、性能基准测试及配置预设 |
| 隐私保护 | 明确授权、受保护画面检测与暂停、不绕过 FLAG_SECURE / DRM、会话结束时恢复设备状态 |

> v2.3.0 专注独立相机串流重构。息屏取景仅用于经本机明确授权的会话，保留系统相机/麦克风隐私提示和停止入口；设备不允许时必须恢复亮屏或停止。不得用于未经同意的远程控制或隐蔽采集。

## v2.3.0 更新重点

- 将屏幕远控与相机配置、取景器及档案管理彻底分离。
- 新增安卓镜头 ID、朝向、分辨率、帧率/高速组合、变焦及补光灯等能力探测。
- 支持可折叠摄影工具栏、九宫格、水平仪、亮度直方图及预览录像。
- 保留受支持的授权息屏取景与失败恢复逻辑。
- 整合 Xcode 26.5 相关兼容修复、BoringSSL 构建脚本及回归用例。
- **不伪造原生相机能力：** 点击对焦、手动 ISO/快门/白平衡、RAW 拍照不在当前 scrcpy-server 4.1 的原生协议能力范围内，后续扩展需实际开发和验收。

## 当前验证状态

| 项目 | 状态 |
| :--- | :--- |
| v2.1.x iPhone + Android 17 配对及投屏 | 原工程曾记录真机运行通过 |
| v2.3.0 源码 | 用户提供原始 ZIP 通过 SHA-256 与 ZIP CRC 完整性检查 |
| v2.3.0 回归测试 | 原工程含 14 组回归覆盖；本次 GitHub 导入未执行测试 |
| v2.3.0 macOS/Xcode 构建 | 待重新编译与实机验收 |
| 真实 120 FPS、端到端延迟、摄影音画同步 | 待实测；不能用屏幕刷新率代替实测帧率 |

## 使用方法

1. iPhone 和安卓接入同一个可信局域网。
2. 安卓开启开发者选项与无线调试，在系统提示中授权配对。
3. 在 iOS 助手内选取已授权设备，使用配对码或扫码方式完成配对。
4. 选择屏幕远控或相机串流，按设备能力设定分辨率、编码与目标帧率。
5. 建议从 1080p / H.264 / 60 FPS 开始确认稳定性，再逐步测试高刷。结束会话后关闭不再使用的无线调试。

## 从源码构建

需要 macOS、Xcode、SwiftPM 和 XcodeGen；原项目针对 Xcode 26.5 / Swift 6.3.2 进行了兼容处理。
原生安全配对可选 BoringSSL 构建（CMake 与 Ninja）。iOS 最低部署目标 16，具体功能需按系统版本和硬件能力判断。

```bash
git clone https://github.com/gjonnyl/iOS-Android-Screen-Mirroring.git
cd iOS-Android-Screen-Mirroring
swift run ScrcpyTests
swift test

chmod +x scripts/*.sh
./scripts/build_ipa_macos.sh --mode self-sign \
  --team-id YOUR_APPLE_TEAM_ID \
  --bundle-id com.yourname.scrcpy120 \
  --enable-boringssl
```

请使用自己的合法 Apple 签名身份及配置文件。仓库不含个人证书、私钥、配置凭据或已签名 IPA。本次公开导入默认仅保留手动触发构建工作流，避免单纯提交源码触发编译。

## 工程结构

```text
Sources/
  ScrcpyApp/           SwiftUI 应用与视图、资源
  ScrcpyKit/           ADB、协议、会话、音频、相机、视频与诊断
  ScrcpyTests/         验证执行入口
Tests/                 XCTest 回归用例
OptionalBoringSSL/     可选安全配对模块
scripts/               macOS 构建、BoringSSL、服务端构建工具
LICENSES/              第三方许可
docs/                  原始文档及参考截图
```

## 下载与校验

原始 v2.3.0 源码包：`ScrcpyKit-120Hz_v2.3.0_source.zip`

校验文件：`ScrcpyKit-120Hz_v2.3.0_source.zip.sha256`

```text
bcaebafe465ff7d79da34d9d79a0cd2e7035b5749e8f7c59ef16b4c1a2fa975a
```

下载原始文件后可通过 `shasum -a 256 -c ScrcpyKit-120Hz_v2.3.0_source.zip.sha256` 或 Windows `Get-FileHash -Algorithm SHA256 .\ScrcpyKit-120Hz_v2.3.0_source.zip` 核对。原始 ZIP 保持不变；仓库展开源码额外完善了本 README、保留原始 README，并改为手动触发 CI。

## 开源许可与致谢

- 主项目 [MIT License](LICENSE)，保留 [TheCodeboy12/scrcpy-ios-client](https://github.com/TheCodeboy12/scrcpy-ios-client) 的上游版权归属。
- 内置 Android 服务端来自 [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy) v4.1，[Apache 2.0](LICENSES/Apache-2.0-scrcpy.txt)；v5.2 为原工程研究/升级目标，并非当前内置服务端版本。
- 可选 [BoringSSL](https://boringssl.googlesource.com/boringssl/) 遵循其独立许可证，详情见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- 本项目不是 Genymobile、Google 或 Apple 的官方应用。

欢迎提交 Issue，附上设备型号、系统版本、脱敏日志、复现步骤和实际帧率。不要公开配对码、认证指纹、IP 地址、个人录屏或签名密钥。
