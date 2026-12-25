// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation

@testable import AxolotyZenoh

/// A private authority for one test, made with the `openssl` of the system.
///
/// No key is part of the repository. It uses only options that OpenSSL and the
/// LibreSSL of macOS share.
struct ZenohTestCertificates {
    enum Failure: Error {
        case openssl([String], String)
    }

    let directory: URL
    private var authorityFile: String { directory.appendingPathComponent("ca.pem").path }

    init(authority: String = "test authority") throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("axoloty certificates \(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write("", to: "index.txt")
        try write("01\n", to: "serial")
        try write("""
        [req]
        distinguished_name = subject
        x509_extensions = authority
        [subject]
        [authority]
        basicConstraints = critical,CA:TRUE
        [ca]
        default_ca = store
        [store]
        database = index.txt
        serial = serial
        new_certs_dir = .
        default_md = sha256
        policy = policy
        unique_subject = no
        [policy]
        commonName = supplied

        """, to: "openssl.cnf")
        try makeKey("ca")
        try openssl(
            "req", "-x509", "-new", "-config", "openssl.cnf", "-key", "ca.key", "-subj", "/CN=\(authority)",
            "-days", "2", "-out", "ca.pem"
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Issues a certificate and returns the settings that use it. A certificate with
    /// the same name replaces the files of the earlier one.
    func issue(
        _ name: String, address: String = "DNS:localhost,IP:127.0.0.1",
        validUntil end: Date = Date(timeIntervalSinceNow: 86_400), allowedNames: [String]? = nil
    ) throws -> ZenohLinkSecurity {
        let next = "\(name)-\(UUID().uuidString.lowercased())"
        try makeKey(next)
        try write("basicConstraints=CA:FALSE\nsubjectAltName=\(address)\n", to: "\(next).ext")
        try openssl("req", "-new", "-config", "openssl.cnf", "-key", "\(next).key", "-subj", "/CN=\(name)", "-out", "\(next).csr")
        try openssl(
            "ca", "-batch", "-notext", "-config", "openssl.cnf", "-cert", "ca.pem", "-keyfile", "ca.key",
            "-in", "\(next).csr", "-out", "\(next).pem", "-extfile", "\(next).ext",
            "-startdate", Self.text(Date(timeIntervalSince1970: 1_700_000_000)), "-enddate", Self.text(end)
        )
        for kind in ["pem", "key"] {
            let data = try Data(contentsOf: directory.appendingPathComponent("\(next).\(kind)"))
            try data.write(to: directory.appendingPathComponent("\(name).\(kind)"), options: .atomic)
        }
        return ZenohLinkSecurity(
            authorityFile: authorityFile, certificateFile: directory.appendingPathComponent("\(name).pem").path,
            privateKeyFile: directory.appendingPathComponent("\(name).key").path, allowedNames: allowedNames
        )
    }

    private func makeKey(_ name: String) throws {
        try openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "\(name).sec1")
        try openssl("pkcs8", "-topk8", "-nocrypt", "-in", "\(name).sec1", "-out", "\(name).key")
    }

    private func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    }

    private static func text(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return formatter.string(from: date)
    }

    private func openssl(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.openssl(arguments, String(decoding: output, as: UTF8.self))
        }
    }
}
#endif
