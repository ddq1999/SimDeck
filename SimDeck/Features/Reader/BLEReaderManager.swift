import Foundation
import CoreBluetooth

struct DiscoveredBLEReader: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let peripheral: CBPeripheral
}

@MainActor
final class BLEReaderManager: NSObject, ObservableObject {
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var isScanning = false
    @Published private(set) var discoveredReaders: [DiscoveredBLEReader] = []
    @Published private(set) var connectedReader: DiscoveredBLEReader?
    @Published private(set) var statusMessage: String = "未连接"

    private var centralManager: CBCentralManager?
    private var connectingPeripheral: CBPeripheral?

    func ensureInitialized() {
        guard centralManager == nil else { return }
        centralManager = CBCentralManager(delegate: self, queue: .main)
    }

    func startScanning() {
        ensureInitialized()
        guard let central = centralManager, central.state == .poweredOn else {
            statusMessage = "请先开启系统蓝牙"
            return
        }
        if let pending = connectingPeripheral {
            central.cancelPeripheralConnection(pending)
            connectingPeripheral = nil
        }
        discoveredReaders.removeAll()
        isScanning = true
        statusMessage = "正在扫描附近的 BLE 读卡器…"
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScanning() {
        centralManager?.stopScan()
        isScanning = false
        if connectedReader == nil {
            statusMessage = "已停止扫描"
        }
    }

    func connect(to reader: DiscoveredBLEReader) {
        stopScanning()
        if let previous = connectingPeripheral, previous.identifier != reader.peripheral.identifier {
            centralManager?.cancelPeripheralConnection(previous)
        }
        connectingPeripheral = reader.peripheral
        statusMessage = "正在连接 \(reader.name)…"
        centralManager?.connect(reader.peripheral, options: nil)
    }

    func disconnect() {
        if let pending = connectingPeripheral {
            centralManager?.cancelPeripheralConnection(pending)
            connectingPeripheral = nil
        }
        if let peripheral = connectedReader?.peripheral {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        connectedReader = nil
        statusMessage = "已断开连接"
    }

    var stateDescription: String {
        switch bluetoothState {
        case .poweredOn: return "已开启"
        case .poweredOff: return "已关闭"
        case .unauthorized: return "未授权"
        case .unsupported: return "设备不支持"
        case .resetting: return "重置中"
        default: return "未知"
        }
    }
}

extension BLEReaderManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            self.bluetoothState = state
            if state == .poweredOn {
                self.statusMessage = "蓝牙就绪"
            } else {
                self.isScanning = false
                self.connectingPeripheral = nil
                self.connectedReader = nil
                self.discoveredReaders.removeAll()
                if state == .unauthorized {
                    self.statusMessage = "请在系统设置中允许蓝牙权限"
                } else if state == .poweredOff {
                    self.statusMessage = "蓝牙已关闭"
                } else {
                    self.statusMessage = "蓝牙不可用（\(self.stateDescription)）"
                }
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "未知设备"
        let rssiValue = RSSI.intValue
        Task { @MainActor in
            let item = DiscoveredBLEReader(id: peripheral.identifier, name: name, rssi: rssiValue, peripheral: peripheral)
            if let index = self.discoveredReaders.firstIndex(where: { $0.id == item.id }) {
                self.discoveredReaders[index] = item
            } else {
                self.discoveredReaders.append(item)
                self.discoveredReaders.sort { $0.rssi > $1.rssi }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            if self.connectingPeripheral?.identifier == peripheral.identifier {
                self.connectingPeripheral = nil
            }
            let name = peripheral.name ?? "BLE 读卡器"
            self.connectedReader = DiscoveredBLEReader(id: peripheral.identifier, name: name, rssi: 0, peripheral: peripheral)
            self.statusMessage = "已连接：\(name)（APDU 通道待阶段 2 适配）"
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            let matchedPending = (self.connectingPeripheral?.identifier == peripheral.identifier)
            if matchedPending {
                self.connectingPeripheral = nil
                self.statusMessage = "连接失败：\(error?.localizedDescription ?? "未知错误")"
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            let matchedPending = (self.connectingPeripheral?.identifier == peripheral.identifier)
            let matchedConnected = (self.connectedReader?.id == peripheral.identifier)
            if matchedPending {
                self.connectingPeripheral = nil
            }
            if matchedConnected {
                self.connectedReader = nil
            }
            if matchedPending || matchedConnected {
                self.statusMessage = "设备已断开"
            }
        }
    }
}
