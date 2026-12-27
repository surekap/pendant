import Foundation

extension PhoneLinkServer {
    /// The gateway for other apps on this Mac. It listens on 127.0.0.1 only.
    public static func gateway(port: Int, service: GatewayService, clients: GatewayClients, onState: @escaping @Sendable (State) -> Void) -> PhoneLinkServer {
        gateway(port: port, service: service, clients: clients, limits: Limits(), onState: onState)
    }

    static func gateway(port: Int, service: GatewayService, clients: GatewayClients, limits: Limits, onState: @escaping @Sendable (State) -> Void) -> PhoneLinkServer {
        PhoneLinkServer(port: port, router: GatewayRouter(port: port, service: service, clients: clients), address: { "127.0.0.1" }, allowsPeer: { $0 == "127.0.0.1" }, limits: limits,
                        // Every answer shows that the server works, also "the token is missing".
                        answers: { host, port in await PhoneLinkConnection.selfCheck(host: host, port: port, key: "", limit: limits.selfCheck, expecting: "HTTP/1.1 ") },
                        onState: onState)
    }
}
