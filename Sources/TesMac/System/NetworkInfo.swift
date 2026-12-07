import Foundation
import AppKit

struct LANAddress: Hashable {
    let interface: String
    let ip: String
}

enum NetworkInfo {
    /// The public-range address TesMac adds to the Mac in "Mac Wi-Fi" mode, where the Mac is the car's router.
    /// The Tesla browser refuses private addresses, so this TEST-NET-2 address gives it one it will open.
    static let carAddress = "198.51.100.1"

    static func ipv4Addresses() -> [LANAddress] {
        var result: [LANAddress] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: p.pointee.ifa_name)
            if ip.hasPrefix("169.254.") { continue }
            result.append(LANAddress(interface: name, ip: ip))
        }
        // Wi-Fi first, then the Internet Sharing bridge, then the rest.
        return result.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ a: LANAddress) -> Int {
        if a.interface == "en0" { return 0 }
        if a.interface.hasPrefix("bridge") { return 1 }
        if a.interface.hasPrefix("en") { return 2 }
        return 3
    }

    /// The Internet Sharing bridge (bridge100 etc.), present only while the Mac shares its connection over Wi-Fi.
    static var sharingBridge: LANAddress? {
        ipv4Addresses().first { $0.interface.hasPrefix("bridge") && $0.ip != carAddress }
    }

    static var carAddressInstalled: Bool { ipv4Addresses().contains { $0.ip == carAddress } }

    /// Adds the car address to the sharing bridge. macOS asks for an admin password.
    static func installCarAddress() -> String? {
        guard let bridge = sharingBridge else {
            return "Turn on Internet Sharing to Wi-Fi first (System Settings > General > Sharing)."
        }
        let script = "do shell script \"/sbin/ifconfig \(bridge.interface) alias \(carAddress) 255.255.255.255\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error { return (error[NSAppleScript.errorMessage] as? String) ?? "Could not add the address." }
        return nil
    }

    static func url(_ host: String, port: UInt16) -> String {
        port == 80 ? "http://\(host)" : "http://\(host):\(port)"
    }

    /// A public DNS name that resolves to a private IP (sslip.io), for cars that block typed private IPs.
    static func sslipHost(_ ip: String) -> String { ip.replacingOccurrences(of: ".", with: "-") + ".sslip.io" }
}
