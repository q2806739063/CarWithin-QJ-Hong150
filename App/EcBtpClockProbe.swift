// SPDX-License-Identifier: AGPL-3.0-only
// 协议帧格式与 UUID 表来自 MOTO-HUB（vincenzobpt/MOTO-HUB, AGPL-3.0），
// 原实现见 EcBtpProtocol.kt / EcBtpTimeLink.kt / EcBtpClockLab.kt。
import CoreBluetooth
import Foundation

/// 主动向仪表的 BLE EC-BTP 通道推送时间（官方 Carbit `sendSyncTime()` 的形状）。
///
/// 背景：熄火后车机时间重置。PXC/WiFi 的时间同步只显示用，真正持久化的是官方 App
/// 通过 BLE 主动推的 `CMD_SYNC_TIME` 帧。诊断版证实仪表（Moto-45A761，FFE0/FFF0 服务，
/// FFE1/FFF1 特征）连上后保持沉默——因为它不等请求，官方是 unsolicited push。
///
/// 本版按官方形状主动推：payload = epoch 毫秒 + 时区偏移（中国 +8h），8 字节小端。
/// 连接建立、发现可写特征后推送一次；为覆盖"投屏启动后"的窗口，60 秒内每 10 秒重推。
///
/// 安全约束：只连 Carbit 服务 UUID 的设备，只写已知 EC-BTP 特征。
final class EcBtpClockProbe: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private enum Frame {
        static let start: UInt8 = 0x24
        static let end: UInt8 = 0x0A
        static let syncTime: UInt8 = 0x01
        static let queryTime: UInt8 = 0x55
    }

    /// Carbit Ride 的服务表（遥控 + 仪表通道）。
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

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var watched = Set<UUID>()
    /// 已发现的可写特征（按 peripheral 分组）。
    private var writable: [UUID: [CBCharacteristic]] = [:]
    private var stopTimer: DispatchSourceTimer?
    private var pushTimer: DispatchSourceTimer?
    private var active = false
    private var pushRound = 0
    private var onLog: ((String) -> Void)?

    func start() {
        stop()
        active = true
        self.onLog = { line in LocalDiagnosticLog.append("EC-BTP 推送：\(line)") }
        central = CBCentralManager(delegate: self, queue: .main)

        let stop = DispatchSource.makeTimerSource(queue: .main)
        stop.schedule(deadline: .now() + 60)
        stop.setEventHandler { [weak self] in self?.stop() }
        stop.resume()
        stopTimer = stop

        // 每 10 秒重推一次，覆盖投屏启动后的窗口。
        let push = DispatchSource.makeTimerSource(queue: .main)
        push.schedule(deadline: .now() + 2, repeating: 10)
        push.setEventHandler { [weak self] in self?.pushTimeToAll() }
        push.resume()
        pushTimer = push

        onLog?("启动 BLE 扫描并主动推送时间（60 秒，官方 sendSyncTime 形状）")
    }

    func stop() {
        stopTimer?.cancel(); stopTimer = nil
        pushTimer?.cancel(); pushTimer = nil
        guard active else { central = nil; return }
        active = false
        central?.stopScan()
        for p in peripherals.values {
            p.delegate = nil
            if p.state == .connected { central?.cancelPeripheralConnection(p) }
        }
        peripherals.removeAll(); watched.removeAll(); writable.removeAll()
        central = nil
        onLog = nil
    }

    /// EC-BTP 帧封装：0x24 | CMD | LEN | payload | XOR | 0x0A
    private func frame(command: UInt8, payload: Data) -> Data {
        var out = Data([Frame.start, command, UInt8(payload.count + 4)])
        out.append(payload)
        var xor: UInt8 = 0
        for byte in out { xor ^= byte }
        out.append(xor)
        out.append(Frame.end)
        return out
    }

    /// 依次尝试 3 种时间帧形状（MOTO-HUB ClockLab 验证过的候选），每轮换一种。
    private func frameForRound(_ round: Int) -> (label: String, data: Data) {
        let now = Date()
        let epochMs = Int64(now.timeIntervalSince1970 * 1000)
        let offsetMs = Int64(TimeZone.current.secondsFromGMT(for: now)) * 1000
        switch round % 3 {
        case 0:
            // 官方 sendSyncTime 形状：epoch + 时区偏移，8 字节小端
            var payload = Data()
            let shifted = UInt64(bitPattern: epochMs + offsetMs)
            for shift in stride(from: 0, to: 64, by: 8) {
                payload.append(UInt8(truncatingIfNeeded: shifted >> UInt64(shift)))
            }
            return ("官方形状 epoch+offset(+\(offsetMs/3600000)h)", frame(command: Frame.syncTime, payload: payload))
        case 1:
            // 纯 UTC epoch，无时区偏移
            var payload = Data()
            let utc = UInt64(bitPattern: epochMs)
            for shift in stride(from: 0, to: 64, by: 8) {
                payload.append(UInt8(truncatingIfNeeded: utc >> UInt64(shift)))
            }
            return ("纯UTC epoch", frame(command: Frame.syncTime, payload: payload))
        default:
            // 格式化本地时间字符串（QUERY_TIME 形状）
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = .current
            fmt.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
            return ("本地时间字符串", frame(command: Frame.queryTime, payload: Data(fmt.string(from: now).utf8)))
        }
    }

    private func pushTimeToAll() {
        guard active else { return }
        let choice = frameForRound(pushRound)
        pushRound += 1
        let frame = choice.data
        let hex = frame.map { String(format: "%02x", $0) }.joined()
        for (id, chars) in writable {
            guard let peripheral = peripherals[id], peripheral.state == .connected else { continue }
            for characteristic in chars {
                let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                peripheral.writeValue(frame, for: characteristic, type: writeType)
                onLog?("★ 第\(pushRound)轮推送[\(choice.label)]到 \(peripheral.name ?? "?") 特征 \(characteristic.uuid.uuidString)：\(hex)")
            }
        }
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
        onLog?("发现 \(name)（RSSI \(RSSI)），连接以推送时间")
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
        let id = peripheral.identifier
        for characteristic in chars {
            var props: [String] = []
            if characteristic.properties.contains(.write) { props.append("w") }
            if characteristic.properties.contains(.writeWithoutResponse) { props.append("wNr") }
            if characteristic.properties.contains(.notify) { props.append("n") }
            if characteristic.properties.contains(.indicate) { props.append("i") }
            if characteristic.properties.contains(.read) { props.append("r") }
            onLog?("\(peripheral.name ?? "?") 特征 \(characteristic.uuid.uuidString) 属性[\(props.joined(separator: ","))]")

            // MOTO-HUB: 部分仪表特征声明为裸属性(0)或只 notify，但仍接受写入。
            // 对所有已知 EC-BTP 特征都尝试写入，不因属性过滤而漏掉真仪表。
            var list = writable[id] ?? []
            if !list.contains(where: { $0.uuid == characteristic.uuid }) {
                list.append(characteristic)
                writable[id] = list
            }
        }
        // 发现特征后立即推一次。
        pushTimeToAll()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?("写入 \(characteristic.uuid.uuidString) 失败：\(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active, let data = characteristic.value else { return }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        onLog?("\(peripheral.name ?? "?") 回帧（\(data.count) 字节）：\(hex.prefix(60))")
    }
}
