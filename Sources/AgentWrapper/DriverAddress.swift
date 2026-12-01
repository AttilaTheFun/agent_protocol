// Where a driver or dispatcher is reached: `http://host:port` over TCP, as
// a runner's and a container's wrappers reach theirs, or `unix:///path`, a
// socket file on the same computer, as a native session's wrapper reaches
// Visor's (no port to be had, and only its user can dial it).

import Foundation
import GRPCNIOTransportHTTP2

public struct DriverAddress: Sendable, Equatable, CustomStringConvertible {
    public enum Place: Sendable, Equatable {
        case tcp(host: String, port: Int)
        case socket(path: String)
    }

    public let place: Place

    /// Nil for anything but `http://host[:port]` (port 80 when none is
    /// said) and `unix:///absolute/path` (or `unix:/absolute/path`).
    public init?(_ url: String) {
        if url.hasPrefix("unix:") {
            var path = String(url.dropFirst("unix:".count))
            if path.hasPrefix("//") { path = String(path.dropFirst(2)) }
            guard path.hasPrefix("/"), path.count > 1 else { return nil }
            place = .socket(path: path)
            return
        }
        guard let components = URLComponents(string: url), components.scheme == "http", let host = components.host, !host.isEmpty
        else { return nil }
        place = .tcp(host: host, port: components.port ?? 80)
    }

    /// The address as gRPC's transport dials it.
    public var target: any ResolvableTarget {
        switch place {
        case .tcp(let host, let port): .dns(host: host, port: port)
        case .socket(let path): .unixDomainSocket(path: path)
        }
    }

    /// "host:port", or the socket's path.
    public var description: String {
        switch place {
        case .tcp(let host, let port): "\(host):\(port)"
        case .socket(let path): path
        }
    }
}
