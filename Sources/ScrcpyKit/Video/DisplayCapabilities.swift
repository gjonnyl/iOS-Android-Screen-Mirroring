import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Monitors the physical iOS display's real maximum refresh rate (`UIScreen.maximumFramesPerSecond`),
/// Apple ProMotion availability, Low Power Mode, and thermal state.
/// Never claims built-in iPhone displays support 144Hz.
@MainActor
public final class DisplayCapabilities: ObservableObject {
    public static let shared = DisplayCapabilities()

    @Published public private(set) var hardwareMaxRefreshHz: Int = 60
    @Published public private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published public private(set) var isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled

    private final class ObserverBag: @unchecked Sendable {
        var tokens: [NSObjectProtocol] = []
        deinit {
            for token in tokens {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }
    private let observerBag = ObserverBag()

    public var isProMotionCapable: Bool {
        hardwareMaxRefreshHz >= 120
    }

    /// Maximum safe frame rate recommended by current screen capability, Low Power Mode, and thermal state.
    public var effectiveRecommendedMaxFps: Int {
        if isLowPowerModeEnabled {
            return min(60, hardwareMaxRefreshHz)
        }
        switch thermalState {
        case .critical, .serious:
            return min(60, hardwareMaxRefreshHz)
        case .fair:
            return hardwareMaxRefreshHz >= 120 ? 90 : hardwareMaxRefreshHz
        case .nominal:
            return hardwareMaxRefreshHz
        @unknown default:
            return min(60, hardwareMaxRefreshHz)
        }
    }

    public var thermalStateDescription: String {
        switch thermalState {
        case .nominal: return "正常"
        case .fair: return "轻度温热"
        case .serious: return "较热（建议降帧）"
        case .critical: return "过热限频"
        @unknown default: return "未知"
        }
    }

    public init() {
        refreshDisplayCapability()
        registerObservers()
    }

    public func refreshDisplayCapability() {
        #if canImport(UIKit) && !os(macOS)
        let activeScreen = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.screen
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.screen
            ?? UIScreen.main
        self.hardwareMaxRefreshHz = max(60, activeScreen.maximumFramesPerSecond)
        #else
        self.hardwareMaxRefreshHz = 60
        #endif
        self.thermalState = ProcessInfo.processInfo.thermalState
        self.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Returns a clear Chinese explanation if the requested target FPS exceeds current hardware/system capability.
    public func degradationWarning(forRequestedFps fps: Int) -> String? {
        if fps > 120 {
            return "实验性 \(fps) FPS 仅作安卓采集上限请求；iPhone 内置屏最高 120Hz，无法原生呈现 \(fps)Hz。"
        }
        if fps > hardwareMaxRefreshHz {
            return "当前设备屏幕硬件上限为 \(hardwareMaxRefreshHz)Hz，无法原生呈现 \(fps) FPS（非真实高刷）。"
        }
        if isLowPowerModeEnabled && fps > 60 {
            return "当前已开启 iOS 低电量模式，系统通常将 ProMotion 限制在 60Hz，非真实 \(fps) FPS。"
        }
        if thermalState == .serious || thermalState == .critical, fps > 60 {
            return "当前机身热状态为「\(thermalStateDescription)」，系统可能动态降低刷新率，建议降档至 60/90。"
        }
        return nil
    }

    private func registerObservers() {
        let thermalObs = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.thermalState = ProcessInfo.processInfo.thermalState
            }
        }

        let powerObs = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }

        observerBag.tokens.append(contentsOf: [thermalObs, powerObs])

        #if canImport(UIKit) && !os(macOS)
        let activeObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshDisplayCapability()
            }
        }
        observerBag.tokens.append(activeObs)
        #endif
    }
}
