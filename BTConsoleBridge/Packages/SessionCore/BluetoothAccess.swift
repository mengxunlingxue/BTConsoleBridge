import CoreBluetooth
import Foundation

@MainActor
protocol BluetoothAccess {
    var authorization: CBManagerAuthorization { get }
    func observe(_ changed: @escaping () -> Void)
}

@MainActor
final class SystemBluetoothAccess: NSObject, BluetoothAccess, CBCentralManagerDelegate {
    var authorization: CBManagerAuthorization { CBManager.authorization }
    private var central: CBCentralManager?
    private var changed: (() -> Void)?

    func observe(_ changed: @escaping () -> Void) {
        self.changed = changed
        // Let the Agent finish setting up its XPC listener before requesting access.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.central = CBCentralManager(delegate: self, queue: .main,
                options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated { changed?() }
    }
}
