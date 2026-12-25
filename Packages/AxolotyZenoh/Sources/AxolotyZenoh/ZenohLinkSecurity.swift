// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
import AxolotyZenohCore
import Foundation

/// The certificates that encrypt links and show who connects.
///
/// A `quic/` endpoint needs them. Both sides of a QUIC link must show a certificate
/// of the same private authority, and the certificate of the listening side must have
/// the name or address that the other side connects to. No setting turns this off.
///
/// When Zenoh connects, it also accepts a certificate of a public authority for the name
/// of the endpoint. Set ``allowedNames`` to names that no public authority issues, such
/// as `entry-a`, to refuse them.
///
/// To replace a certificate, replace its files before it expires. A host that connects
/// uses them for its next link. A host that listens uses them after it starts again.
public struct ZenohLinkSecurity: Sendable, Equatable {
    /// The most names in ``allowedNames``.
    public static let maximumAllowedNameCount = 64

    /// Path of the PEM file with the certificate of the private authority.
    public let authorityFile: String
    /// Path of the PEM file with the certificate of this host.
    public let certificateFile: String
    /// Path of the PEM file with the private key of this host.
    public let privateKeyFile: String
    /// The common names (CN) of the certificates whose hosts may exchange messages
    /// with this one, or `nil` for every certificate of the authority.
    ///
    /// A host with another name can connect, but no message passes in either
    /// direction. It cannot see why. Hosts on `tcp/` endpoints have no name, and the
    /// list does not apply to them.
    public let allowedNames: [String]?

    /// Creates the certificates for the links of one host.
    ///
    /// ``ZenohBindingConfiguration`` checks the values, and the start of the binding
    /// checks that the files can be read.
    ///
    /// - Parameters:
    ///   - authorityFile: Path of the certificate of the private authority. Each
    ///     path has at most 1,024 UTF-8 bytes, and no control character or one of
    ///     `"`, `\\`, `;`, `?` and `#`.
    ///   - certificateFile: Path of the certificate of this host.
    ///   - privateKeyFile: Path of the private key of this host.
    ///   - allowedNames: The common names that may exchange messages with this
    ///     host, from 1 to ``maximumAllowedNameCount``, or `nil` for every
    ///     certificate of the authority. Each has 1 to 64 printable ASCII bytes, and
    ///     no `"`, `\\` or `*`.
    public init(authorityFile: String, certificateFile: String, privateKeyFile: String, allowedNames: [String]? = nil) {
        self.authorityFile = authorityFile
        self.certificateFile = certificateFile
        self.privateKeyFile = privateKeyFile
        self.allowedNames = allowedNames
    }

    var coreCertificates: ZenohCertificates {
        ZenohCertificates(
            authorityFile: authorityFile, certificateFile: certificateFile, privateKeyFile: privateKeyFile,
            allowedNames: allowedNames ?? []
        )
    }

    func validate() throws(ZenohBindingConfigurationError) {
        for path in [authorityFile, certificateFile, privateKeyFile] {
            // Zenoh puts the paths into endpoint settings, where these have a meaning.
            guard (1...1_024).contains(path.utf8.count), Self.hasPlainCharacters(path),
                  !path.contains(where: { ";?#".contains($0) }) else {
                throw .invalidSecurityFile
            }
        }
        guard let allowedNames else { return }
        guard (1...Self.maximumAllowedNameCount).contains(allowedNames.count),
              allowedNames.allSatisfy({ name in
                  (1...64).contains(name.utf8.count) && Self.hasPlainCharacters(name)
                      && name.utf8.allSatisfy { $0 < 0x7F && $0 != 0x2A }
              }) else {
            throw .invalidAllowedName
        }
    }

    /// Zenoh reports a missing file only in its log.
    func requireReadableFiles() throws(AxolotyError) {
        let files = [
            ("authorityFile", authorityFile), ("certificateFile", certificateFile), ("privateKeyFile", privateKeyFile),
        ]
        for (option, path) in files where !FileManager.default.isReadableFile(atPath: path) {
            throw AxolotyError.invalidConfiguration(option: "security.\(option)", reason: "cannot read the file")
        }
    }

    private static func hasPlainCharacters(_ text: String) -> Bool {
        text.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F && $0 != 0x22 && $0 != 0x5C }
    }
}

/// The certificates that were refused in this process, by this host or by another.
public struct ZenohCertificateRefusals: Sendable, Equatable {
    /// Why a certificate was refused.
    public enum Reason: Sendable, Equatable {
        /// It does not come from the private authority. The other authority can have
        /// the same name.
        case unknownAuthority
        /// It has expired.
        case expired
        /// It does not have the name or address of the endpoint.
        case wrongName
        /// Its common name is not in ``ZenohLinkSecurity/allowedNames``.
        case notAllowed
        /// Another reason, such as a certificate that is not valid yet.
        case invalid
    }

    /// How many times a certificate was refused. One attempt can count more than
    /// once, and a host that tries again counts again.
    public let count: Int
    /// Why the last one was refused, or `nil` if none was.
    public let lastReason: Reason?
    /// Whether the last one was the certificate of this host, refused by another.
    public let lastWasOwnCertificate: Bool

    init(_ status: ZenohCertificateRefusalStatus) {
        count = Int(status.count)
        lastWasOwnCertificate = status.isOwnCertificate
        lastReason = status.problem.map { problem in
            switch problem {
            case .unknownAuthority: .unknownAuthority
            case .expired: .expired
            case .wrongName: .wrongName
            case .notAllowed: .notAllowed
            case .invalid: .invalid
            }
        }
    }

    /// Explains why a session with certificates did not open.
    ///
    /// Zenoh does not always say it. A host whose certificate was refused can see
    /// only that the connection closed.
    static func openFailure(before: ZenohCertificateRefusals, after: ZenohCertificateRefusals) -> AxolotyError {
        var reason = "Zenoh session open failed. If the other host runs, it probably refused the certificate of this one"
        if after.count != before.count, let lastReason = after.lastReason {
            let owner = after.lastWasOwnCertificate ? "this host" : "the other host"
            switch lastReason {
            case .unknownAuthority: reason = "The certificate of \(owner) does not come from the private authority"
            case .expired: reason = "The certificate of \(owner) has expired"
            case .wrongName: reason = "The certificate of \(owner) does not have the name of the endpoint"
            case .notAllowed, .invalid: reason = "The certificate of \(owner) was refused"
            }
        }
        return .runtime(code: .brokerUnavailable, reason: reason)
    }
}

extension ZenohBinding {
    /// Reads how many certificates were refused, and why the last one was.
    ///
    /// Use it on a host that accepts connections, where a refused host is no failure,
    /// and in peer or router mode, where `start()` succeeds without a link. The numbers
    /// are for all bindings of this process, because Zenoh does not say to which one a
    /// refusal belongs. They count from the first binding with certificates. If the
    /// application set up the log of `zenoh-c` before, only names that are not allowed
    /// are counted.
    ///
    /// - Returns: The refused certificates of this process.
    public static func certificateRefusals() -> ZenohCertificateRefusals {
        ZenohCertificateRefusals(.current())
    }
}
#endif
