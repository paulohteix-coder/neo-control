import Foundation
import Observation

/// Reports the phone's Wi-Fi IPv4 address (no special entitlement needed) so we
/// can tell whether we're on the drone's network. The Neo's network puts the
/// phone on 192.168.2.x with the drone at 192.168.2.1 — so an IP in that subnet
/// is our "connected to the drone Wi-Fi" signal.
@Observable final class NetInfo {
    static let droneSubnet = "192.168.2."
    static let droneIP = "192.168.2.1"

    var ip: String = "—"
    var onDroneNet = false

    @ObservationIgnored private var timer: Timer?

    init() { refresh(); timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() } }

    func refresh() {
        let addr = NetInfo.wifiIPv4() ?? "—"
        ip = addr
        onDroneNet = addr.hasPrefix(NetInfo.droneSubnet)
    }

    /// Returns the IPv4 address of the Wi-Fi interface (en0), if any.
    static func wifiIPv4() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let i = p.pointee
            let family = i.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET) {
                let name = String(cString: i.ifa_name)
                if name == "en0" {
                    var addr = i.ifa_addr.pointee
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(&addr, socklen_t(i.ifa_addr.pointee.sa_len),
                                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    address = String(cString: host)
                }
            }
            ptr = i.ifa_next
        }
        return address
    }
}
