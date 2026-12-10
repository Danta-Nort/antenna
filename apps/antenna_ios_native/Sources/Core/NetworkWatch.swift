// SPDX-License-Identifier: AGPL-3.0-only
// The phone's network as Network.framework sees it (NWPathMonitor): online or not, and over which interface (Wi-Fi,
// cellular, wired). The core watches interfaces itself (iroh's netwatch, through SystemConfiguration) and the Flutter
// app tells it nothing on a change: there is no such hook in the C ABI or the control protocol. What the app adds is
// one read of the mailboxes when the path changes (back online, or Wi-Fi to cellular and back), so messages that
// waited during the switch come at once instead of after the old long poll times out (CoreHost.networkChanged).

import Foundation
import Network

final class NetworkWatch: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.stillbyte.antenna.native.network")
    /// What the path was last: `none`, `wifi`, `cellular`, `wired`, `other`.
    private var kind: String?
    private var started = false
    private var pending: DispatchWorkItem?

    @MainActor
    func start(_ host: CoreHost) {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self, weak host] path in
            guard let self else { return }
            let k = Self.kind(path)
            let was = self.kind
            self.kind = k
            // The first answer is the state at start, not a change; and going offline has nothing to read
            guard let was, was != k, k != "none" else { return }
            // A switch flaps for a moment: one read a second after the last change
            self.pending?.cancel()
            let work = DispatchWorkItem {
                Task { @MainActor in await host?.networkChanged() }
            }
            self.pending = work
            self.queue.asyncAfter(deadline: .now() + 1, execute: work)
        }
        monitor.start(queue: queue)
    }

    private static func kind(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "none" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        return "other"
    }
}
