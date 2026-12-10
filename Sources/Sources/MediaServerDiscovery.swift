import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A DLNA media server found on the network.
struct DiscoveredMediaServer: Identifiable, Hashable {
    let name: String
    let location: String
    var id: String { location }
}

/// Finds DLNA/UPnP media servers with SSDP (UDP multicast). On iPhone and iPad this needs Apple's
/// multicast networking entitlement; without it nothing is found and the address has to be typed in.
enum MediaServerDiscovery {
    static func discover(timeout: TimeInterval = 3) async -> [DiscoveredMediaServer] {
        let locations = await Task.detached { search(timeout: timeout) }.value
        var found: [DiscoveredMediaServer] = []
        for location in locations.sorted() {
            guard let url = URL(string: location),
                  let data = try? await HTTPSupport.okData(URLRequest(url: url, timeoutInterval: 4)) else { continue }
            let description = DLNAParser.parseDescription(data)
            guard description.contentDirectoryControlURL != nil else { continue }   // not a music server
            found.append(DiscoveredMediaServer(name: description.friendlyName ?? location, location: location))
        }
        return found
    }

    /// Sends an M-SEARCH and collects the LOCATION of every answer until `timeout`.
    private static func search(timeout: TimeInterval) -> Set<String> {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &address.sin_addr)

        let message = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: urn:schemas-upnp-org:device:MediaServer:1\r\n\r\n"
        let bytes = Array(message.utf8)
        let sent = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                bytes.withUnsafeBytes { buffer in
                    sendto(fd, buffer.baseAddress, buffer.count, 0, target, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent > 0 else { return [] }

        var locations: Set<String> = []
        let deadline = Date().addingTimeInterval(timeout)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            let wait = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
            if poll(&descriptor, 1, wait) <= 0 { break }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { continue }
            let text = String(decoding: buffer.prefix(count), as: UTF8.self)
            for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
                let value = line.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { locations.insert(value) }
            }
        }
        return locations
    }
}
