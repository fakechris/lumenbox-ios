import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract

/// The server's `/api/v1` document as this repo keeps it (`Contracts/v1.openapi.json`), read as JSON,
/// so that what the client sends and reads is checked against it and not against itself.
private struct ContractDocument {
    static let deviceOperations = [
        "getMeta": ("GET", "/api/v1/meta"),
        "listAuthProviders": ("GET", "/api/v1/auth/providers"),
        "startOAuth": ("POST", "/api/v1/auth/oauth/start"),
        "exchangeOAuthCode": ("POST", "/api/v1/auth/oauth/exchange"),
        "pairDevice": ("POST", "/api/v1/auth/pair"),
        "refreshDeviceToken": ("POST", "/api/v1/auth/refresh"),
        "signOutDevice": ("POST", "/api/v1/auth/logout"),
        "getMe": ("GET", "/api/v1/me"),
        "listDevices": ("GET", "/api/v1/devices"),
        "deleteDevice": ("DELETE", "/api/v1/devices/{id}"),
    ]

    let root: [String: Any]

    static func load() throws -> ContractDocument {
        let file = URL(fileURLWithPath: #filePath)
        let document = file
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Contracts/v1.openapi.json")
        let data = try Data(contentsOf: document)
        return try ContractDocument(root: #require(JSONSerialization.jsonObject(with: data) as? [String: Any]))
    }

    var openapi: String { root["openapi"] as? String ?? "" }
    var version: String { (root["info"] as? [String: Any])?["version"] as? String ?? "" }

    func operation(_ id: String) throws -> [String: Any] {
        for (_, item) in (root["paths"] as? [String: Any] ?? [:]) {
            for (method, operation) in item as? [String: Any] ?? [:] where ["get", "post", "put", "patch", "delete"].contains(method) {
                if (operation as? [String: Any])?["operationId"] as? String == id {
                    return try #require(operation as? [String: Any])
                }
            }
        }
        throw ContractMismatch.operationNotFound(id)
    }

    var schemaNames: [String] {
        schemas.keys.sorted()
    }

    private var schemas: [String: Any] {
        ((root["components"] as? [String: Any])?["schemas"] as? [String: Any]) ?? [:]
    }

    func schema(_ name: String) throws -> [String: Any] {
        guard let schema = schemas[name] as? [String: Any] else { throw ContractMismatch.schemaNotFound(name) }
        return schema
    }

    func properties(_ name: String) throws -> [String: Any] {
        try #require(try schema(name)["properties"] as? [String: Any])
    }

    func required(_ name: String) throws -> Set<String> {
        Set((try schema(name)["required"] as? [String]) ?? [])
    }

    func property(_ schema: String, _ name: String) throws -> [String: Any] {
        try #require(try properties(schema)[name] as? [String: Any])
    }

    func acceptsOnlyItsProperties(_ name: String) throws -> Bool {
        let schema = try schema(name)
        return schema["additionalProperties"] as? Bool == false
    }

    /// A value shaped as the schema says, every property filled with its first enumerant or a sample,
    /// as a newer server would send it with fields this client was built with.
    func sample(_ schema: [String: Any]) throws -> Any {
        if let reference = schema["$ref"] as? String {
            let name = String(reference.dropFirst("#/components/schemas/".count))
            return try sample(try self.schema(name))
        }
        if let choice = schema["x-extensible-enum"] as? [String] { return choice[0] }
        switch schema["type"] as? String {
        case "object":
            var object: [String: Any] = [:]
            for (name, property) in (schema["properties"] as? [String: Any]) ?? [:] {
                object[name] = try sample(property as? [String: Any] ?? [:])
            }
            return object
        case "array":
            return [try sample(schema["items"] as? [String: Any] ?? [:])]
        case "integer":
            return 900
        case "number":
            return 1.5
        case "boolean":
            return true
        case "string":
            return (schema["format"] as? String) == "date-time" ? "2026-11-28T09:00:00Z" : "sample"
        default:
            throw ContractMismatch.unsupportedSchema("\(schema)")
        }
    }

    enum ContractMismatch: Error {
        case operationNotFound(String)
        case schemaNotFound(String)
        case unsupportedSchema(String)
    }
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func encodedJSON<T: Encodable>(_ value: T) throws -> [String: Any] {
    try jsonObject(try JSONEncoder().encode(value))
}

/// Whether `keys` are what the schema lets a client send: nothing it did not name (the server
/// answers `api-param-unknown`), and everything it requires.
private func expectSendable(_ keys: [String], as schema: String, in contract: ContractDocument, sourceLocation: SourceLocation = #_sourceLocation) {
    let named = Set(((try? contract.properties(schema)) ?? [:]).keys)
    let required = (try? contract.required(schema)) ?? []
    #expect(required.isSubset(of: keys), "\(schema) requires \(required.sorted())", sourceLocation: sourceLocation)
    if (try? contract.acceptsOnlyItsProperties(schema)) == true {
        #expect(Set(keys).isSubset(of: named), "\(schema) does not take \(Set(keys).subtracting(named).sorted())", sourceLocation: sourceLocation)
    }
}

/// A server fixture: an answer from a newer server, with values this client was not built with.
private func fixture(_ name: String) throws -> Data {
    for directory in [nil, "server-newer", "Fixtures/server-newer"] as [String?] {
        if let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: directory) {
            return try Data(contentsOf: url)
        }
    }
    throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: name])
}

@Suite("The client against the server's contract")
struct ContractAlignmentTests {
    @Test("The contract is the server's OpenAPI 3.1 document, with every device operation")
    func document() throws {
        let contract = try ContractDocument.load()
        #expect(contract.openapi == "3.1.0")
        #expect(contract.version == "1.3")
        for (id, (method, path)) in ContractDocument.deviceOperations {
            #expect((try contract.operation(id))["operationId"] as? String == id, "\(id)")
            let item = try #require(((contract.root["paths"] as? [String: Any])?[path]) as? [String: Any], "\(path)")
            let operation = try #require(item[method.lowercased()] as? [String: Any], "\(method) \(path)")
            #expect(operation["operationId"] as? String == id)
        }
        // What the models are written from.
        for name in ["Meta", "Error", "Me", "Credential", "DeviceTokens", "DeviceSignIn", "Device", "DevicePage", "DeviceEnded", "AuthProvider"] {
            _ = try contract.schema(name)
        }
    }

    @Test("Requests carry exactly the fields the server names, and meet their rules")
    func requests() throws {
        let contract = try ContractDocument.load()
        let pkce = PKCECode.generate()

        let start = try encodedJSON(OAuthStartRequest(provider: "dt-acme", pkce: pkce, redirectUri: "lumenbox://oauth/callback", state: "state-1"))
        expectSendable(Array(start.keys), as: "OAuthStart", in: contract)
        #expect(start["codeChallenge"] as? String == pkce.challenge)
        let challenge = try contract.property("OAuthStart", "codeChallenge")
        #expect((start["codeChallenge"] as? String)?.range(of: try #require(challenge["pattern"] as? String), options: .regularExpression) != nil)
        let method = try contract.property("OAuthStart", "codeChallengeMethod")
        #expect((method["x-extensible-enum"] as? [String])?.contains(start["codeChallengeMethod"] as? String ?? "") == true)
        let exchange = try encodedJSON(OAuthExchangeRequest(code: "code_1", pkce: pkce, provider: "dt-acme", redirectUri: "lumenbox://oauth/callback", deviceName: "Dee's iPhone", stepUp: nil))
        expectSendable(Array(exchange.keys), as: "OAuthExchange", in: contract)
        let verifier = try contract.property("OAuthExchange", "codeVerifier")
        #expect((exchange["codeVerifier"] as? String)?.range(of: try #require(verifier["pattern"] as? String), options: .regularExpression) != nil)
        let platform = try contract.property("OAuthExchange", "platform")
        #expect((platform["x-extensible-enum"] as? [String])?.contains(exchange["platform"] as? String ?? "") == true)

        let stepUp = StepUpKeyRegistration(stepUpKeyId: "iphone-15.stepup", stepUpPublicKey: "BIr0FApacPCld66LolzHhxmqUF_EfHLhWM3FzK-WlQvIv")
        let withKey = try encodedJSON(OAuthExchangeRequest(code: "code_1", pkce: pkce, provider: "dt-acme", redirectUri: "lumenbox://oauth/callback", deviceName: "Dee's iPhone", stepUp: stepUp))
        expectSendable(Array(withKey.keys), as: "OAuthExchange", in: contract)
        let keyId = try contract.property("OAuthExchange", "stepUpKeyId")
        #expect((withKey["stepUpKeyId"] as? String)?.range(of: try #require(keyId["pattern"] as? String), options: .regularExpression) != nil)

        // A name longer than the server takes is cut to what it takes.
        let nameLimit = try #require(try contract.property("OAuthExchange", "deviceName")["maxLength"] as? Int)
        let longName = try encodedJSON(OAuthExchangeRequest(code: "code_1", pkce: pkce, provider: "dt-acme", redirectUri: "lumenbox://oauth/callback", deviceName: String(repeating: "n", count: nameLimit + 40), stepUp: nil))
        #expect((longName["deviceName"] as? String)?.count == nameLimit)

        let pair = try encodedJSON(DevicePairingRequest(code: "pair-code-1", deviceName: "Dee's iPad", stepUp: stepUp))
        expectSendable(Array(pair.keys), as: "DevicePairing", in: contract)
        #expect(pair["platform"] as? String == "ios")

        let refresh = try encodedJSON(TokenRefreshRequest(refreshToken: "lbxr_refresh_1"))
        expectSendable(Array(refresh.keys), as: "TokenRefresh", in: contract)
    }

    @Test("Answers the server sends are read whole, with every field it requires")
    func responses() throws {
        let contract = try ContractDocument.load()
        let signedIn: [String: Any] = [
            "status": "authenticated",
            "tokens": try contract.sample(try contract.schema("DeviceTokens")),
            "me": try contract.sample(try contract.schema("Me")),
        ]
        func readBack<T: Decodable & Encodable>(_ data: Data, as type: T.Type) throws -> [String: Any] {
            try encodedJSON(try JSONDecoder().decode(T.self, from: data))
        }
        let roundTrips: [(schema: String, json: Any, read: (Data) throws -> [String: Any])] = [
            ("DeviceTokens", try contract.sample(try contract.schema("DeviceTokens")), { try readBack($0, as: DeviceTokens.self) }),
            ("DeviceSignIn", signedIn, { try readBack($0, as: DeviceSignIn.self) }),
            ("Me", try contract.sample(try contract.schema("Me")), { try readBack($0, as: Me.self) }),
            ("Credential", try contract.sample(try contract.schema("Credential")), { try readBack($0, as: Credential.self) }),
            ("Device", try contract.sample(try contract.schema("Device")), { try readBack($0, as: Device.self) }),
            ("DevicePage", ["items": [try contract.sample(try contract.schema("Device"))], "nextCursor": "cursor-2"], { try readBack($0, as: DevicePage.self) }),
            ("DeviceEnded", try contract.sample(try contract.schema("DeviceEnded")), { try readBack($0, as: DeviceEnded.self) }),
            ("AuthProvider", try contract.sample(try contract.schema("AuthProvider")), { try readBack($0, as: AuthProvider.self) }),
            ("OAuthStarted", try contract.sample(try contract.schema("OAuthStarted")), { try readBack($0, as: OAuthStarted.self) }),
            ("Error", try contract.sample(try contract.schema("Error")), { try readBack($0, as: ApiErrorEnvelope.self) }),
        ]
        for (schema, json, read) in roundTrips {
            let readBack = try read(try JSONSerialization.data(withJSONObject: json))
            let required = try contract.required(schema)
            #expect(required.isSubset(of: Set(readBack.keys)), "\(schema) requires \(required.sorted())")
            #expect(Set(readBack.keys).isSubset(of: Set(try contract.properties(schema).keys)), "\(schema) was sent \(readBack.keys.sorted())")
        }

        let askedToJoin = try JSONDecoder().decode(DeviceSignIn.self, from: JSONSerialization.data(withJSONObject: ["status": "asked_to_join", "message": "With the Admins."]))
        #expect(askedToJoin.askedToJoin == "With the Admins.")
        #expect(askedToJoin.authenticated == nil)

        let providers = try JSONDecoder().decode(AuthProviderList.self, from: JSONSerialization.data(withJSONObject: ["items": [
            ["id": "dt", "type": "dingtalk", "displayName": "DingTalk"], ["id": "wecom", "type": "wecom", "displayName": "WeCom"],
        ]]))
        #expect(providers.items.map(\.type) == [.known(.dingtalk), .other("wecom")])
    }

    @Test("An answer from a newer server still reads, with its unknown values kept")
    func newerServer() throws {
        let me = try JSONDecoder().decode(Me.self, from: fixture("me"))
        #expect(me.id == "dee")
        #expect(me.role == .other("overseer"))
        #expect(me.credential?.kind == .other("robot"))
        #expect(me.credential?.scopes == ["work:read", "time:travel"])

        let meta = try JSONDecoder().decode(ServerMeta.self, from: fixture("meta"))
        #expect(meta.api == "1.7")
        #expect(meta.installation.mode == .other("federation"))
        #expect(meta.capabilities.contains("listGalaxies"))

        // A value this client was not built with is never a failure, and never one of the known ones.
        #expect(OrganisationDiscoveryError.notAnOrganisation(mode: meta.installation.mode.rawValue) == .notAnOrganisation(mode: "federation"))
        let ended = try JSONDecoder().decode(DeviceEnded.self, from: JSONSerialization.data(withJSONObject: ["id": "dev_9", "endedAt": "2026-11-28T10:00:00Z", "reason": "admin"]))
        #expect(ended.id == "dev_9")
    }

    @Test("Times are read to the second, and with a fraction")
    func times() throws {
        #expect(APITime.parse("2026-11-28T09:00:00Z") == Date(timeIntervalSince1970: 1_795_856_400))
        // Built two ways, the two instants may differ in their last bits; a millisecond is the test.
        let fraction = try #require(APITime.parse("2026-11-28T09:00:00.123Z"))
        #expect(abs(fraction.timeIntervalSince1970 - 1_795_856_400.123) < 0.001,
            "read as \(fraction.timeIntervalSince1970), wanted 1795856400.123")
        #expect(APITime.parse("2026-11-28T09:00:00Z")?.timeIntervalSince1970 == 1_795_856_400)
        #expect(APITime.parse("yesterday") == nil)
    }
}
