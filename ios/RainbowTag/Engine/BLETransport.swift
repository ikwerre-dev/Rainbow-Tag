import CoreBluetooth
import Foundation

protocol BLETransportDelegate: AnyObject {
    /// Our own record first, then every record we can relay.
    func bleFramesToSend() -> [Frame]
    func ble(received frame: Frame, from device: UUID)
    /// Chat messages to hand this device, already split to `maxLength`.
    func bleChatFrames(for device: UUID, maxLength: Int) -> [Data]
    func ble(receivedChat frame: ChatFrame, from device: UUID)
    /// Our public-mode card frame, if public mode is on.
    func blePublicCard() -> Data?
    func ble(receivedPublicCard card: PublicCard, from device: UUID)
    func ble(rssi: Int, from device: UUID)
    func ble(poweredOn: Bool)
    /// Central side: our `memberID ‖ token` if we want UWB with this device.
    func bleUWBRequest(for device: UUID) -> Data?
    /// Peripheral side: a peer sent `memberID ‖ token`; return ours.
    func ble(uwbRequest: Data, from device: UUID) -> Data?
    /// Central side: the peer's `memberID ‖ token`.
    func ble(uwbReply: Data, from device: UUID)
}

/// Every phone both advertises (peripheral) and scans (central).
///
/// iOS can't put custom data in an advertisement, so the advertisement only
/// says "a Rainbow Tag phone is here". The scanning phone then connects for a few
/// seconds and both sides swap their whole table. See docs/protocol.md.
final class BLETransport: NSObject {
    static let serviceUUID = CBUUID(string: "6E3F1A40-7C2B-4D8E-9F51-2B7A9C0D4E10")
    static let recordsUUID = CBUUID(string: "6E3F1A41-7C2B-4D8E-9F51-2B7A9C0D4E10")
    static let uwbUUID = CBUUID(string: "6E3F1A42-7C2B-4D8E-9F51-2B7A9C0D4E10")

    static let syncInterval: TimeInterval = 15
    static let linkTimeout: TimeInterval = 10
    static let maxLinks = 4

    weak var delegate: BLETransportDelegate?

    private var central: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?

    // Central side: short connections to nearby phones.
    private final class Link {
        let peripheral: CBPeripheral
        var records: CBCharacteristic?
        var uwb: CBCharacteristic?
        var writeQueue: [Data] = []
        var uwbStarted = false
        var uwbPending = false
        init(_ p: CBPeripheral) { peripheral = p }
    }
    private var links: [UUID: Link] = [:]
    private var lastSync: [UUID: Date] = [:]

    // Peripheral side.
    private var recordsCharacteristic: CBMutableCharacteristic?
    private var uwbCharacteristic: CBMutableCharacteristic?
    private var serviceAdded = false
    private var notifyQueue: [(central: CBCentral, data: Data)] = []
    private var uwbReplies: [UUID: Data] = [:]
    private var longWrites: [UUID: Data] = [:]

    func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil, options: [
                CBCentralManagerOptionRestoreIdentifierKey: "rainbowtag.central",
            ])
        }
        if peripheralManager == nil {
            peripheralManager = CBPeripheralManager(delegate: self, queue: nil, options: [
                CBPeripheralManagerOptionRestoreIdentifierKey: "rainbowtag.peripheral",
            ])
        }
    }

    func stop() {
        central?.stopScan()
        links.values.forEach { central?.cancelPeripheralConnection($0.peripheral) }
        links.removeAll()
        peripheralManager?.stopAdvertising()
        peripheralManager?.removeAllServices()
        serviceAdded = false
        notifyQueue.removeAll()
    }

    /// Called every few seconds. Restarting the scan makes iOS report
    /// phones again in the background, where duplicates are suppressed.
    private var lastScanRestart = Date.distantPast
    func tick() {
        guard let central, central.state == .poweredOn else { return }
        if Date().timeIntervalSince(lastScanRestart) > 30 {
            central.stopScan()
            scan()
        }
    }

    /// Ask for an early sync with a device, e.g. to start UWB.
    func syncSoon(_ device: UUID) {
        lastSync[device] = nil
    }

    private func scan() {
        lastScanRestart = Date()
        central?.scanForPeripherals(withServices: [Self.serviceUUID], options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: true,
        ])
    }

    private func setUpService() {
        guard let pm = peripheralManager, pm.state == .poweredOn else { return }
        if !serviceAdded {
            let records = CBMutableCharacteristic(
                type: Self.recordsUUID, properties: [.write, .notify], value: nil, permissions: [.writeable])
            let uwb = CBMutableCharacteristic(
                type: Self.uwbUUID, properties: [.write, .read], value: nil, permissions: [.writeable, .readable])
            let service = CBMutableService(type: Self.serviceUUID, primary: true)
            service.characteristics = [records, uwb]
            recordsCharacteristic = records
            uwbCharacteristic = uwb
            pm.add(service)
        } else if !pm.isAdvertising {
            advertise()
        }
    }

    private func advertise() {
        peripheralManager?.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
        ])
    }

    private func finish(_ id: UUID) {
        guard let link = links.removeValue(forKey: id) else { return }
        lastSync[id] = Date()
        central?.cancelPeripheralConnection(link.peripheral)
    }
}

// MARK: - Central (we connect to them)

extension BLETransport: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            scan()
        } else {
            links.removeAll()
        }
        delegate?.ble(poweredOn: central.state == .poweredOn)
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // Drop connections from before the app was relaunched; the scan
        // resumes by itself.
        for p in dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [] {
            central.cancelPeripheralConnection(p)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        let rssi = RSSI.intValue
        if rssi < 0 && rssi > -110 { delegate?.ble(rssi: rssi, from: id) }

        guard links[id] == nil, links.count < Self.maxLinks,
              Date().timeIntervalSince(lastSync[id] ?? .distantPast) > Self.syncInterval
        else { return }

        links[id] = Link(peripheral)
        central.connect(peripheral)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.linkTimeout) { [weak self] in
            self?.finish(id)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish(peripheral.identifier)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if links[peripheral.identifier] != nil { finish(peripheral.identifier) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            finish(peripheral.identifier)
            return
        }
        peripheral.discoverCharacteristics([Self.recordsUUID, Self.uwbUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        for c in service.characteristics ?? [] {
            if c.uuid == Self.recordsUUID { link.records = c }
            if c.uuid == Self.uwbUUID { link.uwb = c }
        }
        guard let records = link.records else {
            finish(peripheral.identifier)
            return
        }
        // Subscribing makes the other side send us its table.
        peripheral.setNotifyValue(true, for: records)
        let maxLength = peripheral.maximumWriteValueLength(for: .withResponse)
        link.writeQueue = (delegate?.bleFramesToSend() ?? []).map(\.bytes).filter { $0.count <= maxLength }
            + (delegate?.blePublicCard().map { [$0] } ?? []).filter { $0.count <= maxLength }
            + (delegate?.bleChatFrames(for: peripheral.identifier, maxLength: maxLength) ?? [])
        writeNext(link)
    }

    private func writeNext(_ link: Link) {
        guard let records = link.records else { return }
        if link.writeQueue.isEmpty {
            // Give their notifications a moment to arrive, then hang up,
            // unless a UWB exchange is under way.
            let id = link.peripheral.identifier
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, let link = self.links[id], !link.uwbPending else { return }
                self.finish(id)
            }
            return
        }
        link.peripheral.writeValue(link.writeQueue.removeFirst(), for: records, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = links[peripheral.identifier] else { return }
        if characteristic.uuid == Self.recordsUUID {
            writeNext(link)
        } else if characteristic.uuid == Self.uwbUUID {
            if error == nil {
                peripheral.readValue(for: characteristic) // their token
            } else {
                link.uwbPending = false
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        guard error == nil, let value = characteristic.value else { return }

        if characteristic.uuid == Self.recordsUUID, let frame = Frame(bytes: value) {
            delegate?.ble(received: frame, from: id)
            // Once we know who this is, maybe start UWB.
            if frame.isOwn, let link = links[id], let uwb = link.uwb, !link.uwbStarted,
               let request = delegate?.bleUWBRequest(for: id) {
                link.uwbStarted = true
                link.uwbPending = true
                peripheral.writeValue(request, for: uwb, type: .withResponse)
            }
        } else if characteristic.uuid == Self.recordsUUID, let chat = ChatFrame(bytes: value) {
            delegate?.ble(receivedChat: chat, from: id)
        } else if characteristic.uuid == Self.recordsUUID, let card = PublicCardFrame.card(from: value) {
            delegate?.ble(receivedPublicCard: card, from: id)
        } else if characteristic.uuid == Self.uwbUUID {
            delegate?.ble(uwbReply: value, from: id)
            links[id]?.uwbPending = false
            finish(id)
        }
    }
}

// MARK: - Peripheral (they connect to us)

extension BLETransport: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn {
            setUpService()
        } else {
            serviceAdded = false
            notifyQueue.removeAll()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        guard let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService],
              let service = services.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        for c in service.characteristics ?? [] {
            if c.uuid == Self.recordsUUID { recordsCharacteristic = c as? CBMutableCharacteristic }
            if c.uuid == Self.uwbUUID { uwbCharacteristic = c as? CBMutableCharacteristic }
        }
        serviceAdded = recordsCharacteristic != nil && uwbCharacteristic != nil
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { return }
        serviceAdded = true
        advertise()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.recordsUUID else { return }
        let maxLength = central.maximumUpdateValueLength
        for frame in delegate?.bleFramesToSend() ?? [] where frame.bytes.count <= maxLength {
            notifyQueue.append((central, frame.bytes))
        }
        if let card = delegate?.blePublicCard(), card.count <= maxLength {
            notifyQueue.append((central, card))
        }
        for data in delegate?.bleChatFrames(for: central.identifier, maxLength: maxLength) ?? [] {
            notifyQueue.append((central, data))
        }
        flushNotifications()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        notifyQueue.removeAll { $0.central.identifier == central.identifier }
        uwbReplies[central.identifier] = nil
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushNotifications()
    }

    private func flushNotifications() {
        guard let pm = peripheralManager, let records = recordsCharacteristic else { return }
        while let next = notifyQueue.first {
            guard pm.updateValue(next.data, for: records, onSubscribedCentrals: [next.central]) else {
                return // queue full; peripheralManagerIsReady will call again
            }
            notifyQueue.removeFirst()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        // Long writes arrive as several requests with offsets.
        var assembled: [(central: CBCentral, uuid: CBUUID, value: Data)] = []
        for request in requests.sorted(by: { $0.offset < $1.offset }) {
            guard let value = request.value else { continue }
            if let i = assembled.firstIndex(where: {
                $0.central.identifier == request.central.identifier && $0.uuid == request.characteristic.uuid
            }) {
                assembled[i].value.append(value)
            } else {
                assembled.append((request.central, request.characteristic.uuid, value))
            }
        }

        for item in assembled {
            let id = item.central.identifier
            if item.uuid == Self.recordsUUID, let frame = Frame(bytes: item.value) {
                delegate?.ble(received: frame, from: id)
            } else if item.uuid == Self.recordsUUID, let chat = ChatFrame(bytes: item.value) {
                delegate?.ble(receivedChat: chat, from: id)
            } else if item.uuid == Self.recordsUUID, let card = PublicCardFrame.card(from: item.value) {
                delegate?.ble(receivedPublicCard: card, from: id)
            } else if item.uuid == Self.uwbUUID {
                uwbReplies[id] = delegate?.ble(uwbRequest: item.value, from: id)
            }
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == Self.uwbUUID,
              let reply = uwbReplies[request.central.identifier] else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        guard request.offset <= reply.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = reply.subdata(in: request.offset..<reply.count)
        peripheral.respond(to: request, withResult: .success)
    }
}
