import Foundation
import ID4Core

/// Talks ELM/STN over the transport: init, ECU selection (cached), UDS 0x22 reads. Read-only by design:
/// the only non-0x22 service ever sent is 10 03 (extended session) for ECUs that require it.
actor ELMSession {
    private let transport: OBDLinkTransport
    private let catalog: PIDCatalog
    private var currentECU: String?
    /// What the adapter holds right now; nil = unknown, so the next select resends everything.
    private var adapterState: ELMAdapterState?
    private(set) var adapterID: String = ""

    init(transport: OBDLinkTransport, catalog: PIDCatalog) {
        self.transport = transport
        self.catalog = catalog
    }

    func initialize() async throws {
        currentECU = nil
        adapterState = nil
        var ati = "", sti = ""
        for cmd in ELMCommands.initSequence {
            let reply: String
            if cmd == "ATZ" {
                // Echo state before the reset is unknown (another app may have left E0), so wait for the banner.
                reply = try await transport.send(cmd, timeout: 4, accept: { ELMEcho.isResetBanner($0) })
            } else {
                reply = try await transport.send(cmd, timeout: 1.5)
            }
            if cmd == "ATI" { ati = reply }
            if cmd == "STI" { sti = reply }
        }
        adapterID = ELMEcho.adapterIdentity(ati: ati, sti: sti)
    }

    var selectedECU: String? { currentECU }

    func select(ecuKey: String) async throws {
        guard ecuKey != currentECU else { return }
        guard let ecu = catalog.ecus[ecuKey] else { throw ELMError.unexpectedResponse("unknown ECU \(ecuKey)") }
        let plan = ELMCommands.select(ecu, from: adapterState)
        currentECU = nil      // invalidate until every command lands
        adapterState = nil
        for cmd in plan.commands {
            let reply = try await transport.send(cmd)
            if cmd.hasPrefix("AT"), reply.contains("?") { throw ELMError.adapterError("\(cmd) -> ?") }
            if cmd == "1003" {
                // Positive 50 03 or a pending; a negative here means 0x22 will fail too, so surface it.
                if let msg = try? ELMResponseParser.messages(from: reply).last, msg.first == 0x7F, msg.count >= 3 {
                    throw ELMError.negativeResponse(service: msg[1], nrc: msg[2])
                }
            }
        }
        currentECU = ecuKey
        adapterState = plan.state
    }

    /// The adapter's own 12 V reading at the OBD pin. Never touches the CAN bus, so it is safe while the
    /// car sleeps. nil if the adapter doesn't support ATRV.
    func batteryVoltage() async throws -> Double? {
        CarPower.parseATRV(try await transport.send("ATRV"))
    }

    /// Adapter-only query (e.g. STSLLT), for the session log. Never touches the bus; errors ignored.
    func adapterQuery(_ cmd: String) async {
        _ = try? await transport.send(cmd)
    }

    /// Returns the decoded value and the raw reply (for the session log).
    func read(_ pid: PIDDefinition) async throws -> (value: Double, raw: String) {
        try await select(ecuKey: pid.ecu)
        do {
            let raw = try await transport.send(ELMCommands.readDID(pid.did, responses: pid.responses))
            let payload = try ELMResponseParser.readDIDPayload(raw: raw, did: pid.did)
            if pid.decoder.isNotAvailable(payload) { throw ELMError.notAvailable }
            guard let v = pid.decoder.decode(payload) else { throw ELMError.decodeFailed(payloadBytes: payload.count) }
            return (v, raw)
        } catch let e as ELMError {
            switch e {
            case .noData, .negativeResponse, .decodeFailed, .notAvailable:
                break   // ECU answered (or declined): adapter settings are still good
            default:
                // Timeout / adapter error (e.g. LV RESET): don't trust cached headers any more.
                currentECU = nil
                adapterState = nil
            }
            throw e
        }
    }
}
