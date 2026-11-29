import CryptoKit
import Foundation

/// The contract package as this repo keeps it (`Contracts/lumenbox-contract/`): where it is, the
/// manifest that lists its files, and the hex its vectors are written in.
enum ContractPackageFiles {
    /// Found from this file's own path, so the tests run from any working directory.
    static let root: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // ContractPackageSupport.swift
        .deletingLastPathComponent()   // LumenBoxKitTests
        .deletingLastPathComponent()   // Tests
        .appendingPathComponent("Contracts/lumenbox-contract", isDirectory: true)

    /// `manifest.json`: what the package is, and every file in it with its digest.
    struct Manifest: Decodable {
        let name: String
        let version: String
        let api: String
        let files: [File]

        struct File: Decodable {
            let path: String
            /// `openapi`, `response`, `forward-compat`, `event`, `error` or `vectors`.
            let role: String
            let operationId: String?
            /// For an `error` example: the `Error.code` it shows, and the status it comes with.
            let code: String?
            let status: Int?
            let schema: String?
            let sha256: String
            let bytes: Int
        }
    }

    static func loadManifest() throws -> Manifest {
        try JSONDecoder().decode(Manifest.self, from: data("manifest.json"))
    }

    static func data(_ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }

    static func hex(_ string: String) -> Data {
        var out = Data(capacity: string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            out.append(UInt8(string[index..<next], radix: 16) ?? 0)
            index = next
        }
        return out
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        hex(Data(SHA256.hash(data: data)))
    }
}
