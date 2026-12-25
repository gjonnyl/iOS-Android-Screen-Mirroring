# ScrcpyKit-120Hz (v2.3.0) · iOS 安卓高刷远控与独立相机串流原生工程

基于 `TheCodeboy12/scrcpy-ios-client` (`31a1fa9d3892`) 演进重构并严格对齐官方 `Genymobile/scrcpy` v4.1 / v5.2 与 AOSP `packages/modules/adb` 规范的原生 Swift / SwiftUI iOS 工程，面向 **iPhone ProMotion 局域网直连 iQOO Neo11 Pro+（Android 17）** 场景（无 PC 中转、无云服务器、无 Root、无越狱）。

> **诚实状态声明**：
> - **已真机确认（v2.1.0 → v2.1.1，iPhone + iQOO Android 17）**：BoringSSL 链接、原生扫码配对（`WIFI:T:ADB`）、STLS 双向认证连接、无线推送 `scrcpy-server.jar` v4.1 与成功投屏已跑通；macOS / Xcode 26.5（Swift 6.3.2 / CMake 4.5+ / XcodeGen）6 项真机实测编译修复已全部永久合入源码并完成自动化守卫校验。
> - **待真机验证（v2.3.0 相机串流重构与 v2.2.0 屏幕增强）**：v2.3.0 在 Windows 研发环境完成源码落地、14 组回归测试用例与全量静态/安全/结构核验，**尚未在 macOS 上重新编译打包，也尚未在物理 iPhone + iQOO Android 17 上完成相机镜头切换、横竖屏、音画同步、息屏摄影降级、码率与 120FPS 实测验收**；严禁将未实测项标为完成。

## v2.3.0 核心升级：独立重构「相机串流」与 Xcode 26.5 永久编译兼容
1. **彻底分离「屏幕远控」与「相机串流」**：独立 `CameraStreamProfile`、`CameraProfileManager`、`CameraSetupTabView` 与全屏摄影取景器 `CameraSessionView`；相机配置页与取景器零残留屏幕远控项（不显示虚拟屏幕、金刚三键、主屏分辨率适配、游戏手势或保持常亮），完整保留原有屏幕远控全部功能。
2. **动态枚举安卓镜头与硬件能力（`scrcpy-server 4.1`）**：新增 `CameraCapabilityProber`，通过已认证 ADB 运行 `list_camera_sizes=true` + 只读 `dumpsys media.camera`，动态解析镜头 ID、朝向（后置/前置/外接 USB）、传感器分辨率与比例、标准分辨率列表、30/60/120FPS 及 Camera2 受支持高速组合（`camera_high_speed`）、变焦范围与补光灯能力；严格遵守 `scrcpy 4.1` 参数互斥规范（指定 `camera_id` 时省略 `camera_facing`，指定 `camera_size` 时省略 `camera_ar` 与 `max_size`）。
3. **专属摄影控制与可折叠取景工具栏**：支持镜头热切换、画幅（`camera_ar`）、精确分辨率、受支持 30/60/120FPS 与高速模式、H.264/HEVC、码率、麦克风（`audio_source=mic`）、Metal 零开销水平镜像、直通 MP4 录像与一键 NV12 预览截图；内置可折叠摄影工具栏、九宫格构图线、CoreMotion 实测水平参考仪、NV12 Y 平面实测 64 段亮度直方图及真实帧率/音画同步 HUD。
4. **本机明确授权的息屏摄影模式**：默认关闭，必须经本机弹窗明确授权后方可在 Android 15–17（`cmd display power-off 0`）关闭安卓实体显示并持续取景；保留安卓系统相机/麦克风隐私指示、实体电源键退出与取景器一键「恢复亮屏」；内置 3 秒出帧活跃监测，若安卓 ROM 禁止息屏采集则自动恢复亮屏并降级；断开连接时立即停止相机与录制并恢复原显示，严禁隐藏采集或后台静默启动。
5. **诚实标注 Camera2 协议边界**：点击对焦 (AF)、手动曝光、ISO、快门速度、白平衡与 RAW 拍照在官方 `scrcpy-server 4.1` `CameraCapture` 中未实现，UI 明确隐藏并在「协议能力清单」中如实标明，待实际扩展服务端并真机验收后方开放。
6. **永久合入 macOS / Xcode 26.5（Swift 6.3.2 / CMake 4.5+ / XcodeGen）6+1 项编译与测试修复**：永久锁定 `._EnableAsynchronousDecompression`、`lastDisplayHz = 0.0`、`ScrcpyTests` 主线程无死锁模式、去除 `project*.yml` 无效 `resources:` 键、BoringSSL GitHub 优先源 + CMake 4.x 参数 + 双路径 `.a` 兼容、`nm -gU` + `strings` Release 符号校验及 `.high` / `UncheckedSampleBufferBox` 并发警告清理。

## 快速构建与合法自签（macOS / Xcode 26.5 / Xcode 16+）
```bash
# 1. 运行全量 14 组自动化与回归测试（零主线程死锁，涵盖协议、配对、①–⑨ 及相机串流）
swift run ScrcpyTests
swift test

# 2. 构建带 BoringSSL 独立配对与 STLS 支持的合法自签 IPA
chmod +x scripts/*.sh
./scripts/build_ipa_macos.sh \
  --mode self-sign \
  --team-id YOUR_APPLE_TEAM_ID \
  --bundle-id com.yourname.scrcpy120 \
  --enable-boringssl
```

## 开源许可
- 主工程：`MIT License`（见 `LICENSE`）
- 内置服务端 `scrcpy-server.jar` v4.1：`Apache License 2.0`（见 `LICENSES/Apache-2.0-scrcpy.txt`）
- 可选 BoringSSL（仅 `--enable-boringssl` 链接）：`OpenSSL / ISC / BSD License`（见 `THIRD_PARTY_NOTICES.md`，严格零 GPL 源码混入）
