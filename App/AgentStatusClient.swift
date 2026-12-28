// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Asks the helper agent which devices are attached, over XPC (the app is not
/// sandboxed, so it can look up the agent's mach service directly).
final class AgentStatusClient {
    private var connection: NSXPCConnection?

    /// How long to wait for the status. The helper answers it on its device
    /// queue, which a long transfer can hold, so no answer in time doesn't
    /// mean the helper is gone.
    static let overviewTimeout: TimeInterval = 15

    /// The helper didn't answer within `overviewTimeout`.
    struct NoAnswer: Error {}

    private func currentConnection() -> NSXPCConnection {
        if let connection { return connection }
        let c = NSXPCConnection(machServiceName: MtpAgentConfig.machServiceName, options: [])
        c.remoteObjectInterface = NSXPCInterface(with: MtpAgentXPC.self)
        c.setCodeSigningRequirement(MtpAgentConfig.agentRequirement)
        c.invalidationHandler = { [weak self, weak c] in
            DispatchQueue.main.async { if self?.connection === c { self?.connection = nil } }
        }
        c.resume()
        connection = c
        return c
    }

    /// The agent's view of attached devices, or the XPC error if it can't be reached.
    @MainActor
    func overview() async -> Result<AgentOverview, Error> {
        let connection = currentConnection()
        return await withCheckedContinuation { continuation in
            // NSXPC calls exactly one of the error handler or the reply, and
            // the timer can come first: the first of the three wins.
            let once = Once<Result<AgentOverview, Error>> { continuation.resume(returning: $0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.overviewTimeout) {
                once.finish(.failure(NoAnswer()))
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler {
                once.finish(.failure($0))
            }
            guard let agent = proxy as? MtpAgentXPC else {
                once.finish(.failure(CocoaError(.xpcConnectionInvalid)))
                return
            }
            agent.overview { data in
                do {
                    once.finish(.success(try JSONDecoder().decode(AgentOverview.self, from: data ?? Data())))
                } catch {
                    once.finish(.failure(error))
                }
            }
        }
    }

    /// Ask the agent to stop the macOS camera service that holds a device.
    /// nil on success.
    @MainActor
    func releaseFromCameraService() async -> Error? {
        let connection = currentConnection()
        return await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { continuation.resume(returning: $0) }
            guard let agent = proxy as? MtpAgentXPC else {
                continuation.resume(returning: CocoaError(.xpcConnectionInvalid))
                return
            }
            agent.releaseFromCameraService { continuation.resume(returning: $0) }
        }
    }
}

