import Darwin

enum PortAvailability {
    /// Returns true when nothing is listening on `127.0.0.1:port`.
    static func isFree(_ port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var reuse = Int32(1)
        setsockopt(
            fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// Returns `preferred` when it is free, otherwise the next free localhost port.
    static func availablePort(preferring preferred: Int) -> Int {
        if isFree(preferred) { return preferred }

        let above = max(preferred + 1, 1024)
        if above <= 65535 {
            for port in above...65535 where isFree(port) { return port }
        }

        let below = min(preferred - 1, 65535)
        if below >= 1024 {
            for port in stride(from: below, through: 1024, by: -1) where isFree(port) {
                return port
            }
        }

        return preferred
    }
}
