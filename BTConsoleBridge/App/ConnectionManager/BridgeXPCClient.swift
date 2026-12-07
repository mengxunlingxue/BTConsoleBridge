import BridgeShared
import Foundation

@MainActor
protocol AgentClient: AnyObject {
    var disconnected: (() -> Void)? { get set }
    var hasConnection: Bool { get }
    func perform(_ command: Command) async throws -> Reply
    func invalidate()
}

@MainActor
final class BridgeXPCClient: AgentClient {
    var disconnected: (() -> Void)?
    private var connection: NSXPCConnection?
    var hasConnection: Bool { connection != nil }
    private var waiting: [UUID: CheckedContinuation<Data, Error>] = [:]

    func perform(_ command: Command) async throws -> Reply {
        let encoded = try JSONEncoder().encode(command)
        let connection = try connect()
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) }
            catch { return }
            self?.finish(id, result: .failure(ServiceError("桥接服务响应超时。")))
        }
        defer { timeout.cancel() }
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] error in
                Task { @MainActor in self?.finish(id, result: .failure(error)) }
            } as? BridgeAgentProtocol
            guard let proxy else {
                finish(id, result: .failure(ServiceError("无法访问桥接服务。")))
                return
            }
            proxy.perform(encoded) { [weak self] data in
                Task { @MainActor in self?.finish(id, result: .success(data)) }
            }
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

    private func connect() throws -> NSXPCConnection {
        if let connection { return connection }
        let newConnection = NSXPCConnection(machServiceName: ServiceRegistration.machName)
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/BTConsoleAgent")
        newConnection.setCodeSigningRequirement(try LocalCodeIdentity.requirement(for: helper))
        newConnection.remoteObjectInterface = NSXPCInterface(with: BridgeAgentProtocol.self)
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            Task { @MainActor in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.connection = nil
                self.failAll()
                self.disconnected?()
            }
        }
        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            Task { @MainActor in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.invalidate()
                self.disconnected?()
            }
        }
        self.connection = newConnection
        newConnection.resume()
        return newConnection
    }

    func invalidate() {
        let old = connection
        connection = nil
        old?.invalidate()
        failAll()
    }

    private func failAll() {
        let pending = waiting.values
        waiting.removeAll()
        for item in pending { item.resume(throwing: ServiceError("桥接服务连接已中断。")) }
    }

    private func finish(_ id: UUID, result: Result<Data, Error>) {
        waiting.removeValue(forKey: id)?.resume(with: result)
    }
}

struct ServiceError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { self.errorDescription = description }
}
