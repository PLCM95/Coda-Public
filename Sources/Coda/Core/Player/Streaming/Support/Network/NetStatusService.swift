//
//  Created by Dimitrios Chatzieleftheriou on 18/09/2020.
//  Copyright © 2020 decimal. All rights reserved.
//

import Foundation
import Network

enum NetConnectionType: Equatable {
    case cellular(connected: Bool)
    case wifi(connected: Bool)
    case other(connected: Bool)
    case undetermined

    var isConnected: Bool {
        switch self {
        case let .cellular(connected),
             let .wifi(connected),
             let .other(connected):
            return connected
        default:
            return false
        }
    }
}

protocol NetStatusProvider {
    var isConnected: Bool { get }
    var connectionType: NetConnectionType { get }

    func start(connectionChange: @escaping (NetConnectionType) -> Void)
    func stop()
}

final class NetStatusService: NetStatusProvider {
    var isConnected: Bool {
        network.currentPath.status == .satisfied
    }

    var connectionType: NetConnectionType {
        network.currentPath.toNetConnectionType()
    }

    private let network: NWPathMonitor

    private let monitorQueue: DispatchQueue

    init(network: NWPathMonitor) {
        self.network = network
        monitorQueue = DispatchQueue(label: "net.path.queue", qos: .utility)
    }

    deinit {
        network.cancel()
    }

    /// Starts the monitoring of connection changes
    ///
    /// - parameter connectionChange: A callback block to listen to changes of the network type, this skips duplicates.
    /// - Note:  The callback will be executed on the main thread.
    func start(connectionChange: @escaping (NetConnectionType) -> Void) {
        network.pathUpdateHandler = { path in
            let connectionType = path.toNetConnectionType()
            connectionChange(connectionType)
        }
        startIfNeeded()
    }

    func stop() {
        network.cancel()
    }

    func startIfNeeded() {
        guard network.queue == nil else { return }
        network.start(queue: monitorQueue)
    }
}

extension NWPath {
    /// Same judgement order as `DownloadManager.isCellular`, so the
    /// streaming layer and the quality/download layer never disagree
    /// about whether the current path is metered:
    ///
    /// 1. Wi-Fi/wired in use with a gateway is unmetered (`.wifi` /
    ///    `.other` for wired, preserving the historical labels), even
    ///    when cellular also reports in use on a settling dual path
    ///    or `isExpensive` is set. Checking cellular first misjudged
    ///    home Wi-Fi as cellular in the field
    ///    (interfaces=[wifi+wifi+cellular], gateways=2).
    /// 2. Wi-Fi/wired in use with no gateway is a local-only AP
    ///    (car dashboard): the internet leg is cellular, so it
    ///    classifies as `.cellular` when cellular is in use or
    ///    available, falling back to `isExpensive` with no cellular
    ///    at all.
    /// 3. A tunnel (`.other`, VPN) is judged by the physical
    ///    interface underneath, with the same no-gateway dashboard
    ///    guard; this runs before the plain cellular branch so a
    ///    tunnel over Wi-Fi is not metered just because cellular
    ///    also reports in use.
    /// 4. Cellular only is `.cellular`; loopback/other with no
    ///    physical interface underneath stays `.other`, and a path
    ///    reporting no usable interface is `.undetermined`.
    ///
    /// The only caller today (`RemoteAudioSource`) reads
    /// `isConnected`, which is `status == .satisfied` in every
    /// branch, so reordering the classification cannot change its
    /// reconnect/wait-for-network behaviour.
    func toNetConnectionType() -> NetConnectionType {
        let usesWiFi = usesInterfaceType(.wifi)
        let usesWired = usesInterfaceType(.wiredEthernet)
        let usesCellular = usesInterfaceType(.cellular)
        let cellularAvailable = availableInterfaces.contains { $0.type == .cellular }
        let hasGateway = !gateways.isEmpty
        let isConnected = status == .satisfied

        // 1. Wi-Fi/wired with a gateway wins over a dual-path
        // cellular report and over isExpensive.
        if usesWiFi && hasGateway {
            return .wifi(connected: isConnected)
        }
        if usesWired && hasGateway {
            return .other(connected: isConnected)
        }
        // 2. Local-only AP (dashboard): no gateway, cellular
        // carries the internet leg.
        if usesWiFi || usesWired {
            if usesCellular || cellularAvailable || isExpensive {
                return .cellular(connected: isConnected)
            }
            return usesWiFi
                ? .wifi(connected: isConnected)
                : .other(connected: isConnected)
        }
        // 3. Tunnel: judge by the physical interface underneath.
        if usesInterfaceType(.other) {
            let physical = availableInterfaces.first { $0.type != .other && $0.type != .loopback }
            if let physical {
                if physical.type == .cellular {
                    return .cellular(connected: isConnected)
                }
                if !hasGateway && (usesCellular || cellularAvailable) {
                    return .cellular(connected: isConnected)
                }
                return physical.type == .wifi
                    ? .wifi(connected: isConnected)
                    : .other(connected: isConnected)
            }
        }
        // 4. Cellular only, then loopback/other, then nothing.
        if usesCellular {
            return .cellular(connected: isConnected)
        }
        if usesInterfaceType(.loopback) || usesInterfaceType(.other) {
            return .other(connected: isConnected)
        }

        return .undetermined
    }
}
