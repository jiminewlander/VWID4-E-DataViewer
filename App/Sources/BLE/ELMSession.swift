import Foundation
import ID4Core

/// Talks ELM/STN over the transport: init, ECU selection (cached), UDS 0x22 reads. Read-only by design:
/// the only non-0x22 service ever sent is 10 03 (extended session) for ECUs that require it.
actor ELMSession {
    private let transport: OBDLinkTransport
    private let catalog: PIDCatalog
    private var currentECU: String?
    private(set) var adapterID: String = ""

    init(transport: OBDLinkTransport, catalog: PIDCatalog) {
        self.transport = transport
        self.catalog = catalog
    }

    func initialize() async throws {
        currentECU = nil
        for cmd in ELMCommands.initSequence {
            let reply = try await transport.send(cmd, timeout: cmd == "ATZ" ? 3 : 1)
            if cmd == "ATZ" || cmd == "STI" { adapterID += reply.trimmingCharacters(in: .whitespacesAndNewlines) + " " }
        }
    }

    var selectedECU: String? { currentECU }

    func select(ecuKey: String) async throws {
        guard ecuKey != currentECU else { return }
        guard let ecu = catalog.ecus[ecuKey] else { throw ELMError.unexpectedResponse("unknown ECU \(ecuKey)") }
        let prev = currentECU.flatMap { catalog.ecus[$0] }
        currentECU = nil   // invalidate until every command lands
        for cmd in ELMCommands.select(ecu, previous: prev) {
            let reply = try await transport.send(cmd)
            if cmd.hasPrefix("AT"), reply.contains("?") { throw ELMError.adapterError("\(cmd) -> ?") }
        }
        currentECU = ecuKey
    }

    func read(_ pid: PIDDefinition) async throws -> Double {
        try await select(ecuKey: pid.ecu)
        let raw = try await transport.send(ELMCommands.readDID(pid.did))
        let payload = try ELMResponseParser.readDIDPayload(raw: raw, did: pid.did)
        guard let v = pid.decoder.decode(payload) else { throw ELMError.unexpectedResponse(raw) }
        return v
    }
}
