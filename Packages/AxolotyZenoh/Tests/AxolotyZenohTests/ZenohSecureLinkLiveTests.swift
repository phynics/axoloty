// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Testing

@testable import Axoloty
import AxolotyProtocol
@testable import AxolotyZenoh

/// QUIC links with certificates on both sides (#1285).
///
/// They also check the texts in the log of Zenoh from which the façade reads why a
/// certificate was refused.
extension ZenohPeerLiveIntegrationTests {
    @Test("hosts with certificates and a TCP host on loopback exchange messages through an entry point")
    func secureEntryPoint() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let (secure, plain) = (try secureEndpoint(), try freeEndpoint())
        let entry = try secureEntryPoint(
            listen: [secure, plain], security: try certificates.issue("entry", allowedNames: ["host-a"])
        )
        let clients = [
            try ZenohBinding(connectEndpoints: [secure], security: try certificates.issue("host-a")),
            try ZenohBinding(connectEndpoints: [plain]),
        ]
        try await withStoppedBindings(clients + [entry]) {
            try await entry.start { _ in }
            try await exchange(try await startHosts(clients), marker: 1)
        }
    }

    @Test("presence works between hosts with allowed names")
    func securePresence() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let endpoint = try secureEndpoint()
        let entry = try secureEntryPoint(
            listen: [endpoint], security: try certificates.issue("entry", allowedNames: ["host-a", "host-b"])
        )
        let ownerBinding = try ZenohBinding(connectEndpoints: [endpoint], security: try certificates.issue("host-a"))
        try await withStoppedBindings([entry]) {
            try await entry.start { _ in }
            let namespace = uniqueNamespace()
            let owner = try presenceRuntime(0, namespace: namespace, transport: ownerBinding)
            let observer = try presenceRuntime(1, namespace: namespace, transport: try ZenohBinding(
                connectEndpoints: [endpoint], security: try certificates.issue("host-b")
            ))
            try await withStoppedRuntimes([observer, owner]) {
                try await owner.start()
                try await observer.start()
                try await eventually("the observer to see the owner", within: .seconds(10)) {
                    await observer.diagnosticsSnapshot().activeObjects == 1
                }
                await ownerBinding.stop()
                try await eventually("the observer to miss the owner", within: .seconds(6)) {
                    await observer.diagnosticsSnapshot().activeObjects == 0
                }
            }
        }
    }

    @Test("a peer finds another one by multicast and uses its certificate")
    func securePeersFindEachOther() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let addresses = "DNS:peer," + localAddresses().map { "IP:\($0)" }.joined(separator: ",")
        let peers = try ["peer-a", "peer-b"].map {
            try ZenohBinding(mode: .peer, security: try certificates.issue(
                $0, address: addresses, allowedNames: ["peer-a", "peer-b"]
            ))
        }
        try await withStoppedBindings(peers) {
            try await exchange(try await startHosts(peers), marker: 1)
        }
    }

    /// An entry point also announces its `quic/` endpoint to the hosts of its own network.
    @Test("a peer without a certificate finds an entry point and does not try its QUIC endpoint")
    func plainPeerFindsSecureEntryPoint() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let entry = try ZenohBinding(
            mode: .router, listenEndpoints: [try secureEndpoint(), try freeEndpoint()],
            multicastScoutingEnabled: true, security: try certificates.issue("entry")
        )
        let peer = try ZenohBinding(mode: .peer)
        try await withStoppedBindings([peer, entry]) {
            let before = ZenohBinding.certificateRefusals()
            try await exchange(try await startHosts([entry, peer]), marker: 1)
            // The peer tries the endpoints one after the other, also when it has a link.
            try await Task.sleep(for: .seconds(1))
            #expect(ZenohBinding.certificateRefusals() == before)
        }
    }

    enum RefusedHost: CaseIterable {
        case otherAuthority, authorityWithSameName, expired, entryPointWithWrongName
    }

    @Test("a refused certificate gives an error on the connecting host and a count", arguments: RefusedHost.allCases)
    func refusedCertificate(_ kind: RefusedHost) async throws {
        let certificates = try ZenohTestCertificates()
        let others = try ZenohTestCertificates(
            authority: kind == .authorityWithSameName ? "test authority" : "other authority"
        )
        defer {
            certificates.remove()
            others.remove()
        }
        let endpoint = try secureEndpoint()
        let address = kind == .entryPointWithWrongName ? "DNS:elsewhere.test" : "DNS:localhost,IP:127.0.0.1"
        let entry = try secureEntryPoint(listen: [endpoint], security: try certificates.issue("entry", address: address))
        let security: ZenohLinkSecurity
        let reason: ZenohCertificateRefusals.Reason
        switch kind {
        case .otherAuthority, .authorityWithSameName:
            let foreign = try others.issue("host-a")
            security = ZenohLinkSecurity(
                authorityFile: try certificates.issue("host-a").authorityFile,
                certificateFile: foreign.certificateFile, privateKeyFile: foreign.privateKeyFile
            )
            reason = .unknownAuthority
        case .expired:
            security = try certificates.issue("host-a", validUntil: Date(timeIntervalSinceNow: -3_600))
            reason = .expired
        case .entryPointWithWrongName:
            security = try certificates.issue("host-a")
            reason = .wrongName
        }
        let client = try ZenohBinding(connectEndpoints: [endpoint], security: security)
        try await withStoppedBindings([client, entry]) {
            try await entry.start { _ in }
            let before = ZenohBinding.certificateRefusals()
            let error = await #expect(throws: AxolotyError.self) { try await client.start { _ in } }
            guard case .runtime(code: .brokerUnavailable, let text)? = error else {
                Issue.record("unexpected error: \(String(describing: error))")
                return
            }
            print("refused \(kind): \(text)")
            // A host whose certificate is refused does not always learn the reason.
            let expected = kind == .entryPointWithWrongName ? "certificate of the other host" : "of this"
            #expect(text.contains(expected))
            try await eventually("the refusal to be counted", within: .seconds(5)) {
                ZenohBinding.certificateRefusals().count > before.count
            }
            #expect(ZenohBinding.certificateRefusals().lastReason == reason)
        }
    }

    @Test("no message passes to or from a host whose name is not allowed")
    func nameThatIsNotAllowed() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let endpoint = try secureEndpoint()
        let entry = try secureEntryPoint(
            listen: [endpoint], security: try certificates.issue("entry", allowedNames: ["host-a"])
        )
        let clients = try ["host-a", "host-b"].map {
            try ZenohBinding(connectEndpoints: [endpoint], security: try certificates.issue($0))
        }
        try await withStoppedBindings(clients + [entry]) {
            let before = ZenohBinding.certificateRefusals()
            let hosts = try await startHosts([entry] + clients)
            // The allowed host works, so the silence of the other one means something.
            try await exchange([hosts[0], hosts[1]], marker: 1)
            for marker in UInt8(1)...20 {
                for (sender, receiver) in [(hosts[2], hosts[0]), (hosts[0], hosts[2]), (hosts[2], hosts[1])] {
                    try await sender.binding.perform(
                        .publish(RuntimeOutboundMessage(route: receiver.route, payload: [100 + marker]))
                    )
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            for host in hosts {
                #expect(!(1...20).contains { host.recorder.contains(route: host.route, payload: [100 + $0]) })
            }
            let refusals = ZenohBinding.certificateRefusals()
            #expect(refusals.count > before.count)
            #expect(refusals.lastReason == .notAllowed)
            #expect(!refusals.lastWasOwnCertificate)
        }
    }

    /// The test waits until two seconds after the end of the old certificate and then
    /// replaces the entry point. A link is then possible only with the new files. Right
    /// at the end it is not, because Zenoh compares whole seconds.
    @Test("a client uses replaced certificate files for its next link")
    func replacedCertificate() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let endpoint = try secureEndpoint()
        let entrySecurity = try certificates.issue("entry")
        let entry = try secureEntryPoint(listen: [endpoint], security: entrySecurity)
        let nextEntry = try secureEntryPoint(listen: [endpoint], security: entrySecurity)
        let end = Date(timeIntervalSinceNow: 8)
        let security = try certificates.issue("host-a", validUntil: end)
        let client = try ZenohBinding(connectEndpoints: [endpoint], security: security)
        try await withStoppedBindings([client, entry, nextEntry]) {
            let hosts = try await startHosts([entry, client])
            try await exchange(hosts, marker: 1)
            let before = ZenohBinding.certificateRefusals()
            #expect(try certificates.issue("host-a") == security)
            try await eventually("the link to end with the certificate", within: .seconds(15)) {
                ZenohBinding.certificateRefusals().count > before.count
            }
            #expect(ZenohBinding.certificateRefusals().lastReason == .expired)
            await entry.stop()
            try await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow) + 2))
            try await exchange([try await startHosts([nextEntry])[0], hosts[1]], marker: 2)
        }
    }

    @Test("a file that cannot be read is an error that names it")
    func missingFile() async throws {
        let certificates = try ZenohTestCertificates()
        defer { certificates.remove() }
        let security = try certificates.issue("host-a")
        try FileManager.default.removeItem(atPath: security.privateKeyFile)
        let client = try ZenohBinding(connectEndpoints: [try secureEndpoint()], security: security)
        let error = await #expect(throws: AxolotyError.self) { try await client.start { _ in } }
        guard case .invalidConfiguration(option: "security.privateKeyFile", _)? = error else {
            Issue.record("unexpected error: \(String(describing: error))")
            return
        }
    }

    private func secureEndpoint() throws -> String {
        try freeEndpoint().replacingOccurrences(of: "tcp/", with: "quic/")
    }

    private func secureEntryPoint(listen: [String], security: ZenohLinkSecurity) throws -> ZenohBinding {
        try ZenohBinding(
            mode: .router, listenEndpoints: listen, multicastScoutingEnabled: false, security: security
        )
    }

    /// The addresses of this machine, because multicast finds a host by address.
    private func localAddresses() -> [String] {
        var addresses: Set<String> = ["127.0.0.1", "::1"]
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return addresses.sorted() }
        defer { freeifaddrs(first) }
        for entry in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let address = entry?.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let length = family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(length), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let text = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            addresses.insert(String(text.prefix { $0 != "%" }))
        }
        return addresses.sorted()
    }
}
#endif
