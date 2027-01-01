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
    /// Same judgement as `DownloadManager.isCellular`: old logic
    /// (expensive/constrained or cellular in use is metered, a
    /// tunnel is judged by the physical interface underneath)
    /// plus one dual-path guard — Wi-Fi/wired in use with a
    /// gateway is unmetered even when cellular also reports in
    /// use and isExpensive is set on a settling path.
    ///
    /// The only caller today (`RemoteAudioSource`) reads
    /// `isConnected`, which is `status == .satisfied` in every
    /// branch, so classification order cannot change its
    /// reconnect/wait-for-network behaviour.
    func toNetConnectionType() -> NetConnectionType {
        let isConnected = status == .satisfied
        let usesWiFi = usesInterfaceType(.wifi)
        let usesWired = usesInterfaceType(.wiredEthernet)

        // Dual-path guard, mirroring isCellular.
        if (usesWiFi || usesWired), !gateways.isEmpty {
            return usesWiFi
                ? .wifi(connected: isConnected)
                : .other(connected: isConnected)
        }
        // Old logic from here on.
        if isExpensive || isConstrained || usesInterfaceType(.cellular) {
            return .cellular(connected: isConnected)
        }
        if usesInterfaceType(.other) {
            let physical = availableInterfaces.first { $0.type != .other && $0.type != .loopback }
            if let physical {
                switch physical.type {
                case .cellular:
                    return .cellular(connected: isConnected)
                case .wifi:
                    return .wifi(connected: isConnected)
                default:
                    return .other(connected: isConnected)
                }
            }
        }
        if usesWiFi {
            return .wifi(connected: isConnected)
        }
        if usesWired || usesInterfaceType(.loopback) || usesInterfaceType(.other) {
            return .other(connected: isConnected)
        }
        return .undetermined
    }
}
