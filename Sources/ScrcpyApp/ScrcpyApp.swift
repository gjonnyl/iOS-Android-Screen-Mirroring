import SwiftUI
import ScrcpyKit

#if canImport(AppKit)
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
#endif

public enum AppThemeMode: String, CaseIterable, Identifiable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public struct RootContentView: View {
    @ObservedObject public var client: ScrcpyClient
    @AppStorage("scrcpy_theme_mode") private var themeModeRaw: String = AppThemeMode.system.rawValue

    public init(client: ScrcpyClient) {
        self.client = client
    }

    private var activeTheme: AppThemeMode {
        AppThemeMode(rawValue: themeModeRaw) ?? .system
    }

    private var isInSession: Bool {
        switch client.state {
        case .mirroring, .reconnecting:
            return true
        default:
            return false
        }
    }

    public var body: some View {
        ZStack {
            DeviceDiscoveryView(client: client)
                .opacity(isInSession ? 0 : 1)
                .allowsHitTesting(!isInSession)

            if isInSession {
                if client.videoSource == .camera {
                    CameraSessionView(client: client)
                        .transition(.opacity)
                } else {
                    MirrorSessionView(client: client)
                        .transition(.opacity)
                }
            }
        }
        .preferredColorScheme(activeTheme.colorScheme)
    }
}

@main
public struct ScrcpyApp: App {
    #if canImport(AppKit)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    private let client = ScrcpyClient()

    public init() {
        #if canImport(AdbBoringSSL)
        AdbBoringSSLBootstrap.registerIfAvailable()
        #endif
    }

    public var body: some Scene {
        WindowGroup("Scrcpy 高刷远控") {
            RootContentView(client: client)
                #if os(macOS)
                .frame(minWidth: 440, idealWidth: 500, minHeight: 700, idealHeight: 840)
                #endif
        }
    }
}
