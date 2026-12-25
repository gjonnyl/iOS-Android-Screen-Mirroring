import Foundation
import Combine
import Network
import Darwin

/// Type of ADB service advertised over local LAN mDNS/Bonjour
public enum AdbServiceKind: String, Sendable, Equatable, Hashable {
    case tlsConnect = "_adb-tls-connect._tcp"
    case tlsPairing = "_adb-tls-pairing._tcp"
    case legacyTcp  = "_adb._tcp"

    public var displayLabel: String {
        switch self {
        case .tlsConnect: return "无线调试连接 (TLS)"
        case .tlsPairing: return "无线调试配对 (6位码)"
        case .legacyTcp:  return "无线 ADB (TCP)"
        }
    }
}

/// Discovered Android ADB endpoint on the local Wi-Fi network
public struct DiscoveredAdbDevice: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let serviceName: String
    public let kind: AdbServiceKind
    public let host: String
    public let port: UInt16
    public let discoveredAt: Date

    public init(
        serviceName: String,
        kind: AdbServiceKind,
        host: String,
        port: UInt16,
        discoveredAt: Date = Date()
    ) {
        self.id = "\(kind.rawValue)::\(serviceName)::\(host):\(port)"
        self.serviceName = serviceName
        self.kind = kind
        self.host = host
        self.port = port
        self.discoveredAt = discoveredAt
    }
}

/// Native iOS/macOS mDNS/Bonjour browser for Android Wireless Debugging services on trusted LAN.
/// Requires `NSLocalNetworkUsageDescription` and `NSBonjourServices` in Info.plist.
@MainActor
public final class AdbBonjourBrowser: NSObject, ObservableObject {
    @Published public private(set) var devices: [DiscoveredAdbDevice] = []
    @Published public private(set) var isScanning: Bool = false
    @Published public private(set) var statusMessage: String = "未扫描"

    /// Strictly filtered `_adb-tls-pairing._tcp` temporary pairing endpoints only.
    public var pairingServices: [DiscoveredAdbDevice] {
        devices.filter { $0.kind == .tlsPairing }
    }

    /// Strictly filtered `_adb-tls-connect._tcp` and `_adb._tcp` connection endpoints only.
    public var connectServices: [DiscoveredAdbDevice] {
        devices.filter { $0.kind == .tlsConnect || $0.kind == .legacyTcp }
    }

    /// Clears stale cached endpoints and restarts Bonjour scanning immediately.
    public func refreshScanning() {
        devices.removeAll()
        startScanning()
    }

    private var browsers: [AdbServiceKind: NWBrowser] = [:]
    private var resolvingServices: [NetService] = []
    private let queue = DispatchQueue(label: "com.scrcpy.adb.bonjour", qos: .utility)

    public override init() {
        super.init()
    }

    public func startScanning() {
        stopScanning()
        isScanning = true
        statusMessage = "正在扫描局域网无线调试设备..."

        let kinds: [AdbServiceKind] = [.tlsConnect, .tlsPairing, .legacyTcp]
        for kind in kinds {
            let descriptor = NWBrowser.Descriptor.bonjour(type: kind.rawValue, domain: "local.")
            let params = NWParameters.tcp
            params.includePeerToPeer = false
            let browser = NWBrowser(for: descriptor, using: params)

            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.statusMessage = "局域网自动发现已开启"
                    case .failed(let error):
                        self.statusMessage = "局域网扫描受限（请确认已授予本地网络权限）：\(error.localizedDescription)"
                    case .waiting(let error):
                        self.statusMessage = "等待本地网络权限或 Wi-Fi 就绪：\(error.localizedDescription)"
                    default:
                        break
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor [weak self] in
                    self?.handleBrowseResults(results, kind: kind)
                }
            }

            browsers[kind] = browser
            browser.start(queue: queue)
        }
    }

    public func stopScanning() {
        for (_, browser) in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        for svc in resolvingServices {
            svc.stop()
            svc.delegate = nil
        }
        resolvingServices.removeAll()
        isScanning = false
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>, kind: AdbServiceKind) {
        let activeNames = Set(results.compactMap { result -> String? in
            if case .service(let name, _, _, _) = result.endpoint {
                return name
            }
            return nil
        })

        // Prune vanished devices for this service kind
        devices.removeAll { $0.kind == kind && !activeNames.contains($0.serviceName) }

        for result in results {
            if case .service(let name, let type, let domain, _) = result.endpoint {
                resolveService(name: name, type: type, domain: domain)
            }
        }
    }

    private func resolveService(name: String, type: String, domain: String) {
        let service = NetService(domain: domain, type: type, name: name)
        service.delegate = self
        resolvingServices.append(service)
        service.resolve(withTimeout: 5.0)
    }

    private static func extractPreferredIP(from addresses: [Data]) -> String? {
        var ipv6Fallback: String?
        for data in addresses {
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family: Int32 = data.withUnsafeBytes { raw in
                guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else {
                    return AF_UNSPEC
                }
                let result = getnameinfo(
                    sa,
                    socklen_t(data.count),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result != 0 { return AF_UNSPEC }
                return Int32(sa.pointee.sa_family)
            }
            let ip = String(cString: hostname)
            guard !ip.isEmpty else { continue }
            if family == AF_INET {
                return ip // Prefer LAN IPv4
            } else if family == AF_INET6 && ipv6Fallback == nil && !ip.hasPrefix("fe80:") {
                ipv6Fallback = ip
            }
        }
        return ipv6Fallback
    }
}

extension AdbBonjourBrowser: NetServiceDelegate {
    nonisolated public func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let typeRaw = sender.type.hasSuffix(".") ? String(sender.type.dropLast()) : sender.type
        let port = sender.port
        let addresses = sender.addresses ?? []

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resolvingServices.removeAll { $0 === sender }
            guard port > 0 && port <= Int(UInt16.max),
                  let kind = AdbServiceKind(rawValue: typeRaw),
                  let ip = Self.extractPreferredIP(from: addresses) else {
                return
            }

            let item = DiscoveredAdbDevice(
                serviceName: name,
                kind: kind,
                host: ip,
                port: UInt16(port)
            )
            if let idx = self.devices.firstIndex(where: { $0.serviceName == name && $0.kind == kind }) {
                self.devices[idx] = item
            } else {
                self.devices.append(item)
            }
        }
    }

    nonisolated public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            self?.resolvingServices.removeAll { $0 === sender }
        }
    }
}
