import CoreBluetooth
import Foundation
import ID4Core

/// CoreBluetooth link to an OBDLink CX (STN chip behind a BLE UART).
/// GATT per OBDLink's CX adapter notes: service FFF0, notify FFF1 (adapter -> phone), write FFF2 (phone -> adapter).
/// All CB callbacks run on `queue`; mutable state is only touched there.
final class OBDLinkTransport: NSObject, @unchecked Sendable {
    static let serviceUUID = CBUUID(string: "FFF0")
    static let notifyUUID = CBUUID(string: "FFF1")
    static let writeUUID = CBUUID(string: "FFF2")
    private static let lastPeripheralKey = "obdlink.lastPeripheral"

    enum TransportError: Error { case bluetoothUnavailable(CBManagerState), connectTimeout, disconnected, busy }

    var onStateChange: (@Sendable (ConnectionState) -> Void)?
    var onDisconnect: (@Sendable () -> Void)?
    /// Raw traffic tap for the session log. Called on the BLE queue.
    var onTraffic: (@Sendable (SessionLog.Kind, String) -> Void)?
    private(set) var peripheralName: String = "OBDLink CX"

    private let queue = DispatchQueue(label: "obdlink.ble")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?

    private var poweredOnWaiters: [CheckedContinuation<Void, Error>] = []
    private var connectCont: CheckedContinuation<Void, Error>?
    private struct Pending {
        let id: Int
        let command: String
        let accept: @Sendable (String) -> Bool
        let cont: CheckedContinuation<String, Error>
    }
    private var pending: Pending?
    private var requestSeq = 0
    private var connectSeq = 0
    private var rxBuffer = Data()

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    // MARK: Public API

    /// Connect to the CX. A remembered adapter gets a pending CoreBluetooth connection with no
    /// timeout: iOS completes it whenever the CX comes back in range (car turned on), even with the
    /// app in the background, at no battery cost. Without one, scan for `scanTimeout` and throw
    /// `connectTimeout` so the caller can back off and retry.
    func connect(scanTimeout: TimeInterval = 20) async throws {
        try await waitForPoweredOn()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                self.connectSeq += 1
                let seq = self.connectSeq
                self.connectCont = c
                if let id = UserDefaults.standard.string(forKey: Self.lastPeripheralKey).flatMap(UUID.init(uuidString:)),
                   let known = self.central.retrievePeripherals(withIdentifiers: [id]).first {
                    self.attach(known, waiting: true)
                    return
                }
                self.onStateChange?(.scanning)
                // CX may not put FFF0 in its advert, so scan wide and match name or service.
                self.central.scanForPeripherals(withServices: nil)
                self.queue.asyncAfter(deadline: .now() + scanTimeout) {
                    guard seq == self.connectSeq, let c = self.connectCont else { return }
                    self.connectCont = nil
                    self.central.stopScan()
                    if let p = self.peripheral, p.state != .connected { self.central.cancelPeripheralConnection(p) }
                    c.resume(throwing: TransportError.connectTimeout)
                }
            }
        }
    }

    /// Drop the remembered adapter so the next connect() does a fresh scan (manual Reconnect).
    func forgetRememberedAdapter() {
        UserDefaults.standard.removeObject(forKey: Self.lastPeripheralKey)
    }

    func disconnect() {
        queue.async {
            self.central.stopScan()
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
            self.failPending(TransportError.disconnected)
            // Cancelling a *pending* connect doesn't reliably call back; release the waiter here.
            self.finishConnect(.failure(TransportError.disconnected))
        }
    }

    /// Send one command and return its reply (text before the `>` prompt) with the echo line removed.
    /// One request in flight at a time. A prompt-terminated chunk is only taken as the reply if `accept`
    /// passes (default: first line is the echoed command); anything else is a leftover from an earlier
    /// request or from before we connected, so it is logged as STALE and dropped. This is what keeps
    /// replies from shifting by one after a timeout.
    func send(_ command: String, timeout: TimeInterval = 1.5,
              accept: (@Sendable (String) -> Bool)? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            queue.async {
                guard let p = self.peripheral, let w = self.writeChar else {
                    c.resume(throwing: ELMError.notConnected); return
                }
                guard self.pending == nil else { c.resume(throwing: TransportError.busy); return }
                self.requestSeq += 1
                let id = self.requestSeq
                self.pending = Pending(id: id, command: command,
                                       accept: accept ?? { ELMEcho.matches($0, command: command) }, cont: c)
                // Keep (don't clear) rxBuffer: a partial leftover reply must still be framed and discarded as STALE.
                self.onTraffic?(.tx, command)

                let data = Data((command + "\r").utf8)
                let type: CBCharacteristicWriteType = w.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
                // Chunk to the negotiated MTU; the CX rejects oversize writes and has no queued writes.
                let chunk = max(20, p.maximumWriteValueLength(for: type))
                var i = 0
                while i < data.count {
                    p.writeValue(data.subdata(in: i..<min(i + chunk, data.count)), for: w, type: type)
                    i += chunk
                }

                self.queue.asyncAfter(deadline: .now() + timeout) {
                    guard let pend = self.pending, pend.id == id else { return }
                    self.pending = nil
                    let partial = String(decoding: self.rxBuffer, as: UTF8.self)
                    self.onTraffic?(.timeout, "\(command) after \(timeout)s, partial=\(partial)")
                    pend.cont.resume(throwing: ELMError.timeout)
                }
            }
        }
    }

    // MARK: Internals (queue only)

    private func waitForPoweredOn() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                switch self.central.state {
                case .poweredOn: c.resume()
                case .unknown, .resetting: self.poweredOnWaiters.append(c)
                default: c.resume(throwing: TransportError.bluetoothUnavailable(self.central.state))
                }
            }
        }
    }

    private func attach(_ p: CBPeripheral, waiting: Bool = false) {
        central.stopScan()
        peripheral = p
        peripheralName = p.name ?? "OBDLink CX"
        p.delegate = self
        onStateChange?(waiting ? .waiting("Waiting for \(peripheralName)") : .connecting(name: peripheralName))
        central.connect(p)
    }

    private func finishConnect(_ result: Result<Void, Error>) {
        guard let c = connectCont else { return }
        connectCont = nil
        c.resume(with: result)
    }

    private func failPending(_ error: Error) {
        if let p = pending { pending = nil; p.cont.resume(throwing: error) }
        rxBuffer.removeAll(keepingCapacity: true)
    }
}

extension OBDLinkTransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let waiters = poweredOnWaiters
        switch central.state {
        case .poweredOn:
            poweredOnWaiters = []
            waiters.forEach { $0.resume() }
        case .unknown, .resetting:
            break
        default:
            poweredOnWaiters = []
            waiters.forEach { $0.resume(throwing: TransportError.bluetoothUnavailable(central.state)) }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let name = p.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
        guard connectCont != nil, peripheral == nil || peripheral?.state == .disconnected else { return }
        guard services.contains(Self.serviceUUID) || name.localizedCaseInsensitiveContains("OBDLink") else { return }
        attach(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        onStateChange?(.connecting(name: peripheralName))
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.lastPeripheralKey)
        p.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        finishConnect(.failure(error ?? TransportError.disconnected))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        writeChar = nil
        failPending(TransportError.disconnected)
        finishConnect(.failure(error ?? TransportError.disconnected))
        onDisconnect?()
    }
}

extension OBDLinkTransport: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            finishConnect(.failure(error ?? TransportError.disconnected)); return
        }
        p.discoverCharacteristics([Self.notifyUUID, Self.writeUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        writeChar = chars.first { $0.uuid == Self.writeUUID }
        guard let notify = chars.first(where: { $0.uuid == Self.notifyUUID }), writeChar != nil else {
            finishConnect(.failure(error ?? TransportError.disconnected)); return
        }
        // Subscribing triggers iOS pairing on first use (CX allows bonding for 5 min after power-on).
        p.setNotifyValue(true, for: notify)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if let error { finishConnect(.failure(error)) } else if c.isNotifying { finishConnect(.success(())) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == Self.notifyUUID, let data = c.value else { return }
        rxBuffer.append(data)
        // One notification can hold several prompt-terminated chunks (stale + real); handle each.
        while let prompt = rxBuffer.firstIndex(of: UInt8(ascii: ">")) {
            let text = String(decoding: rxBuffer[rxBuffer.startIndex..<prompt], as: UTF8.self)
            rxBuffer.removeSubrange(rxBuffer.startIndex...prompt)
            guard let p = pending else { onTraffic?(.unsolicited, text); continue }
            guard p.accept(text) else { onTraffic?(.stale, text); continue }
            pending = nil
            onTraffic?(.rx, text)
            p.cont.resume(returning: ELMEcho.strip(text, command: p.command))
        }
    }
}
