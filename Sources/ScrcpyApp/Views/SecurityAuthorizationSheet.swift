import SwiftUI
import ScrcpyKit

/// Requirement ⑦: Mandatory 10-second Security Compliance Statement, explicit local authorization flow,
/// and user's own test app allowlist manager (strictly respects FLAG_SECURE / DRM).
public struct SecurityAuthorizationSheet: View {
    @ObservedObject private var privacy = PrivacyAndAuthorizationManager.shared
    @Environment(\.dismiss) private var dismiss

    public let requireTenSecondCountdown: Bool
    public let onAuthorized: (() -> Void)?

    @State private var remainingSeconds: Int
    @State private var newPackageInput: String = ""
    @State private var countdownTask: Task<Void, Never>?

    public init(requireTenSecondCountdown: Bool = true, onAuthorized: (() -> Void)? = nil) {
        self.requireTenSecondCountdown = requireTenSecondCountdown
        self.onAuthorized = onAuthorized
        self._remainingSeconds = State(initialValue: requireTenSecondCountdown ? 10 : 0)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.title)
                            .foregroundColor(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("安全声明与本机授权协议")
                                .font(.headline)
                            Text("请仔细阅读以下安全与隐私边界（合规使用）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        bullet("仅限本人设备与可信局域网：仅通过本地局域网直连您本人拥有并明确授权调试的安卓设备，不提供任何公网中转或后台静默访问。")
                        bullet("严格遵守 FLAG_SECURE / DRM 与系统保护：当安卓前台切换至受保护窗口（银行、密码、DRM 视频等）时，本应用自动识别并暂停预览与录制，绝不尝试绕过任何第三方应用保护机制。")
                        bullet("自有测试应用显式捕获：仅对普通非受保护窗口或您本人自有测试应用进行常规画面捕获与性能评估；随时保留清晰的断开与恢复入口。")
                        bullet("脱敏日志与本地密钥安全：ADB 身份私钥保存于 iOS 系统 Keychain，支持随时撤销；性能导出日志默认脱敏，绝不记录密钥、配对码、二维码、剪贴板或画面内容。")
                        bullet("硬件与性能诚实边界：所有帧率与延迟均以真机实测为准，系统低电量模式、温控限频及非 ProMotion 屏幕会制约实际 120Hz 显示。")
                    }
                    .padding(14)
                    .background(Color.gray.opacity(0.12))
                    .cornerRadius(12)

                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("启用受保护画面（FLAG_SECURE/DRM）实时识别与自动暂停", isOn: $privacy.isPrivacyGuardEnabled)
                            .font(.subheadline.bold())

                        Text("本人自有测试应用包名（仅限普通非受保护画面捕获）：")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)

                        HStack {
                            TextField("例如 com.yourname.fpsdemo", text: $newPackageInput)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled(true)
                            Button("添加") {
                                privacy.addOwnTestAppPackage(newPackageInput)
                                newPackageInput = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(newPackageInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if !privacy.ownTestAppPackages.isEmpty {
                            ForEach(privacy.ownTestAppPackages, id: \.self) { pkg in
                                HStack {
                                    Text(pkg)
                                        .font(.system(.caption, design: .monospaced))
                                    Spacer()
                                    Button(role: .destructive) {
                                        privacy.removeOwnTestAppPackage(pkg)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(14)
                    .background(Color.gray.opacity(0.08))
                    .cornerRadius(12)

                    Button(action: {
                        privacy.markSecurityStatementAccepted()
                        onAuthorized?()
                        dismiss()
                    }) {
                        HStack {
                            Spacer()
                            if remainingSeconds > 0 {
                                Text("请先阅读安全声明（\(remainingSeconds) 秒后可授权确认）")
                                    .fontWeight(.semibold)
                            } else {
                                Text("我已知晓并授权连接本人局域网设备")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .foregroundColor(.white)
                        .padding(.vertical, 13)
                        .background(remainingSeconds > 0 ? Color.gray : Color.accentColor)
                        .cornerRadius(12)
                    }
                    .disabled(remainingSeconds > 0)
                    .buttonStyle(.plain)

                    if privacy.hasAcceptedSecurityStatement {
                        Button("撤销安全授权声明状态", role: .destructive) {
                            privacy.revokeSecurityConsent()
                        }
                        .font(.caption)
                    }
                }
                .padding(16)
            }
            .navigationTitle("安全授权与隐私保护")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("退出") { dismiss() }
                }
            }
            .onAppear {
                guard requireTenSecondCountdown, remainingSeconds > 0 else { return }
                countdownTask?.cancel()
                countdownTask = Task {
                    while remainingSeconds > 0 && !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        if !Task.isCancelled && remainingSeconds > 0 {
                            remainingSeconds -= 1
                        }
                    }
                }
            }
            .onDisappear {
                countdownTask?.cancel()
                countdownTask = nil
            }
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").bold().foregroundColor(.accentColor)
            Text(text).font(.caption).lineSpacing(3)
        }
    }
}
