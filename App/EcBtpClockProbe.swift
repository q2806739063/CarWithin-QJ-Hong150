// SPDX-License-Identifier: AGPL-3.0-only
// 协议帧格式与 UUID 表来自 MOTO-HUB（vincenzobpt/MOTO-HUB, AGPL-3.0），
// 原实现见 EcBtpProtocol.kt / EcBtpTimeLink.kt。
import CoreBluetooth
import Foundation

/// 诊断：监听仪表是否通过 BLE 的 EC-BTP 协议请求时钟。
///
/// 只监听、不回复。官方 Carbit App 能扛过熄火断电的时间写入走的是这条 BLE 通道
/// （CMD_SYNC_TIME），而 PXC/WiFi 的时间同步只是显示用。本探针用于确认钱江鸿150
/// 的仪表是否也走这套协议，再决定要不要做正式修复。
///
/// 安全约束：扫描过滤只匹配 Carbit 的服务 UUID；只有对方先发来**校验通过**的
/// EC-BTP 帧才记录，不会误判对讲机/OBD/胎压传感器，也绝不发送任何数据。
final class EcBtpClockProbe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private enum Frame {
        static let start: UInt8 = 0x24
        static let end: UInt8 = 0x0A
        static let syncTime: UInt8 = 0x01
        static let queryTime: UInt8 = 0x55
    }

    /// Carbit Ride 的服务表（遥控 + 仪表通道）。fff0/b360 在多个车型上出现。
    private static let serviceUUIDs: [CBUUID] = [
        CBUUID(string: "00001c00-d102-11e1-9b23-000efb0000b2"),
        CBUUID(string: "0000474d-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "00001c00-d102-11e1-9b23-000efb0000c3"),
        CBUUID(string: "0000474e-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "00001c00-d102-11e1-9b23-000efb0000c6"),
        CBUUID(string: "0000ffe0-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "0000fff0-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "0000b360-d6d8-c7ec-bdf0-eab1bfc6bcbc"),
        CBUUID(string: "00006967-0000-1000-8000-00805f9b34fb")
    ]
    private static let characteristicUUIDs: [CBUUID] = [
        CBUUID(string: "00001c0f-d102-11e1-9b23-000efb0000b2"),
        CBUUID(string: "00004b59-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "00001c0f-d102-11e1-9b23-000efb0000c6"),
        CBUUID(string: "0000ffe1-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "0000fff1-0000-1000-8000-00805f9b34fb"),
        CBUUID(string: "0000b362-d6d8-c7ec-bdf0-eab1bfc6bcbc"),
        CBUUID(string: "0000b363-d6d8-c7ec-bdf0-eab1bfc6bcbc"),
        CBUUID(string: "0000b364-d6d8-c7ec-bdf0-eab1bfc6bcbc")
    ]
    private static let cccUUID = CBUUID(string: "00002902-0000-1000-8000-00805f9b34fb")

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var watched = Set<UUID>()
    private var stopTimer: DispatchSourceTimer?
    private var active = false
    private var onLog: ((String) -> Void)?

    func start() {
        stop()
        active = true
        self.onLog = { line in LocalDiagnosticLog.append("EC-BTP 探针：\(line)") }
        central = CBCentralManager(delegate: self, queue: .main)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 60)
        timer.setEventHandler { [weak self] in self?.stop() }
        timer.resume()
        stopTimer = timer
        onLog?("启动 BLE 扫描（60 秒，只监听不发送）")
    }

    func stop() {
        stopTimer?.cancel(); stopTimer = nil
        guard active else { central = nil; return }
        active = false
        central?.stopScan()
        for p in peripherals.values {
            p.delegate = nil
            if p.state == .connected { central?.cancelPeripheralConnection(p) }
        }
        peripherals.removeAll(); watched.removeAll()
        central = nil
        onLog = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard active else { return }
        switch central.state {
        case .poweredOn:
            onLog?("BLE 已就绪，扫描 Carbit 服务 UUID")
            central.scanForPeripherals(withServices: Self.serviceUUIDs, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        case .unauthorized:
            onLog?("蓝牙权限被拒绝，请在系统设置允许 CarWithin 使用蓝牙")
        case .poweredOff:
            onLog?("蓝牙未开启")
        default:
            onLog?("BLE 状态 \(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard active else { return }
        let id = peripheral.identifier
        guard watched.insert(id).inserted else { return }
        peripherals[id] = peripheral
        peripheral.delegate = self
        let name = peripheral.name ?? "(未命名)"
        onLog?("发现 \(name)（RSSI \(RSSI)），连接并监听")
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard active else { return }
        onLog?("已连接 \(peripheral.name ?? "?")，枚举服务")
        peripheral.discoverServices(Self.serviceUUIDs)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        onLog?("连接失败 \(peripheral.name ?? "?")：\(error?.localizedDescription ?? "?")")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active, let services = peripheral.services else { return }
        for service in services {
            onLog?("\(peripheral.name ?? "?") 服务 \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(Self.characteristicUUIDs, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active, let chars = service.characteristics else { return }
        for characteristic in chars {
            let canNotify = characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate)
            if canNotify {
                peripheral.setNotifyValue(true, for: characteristic)
                onLog?("订阅 \(peripheral.name ?? "?") 特征 \(characteristic.uuid.uuidString)")
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?("订阅失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active, let data = characteristic.value else { return }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        // EC-BTP 帧：0x24 | CMD | LEN | payload | XOR | 0x0A
        guard data.count >= 5, data[0] == Frame.start, data[data.count - 1] == Frame.end else {
            onLog?("\(peripheral.name ?? "?") 非 EC-BTP 帧（\(data.count) 字节）：\(hex.prefix(40))")
            return
        }
        let len = Int(data[2])
        let payloadCount = len - 4
        guard payloadCount >= 0, payloadCount + 5 == data.count else {
            onLog?("\(peripheral.name ?? "?") 帧长度不符（len=\(len), 实际=\(data.count)）：\(hex.prefix(40))")
            return
        }
        var xor: UInt8 = 0
        for byte in data.prefix(data.count - 2) { xor ^= byte }
        guard xor == data[data.count - 2] else {
            onLog?("\(peripheral.name ?? "?") XOR 校验失败：\(hex.prefix(40))")
            return
        }
        let cmd = data[1]
        let label: String
        switch cmd {
        case Frame.syncTime: label = "CMD_SYNC_TIME（官方会回 8 字节时间戳，这条能持久化！）"
        case Frame.queryTime: label = "CMD_QUERY_TIME（官方会回格式化时间字符串）"
        default: label = "命令 0x\(String(format: "%02x", cmd))"
        }
        onLog?("★ \(peripheral.name ?? "?") 发来合法 EC-BTP 帧 \(label)，帧：\(hex)")
    }
}
