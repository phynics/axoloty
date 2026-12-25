// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
#if !hasFeature(Embedded)
import CAxolotyZenoh

/// The certificates for QUIC links, as paths of PEM files.
///
/// Both sides of each link show a certificate of the private authority.
public struct ZenohCertificates {
    /// The certificate of the private authority.
    public var authorityFile: String
    /// The certificate of this host.
    public var certificateFile: String
    /// The private key of this host.
    public var privateKeyFile: String
    /// The common names of the hosts that may exchange messages with this one.
    /// Empty for every certificate of the authority. At most 64.
    public var allowedNames: [String]

    /// Creates the certificates for a session.
    ///
    /// - Parameters:
    ///   - authorityFile: The certificate of the private authority.
    ///   - certificateFile: The certificate of this host.
    ///   - privateKeyFile: The private key of this host.
    ///   - allowedNames: The common names that may exchange messages with this
    ///     host. Empty for every certificate of the authority.
    public init(authorityFile: String, certificateFile: String, privateKeyFile: String, allowedNames: [String] = []) {
        self.authorityFile = authorityFile
        self.certificateFile = certificateFile
        self.privateKeyFile = privateKeyFile
        self.allowedNames = allowedNames
    }

    /// Calls `body` with a borrowed C value.
    func withCSecurity<Result>(_ body: (UnsafePointer<axoloty_zenoh_security_t>) -> Result) -> Result {
        let texts = [authorityFile, certificateFile, privateKeyFile] + allowedNames
        let bytes = texts.flatMap(\.utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            let slices = texts.map { text in
                defer { offset += text.utf8.count }
                return axoloty_zenoh_text_t(
                    bytes: buffer.baseAddress.map { $0 + offset }, length: UInt32(clamping: text.utf8.count)
                )
            }
            return slices.withUnsafeBufferPointer { slices in
                var security = axoloty_zenoh_security_t(
                    authority_file: slices[0], certificate_file: slices[1], private_key_file: slices[2],
                    allowed_names: allowedNames.isEmpty ? nil : slices.baseAddress.map { $0 + 3 },
                    allowed_name_count: UInt32(clamping: allowedNames.count)
                )
                return body(&security)
            }
        }
    }
}

/// Why a host refused a certificate.
public enum ZenohCertificateProblem: Sendable, Equatable {
    /// It does not come from the private authority.
    case unknownAuthority
    /// It has expired.
    case expired
    /// It does not have the name or address of the endpoint.
    case wrongName
    /// Its common name is not in ``ZenohCertificates/allowedNames``.
    case notAllowed
    /// Another reason, such as a certificate that is not valid yet.
    case invalid
}

/// The certificates that were refused in this process.
public struct ZenohCertificateRefusalStatus: Sendable, Equatable {
    /// How many times a certificate was refused. It wraps around.
    public let count: UInt32
    /// Why the last one was refused, or `nil` if none was.
    public let problem: ZenohCertificateProblem?
    /// Whether another host refused the certificate of this one.
    public let isOwnCertificate: Bool

    /// Reads the current numbers.
    ///
    /// - Parameter onlyConnecting: Whether to count only links that this process
    ///   tried to open.
    /// - Returns: The refused certificates of all sessions of this process.
    public static func current(onlyConnecting: Bool = false) -> ZenohCertificateRefusalStatus {
        var all = axoloty_zenoh_certificate_refusals_t()
        var connecting = axoloty_zenoh_certificate_refusals_t()
        _ = axoloty_zenoh_certificate_refusals(&all, &connecting)
        let refusals = onlyConnecting ? connecting : all
        let problem: ZenohCertificateProblem?
        switch refusals.problem {
        case AXOLOTY_ZENOH_CERTIFICATE_ACCEPTED: problem = nil
        case AXOLOTY_ZENOH_CERTIFICATE_UNKNOWN_AUTHORITY: problem = .unknownAuthority
        case AXOLOTY_ZENOH_CERTIFICATE_EXPIRED: problem = .expired
        case AXOLOTY_ZENOH_CERTIFICATE_WRONG_NAME: problem = .wrongName
        case AXOLOTY_ZENOH_CERTIFICATE_NOT_ALLOWED: problem = .notAllowed
        default: problem = .invalid
        }
        return ZenohCertificateRefusalStatus(
            count: refusals.count, problem: problem, isOwnCertificate: refusals.is_own_certificate
        )
    }
}
#endif
#endif
