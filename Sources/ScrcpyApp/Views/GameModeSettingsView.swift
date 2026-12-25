import SwiftUI
import ScrcpyKit

/// Requirements ③ & ⑥: Dedicated Game Mode, Gesture Tuning, Touch Visualizer, and Android 3-Button Nav Bar settings sheet.
public struct GameModeSettingsView: View {
    @ObservedObject private var ux = ScrcpyUserExperienceStore.shared
    @Environment(\.dismiss) private var dismiss

    public init() {}

    public var body: some View {
        NavigationStack {
            Form {
                // MARK: - Requirement ③ Game Mode & Gestures
                Section {
                    Toggle("启用游戏专属模式", isOn: $ux.gameConfig.isGameModeEnabled)
                    Toggle("多指触控识别（关闭时为单指精准模式）", isOn: $ux.gameConfig.multiTouchEnabled)
                    Toggle("边缘下滑触发安卓返回", isOn: $ux.gameConfig.swipeDownBackEnabled)
                    Toggle("长按拖动辅助识别", isOn: $ux.gameConfig.longPressDragEnabled)

                    if ux.gameConfig.longPressDragEnabled {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("长按判定阈值")
                                Spacer()
                                Text("\(Int(ux.gameConfig.longPressThresholdMs)) ms")
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $ux.gameConfig.longPressThresholdMs, in: 150...600, step: 10)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("边缘手势触发区宽度")
                            Spacer()
                            Text("\(Int(ux.gameConfig.edgeGestureZoneWidthPt)) pt")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $ux.gameConfig.edgeGestureZoneWidthPt, in: 12...48, step: 2)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("边缘垂直有效区范围")
                            Spacer()
                            Text("\(Int(ux.gameConfig.edgeTriggerBandMinRatio * 100))% – \(Int(ux.gameConfig.edgeTriggerBandMaxRatio * 100))%")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $ux.gameConfig.edgeTriggerBandMinRatio, in: 0.08...0.35, step: 0.01)
                        Slider(value: $ux.gameConfig.edgeTriggerBandMaxRatio, in: 0.65...0.92, step: 0.01)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("滑动位移触发阈值")
                            Spacer()
                            Text("\(Int(ux.gameConfig.swipeDisplacementThresholdPt)) pt")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $ux.gameConfig.swipeDisplacementThresholdPt, in: 24...120, step: 4)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("游戏拖动灵敏度（1.0x 为原生 1:1）")
                            Spacer()
                            Text(String(format: "%.2fx", ux.gameConfig.touchSensitivity))
                                .foregroundColor(.accentColor)
                        }
                        Slider(value: $ux.gameConfig.touchSensitivity, in: 0.5...2.0, step: 0.05)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("角落防误触保护边距")
                            Spacer()
                            Text("\(Int(ux.gameConfig.palmRejectionMarginPt)) pt")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $ux.gameConfig.palmRejectionMarginPt, in: 0...28, step: 2)
                    }
                } header: {
                    Text("游戏模式与手势识别")
                } footer: {
                    Text("统一使用与渲染层一致的几何映射，不破坏 iOS 系统顶部通知/控制中心与退出导航；断线或横竖屏切换时自动释放全部触点。")
                }

                // MARK: - Touch Visualization Overlay Switches
                Section {
                    Toggle("显示触控可视化层（绝不吞掉触控）", isOn: $ux.gameConfig.showTouchVisualizer)
                    if ux.gameConfig.showTouchVisualizer {
                        Toggle("显示触控起点（绿点）", isOn: $ux.gameConfig.showTouchStartPoint)
                        Toggle("显示实时拖动安卓坐标", isOn: $ux.gameConfig.showLiveTouchCoordinates)
                        Toggle("显示实时拖动轨迹", isOn: $ux.gameConfig.showTouchTrail)
                        Toggle("显示抬手结束点（橙环）", isOn: $ux.gameConfig.showTouchEndPoint)
                    }
                } header: {
                    Text("触控可视化调试开关")
                }

                // MARK: - Requirement ⑥ Android 3-Button Nav Bar Configuration
                Section {
                    Picker("金刚三键显示策略", selection: $ux.navBarConfig.visibilityMode) {
                        ForEach(AndroidNavBarVisibilityMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    if ux.navBarConfig.visibilityMode != .hidden {
                        Picker("三键停靠位置", selection: $ux.navBarConfig.position) {
                            ForEach(AndroidNavBarPosition.allCases) { pos in
                                Text(pos.displayName).tag(pos)
                            }
                        }
                        .pickerStyle(.segmented)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("透明度")
                                Spacer()
                                Text("\(Int(ux.navBarConfig.opacity * 100))%")
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $ux.navBarConfig.opacity, in: 0.25...1.0, step: 0.05)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("按键尺寸")
                                Spacer()
                                Text("\(Int(ux.navBarConfig.buttonSizePt)) pt")
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $ux.navBarConfig.buttonSizePt, in: 34...56, step: 2)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("按键间距")
                                Spacer()
                                Text("\(Int(ux.navBarConfig.buttonSpacingPt)) pt")
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $ux.navBarConfig.buttonSpacingPt, in: 12...48, step: 2)
                        }
                    }
                } header: {
                    Text("安卓金刚三键（返回 / 主页 / 最近任务）")
                } footer: {
                    Text("自动适配横屏、竖屏、全屏与灵动岛/底部安全区；选择「完全隐藏」或在自动隐藏收起后完全移除命中区域，绝不阻挡底部触控。")
                }

                Section {
                    Button("恢复游戏与三键默认参数") {
                        ux.gameConfig = GameGestureConfig()
                        ux.navBarConfig = AndroidNavBarConfig()
                    }
                    .foregroundColor(.orange)
                }
            }
            .navigationTitle("游戏手势与金刚三键")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
