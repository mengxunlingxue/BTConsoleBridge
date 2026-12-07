import Foundation
import BridgeShared
import SessionCore

final class AgentListener: NSObject, NSXPCListenerDelegate, BridgeAgentProtocol {
    private let controller: BridgeController
    private let clientRequirement: String

    init(controller: BridgeController, clientRequirement: String) {
        self.controller = controller
        self.clientRequirement = clientRequirement
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else { return false }
        connection.setCodeSigningRequirement(clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: BridgeAgentProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func perform(_ request: Data, withReply reply: @escaping (Data) -> Void) {
        DispatchQueue.main.async {
            var message: String?
            if request.count <= 65_536, let command = try? JSONDecoder().decode(Command.self, from: request) {
                do { try self.controller.perform(command) }
                catch { message = error.localizedDescription }
            } else {
                message = "无效的管理请求"
            }
            let response = Reply(state: self.controller.snapshot(), error: message)
            reply((try? JSONEncoder().encode(response)) ?? Data())
        }
    }
}
