import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxSecurity

// The server's contract package as this repo keeps it (`Contracts/lumenbox-contract/`, the server's
// `clients/contract/` at the version `VendoredContract` pins; docs/110 §6.1), read as JSON, so that
// what the client sends and reads is checked against the server's own files and not against itself.
// When the package grows a resource without a model here, `everySchemaHasAModel` names it.

/// The package's OpenAPI document.
private struct ContractDocument {
    static let roles = ["openapi", "response", "forward-compat", "event", "error", "vectors"]

    let root: [String: Any]

    static func load() throws -> ContractDocument {
        let data = try ContractPackageFiles.data("openapi/v1.openapi.json")
        return try ContractDocument(root: #require(JSONSerialization.jsonObject(with: data) as? [String: Any]))
    }

    var openapi: String { root["openapi"] as? String ?? "" }
    /// The `/api/v1` revision the document describes.
    var version: String { (root["info"] as? [String: Any])?["version"] as? String ?? "" }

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

    /// Whether the server answers a field it did not name with `api-param-unknown` (a request body).
    func acceptsOnlyItsProperties(_ name: String) throws -> Bool {
        try schema(name)["additionalProperties"] as? Bool == false
    }

    /// Every operation of the document, with its method and path.
    var operations: [(id: String, method: String, path: String, operation: [String: Any])] {
        var out: [(String, String, String, [String: Any])] = []
        for (path, item) in (root["paths"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            for (method, operation) in item as? [String: Any] ?? [:] where ["get", "post", "put", "patch", "delete"].contains(method) {
                if let id = (operation as? [String: Any])?["operationId"] as? String {
                    out.append((id, method.uppercased(), path, operation as? [String: Any] ?? [:]))
                }
            }
        }
        return out
    }

    /// The schemas an operation's JSON request body, and its JSON answers, are.
    func jsonSchemas(of operation: [String: Any]) -> (requests: [String], responses: [String]) {
        func refs(_ schema: Any?) -> [String] {
            var out: [String] = []
            for (mediaType, media) in (schema as? [String: Any] ?? [:]) {
                guard mediaType == "application/json", let reference = (media as? [String: Any])?["schema"] as? [String: Any],
                    let target = reference["$ref"] as? String else { continue }
                out.append(String(target.dropFirst("#/components/schemas/".count)))
            }
            return out
        }
        let requests = refs((operation["requestBody"] as? [String: Any])?["content"])
        var responses: [String] = []
        for (_, response) in (operation["responses"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            responses += refs((response as? [String: Any])?["content"])
        }
        return (requests, responses)
    }

    enum ContractMismatch: Error {
        case schemaNotFound(String)
        case operationNotFound(String)
    }
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func encodedJSON<T: Encodable>(_ value: T) throws -> [String: Any] {
    try jsonObject(try JSONEncoder().encode(value))
}

/// A model that reads one schema of the document.
private struct ModelReader {
    let read: (Data) throws -> Any
    /// What the model writes back for what it read.
    let writtenBack: (Data) throws -> [String: Any]

    static func model<T: Codable>(_ type: T.Type) -> ModelReader {
        ModelReader(
            read: { try JSONDecoder().decode(T.self, from: $0) },
            writtenBack: { data in
                let value = try JSONDecoder().decode(T.self, from: data)
                return try jsonObject(try JSONEncoder().encode(value))
            }
        )
    }
}

/// What `json` has that `schema` does not name, and what it lacks that the schema requires, all the
/// way down. Only what the document uses is read: `$ref`, objects with `properties`, `required` and
/// `additionalProperties: false` (a request body), and arrays.
private func mismatches(_ json: Any, _ schema: [String: Any], in contract: ContractDocument, at path: String) -> [String] {
    var schema = schema
    if let reference = schema["$ref"] as? String {
        schema = (try? contract.schema(String(reference.dropFirst("#/components/schemas/".count)))) ?? [:]
    }
    if let properties = schema["properties"] as? [String: Any] {
        guard let object = json as? [String: Any] else { return ["\(path) is not an object"] }
        var out: [String] = []
        let required = Set((schema["required"] as? [String]) ?? [])
        for name in required where object[name] == nil {
            out.append("\(path).\(name) is required")
        }
        for (name, value) in object.sorted(by: { $0.key < $1.key }) {
            guard let property = properties[name] as? [String: Any] else {
                if schema["additionalProperties"] as? Bool == false { out.append("\(path).\(name) is not in the contract") }
                continue
            }
            out += mismatches(value, property, in: contract, at: "\(path).\(name)")
        }
        return out
    }
    if let items = schema["items"] as? [String: Any], let array = json as? [Any] {
        var out: [String] = []
        for (index, element) in array.enumerated() {
            out += mismatches(element, items, in: contract, at: "\(path)[\(index)]")
        }
        return out
    }
    return []
}

@Suite("The client against the vendored contract package")
struct ContractPackageTests {
    /// Every schema the document names, and the model that reads it. The server's name is on the
    /// left where the model's differs from it.
    private static var readers: [String: ModelReader] {
        [
        "Agent": .model(Agent.self), "AgentPage": .model(AgentPage.self),
        "ApprovalDecision": .model(ApprovalDecision.self),
        "AuthProvider": .model(AuthProvider.self), "AuthProviderList": .model(AuthProviderList.self),
        "Board": .model(Board.self), "BoardColumn": .model(BoardColumn.self), "CardAction": .model(CardAction.self),
        "ChangeRecord": .model(ChangeRecord.self), "Changes": .model(Changes.self),
        "Conversation": .model(Conversation.self), "ConversationEvent": .model(ConversationEvent.self),
        "ConversationPage": .model(ConversationPage.self), "Credential": .model(Credential.self),
        "DecisionAck": .model(DecisionAck.self), "Deliverable": .model(Deliverable.self), "DeliverableRef": .model(DeliverableRef.self),
        "DesktopClipboardRequest": .model(DesktopClipboardRequest.self), "DesktopClipboardResult": .model(DesktopClipboardResult.self),
        "DesktopTicket": .model(DesktopTicket.self), "DesktopTicketRequest": .model(DesktopTicketRequest.self),
        "Device": .model(Device.self), "DeviceEnded": .model(DeviceEnded.self), "DevicePage": .model(DevicePage.self),
        "DevicePairing": .model(DevicePairingRequest.self), "DevicePush": .model(DevicePush.self),
        "DevicePushRemoved": .model(DevicePushRemoved.self), "DevicePushRequest": .model(DevicePushRequest.self),
        "DeviceSignIn": .model(DeviceSignIn.self), "DeviceTokens": .model(DeviceTokens.self),
        "Error": .model(ApiErrorEnvelope.self), "InboxAnswer": .model(InboxAnswer.self), "InboxApproval": .model(InboxApproval.self),
        "InboxCloseProposal": .model(InboxCloseProposal.self), "InboxDraft": .model(InboxDraft.self), "InboxItem": .model(InboxItem.self),
        "InboxPage": .model(InboxPage.self), "InboxQuestion": .model(InboxQuestion.self), "InboxSecret": .model(InboxSecret.self),
        "Installation": .model(ServerInstallationDescriptor.self), "Me": .model(Me.self),
        "MessageSelection": .model(MessageExport.Selection.self), "MessageExport": .model(MessageExport.Page.self),
        "SidechatLink": .model(SidechatLink.self), "StartSidechat": .model(StartSidechat.self),
        "Message": .model(Message.self), "MessageCard": .model(MessageCard.self), "MessagePage": .model(MessagePage.self),
        "InboxReply": .model(InboxReply.self),
        "InboxReplyDecision": .model(InboxReplyDecision.self),
        "InboxReplyAck": .model(InboxReplyAck.self),
        "PushDiagnostics": .model(PushDiagnostics.self),
        "PushDispatch": .model(PushDispatch.self),
        "LedgerEvent": .model(LedgerEvent.self),
        "EventSource": .model(EventSource.self),
        "EventReply": .model(EventReply.self),
        "EventStep": .model(EventStep.self),
        "EventWork": .model(EventWork.self),
        "EventPage": .model(EventPage.self),
        "RoutineRun": .model(RoutineRun.self),
        "RoutineStall": .model(RoutineStall.self),
        "RoutineStallCard": .model(RoutineStallCard.self),
        "RoutineHold": .model(RoutineHold.self),
        "RoutineRunPage": .model(RoutineRunPage.self),
        "Fork": .model(Fork.self),
        "ForkHandover": .model(ForkHandover.self),
        "ForkStep": .model(ForkStep.self),
        "ForkList": .model(ForkList.self),
        "ForkCancel": .model(ForkCancel.self),
        "ForkCancelled": .model(ForkCancelled.self),
        "MessageAttachment": .model(MessageAttachment.self),
        "Attachment": .model(Attachment.self),
        "StartConversation": .model(StartConversation.self),
        "ForwardedContext": .model(ForwardedContext.self),
        "ForwardedRecord": .model(ForwardedRecord.self),
        "ConversationStarted": .model(ConversationStarted.self),
        "Template": .model(Template.self),
        "TemplateMember": .model(TemplateMember.self),
        "TemplatePage": .model(TemplatePage.self),
        "Skill": .model(Skill.self),
        "SkillPage": .model(SkillPage.self),
        "Routine": .model(Routine.self),
        "RoutinePage": .model(RoutinePage.self),
        "RoutineUpdate": .model(RoutineUpdate.self),
        "Box": .model(Box.self),
        "BoxHandOver": .model(BoxHandOver.self),
        "BoxList": .model(BoxList.self),
        "InboxReceipt": .model(InboxReceipt.self),
        "InboxReceiptBy": .model(InboxReceiptBy.self),
        "InboxReceiptFile": .model(InboxReceiptFile.self),
        "InboxReceiptApproval": .model(InboxReceiptApproval.self),
        "InboxReceiptPage": .model(InboxReceiptPage.self),
        "AgentUnreadIn": .model(AgentUnreadIn.self),
        "ConversationLatest": .model(ConversationLatest.self),
        "AgentPause": .model(AgentPause.self),
        "AgentPauseRequest": .model(AgentPauseRequest.self),
        "AgentResumeRequest": .model(AgentResumeRequest.self),
        "AgentPauseAck": .model(AgentPauseAck.self),
        "InboxAllowRequest": .model(InboxAllowRequest.self),
        "InboxAllowItem": .model(InboxAllowItem.self),
        "InboxAllowResult": .model(InboxAllowResult.self),
        "InboxAllowOutcome": .model(InboxAllowOutcome.self),
        "MessageQuestion": .model(MessageQuestion.self), "MessageSent": .model(MessageSent.self), "Meta": .model(ServerMeta.self),
        "Notification": .model(NotificationSummary.self), "NotificationWork": .model(NotificationWork.self),
        "OAuthExchange": .model(OAuthExchangeRequest.self), "OAuthStart": .model(OAuthStartRequest.self),
        "OAuthStarted": .model(OAuthStarted.self), "SendMessage": .model(SendMessage.self), "SendNow": .model(SendNow.self),
        "ServiceView": .model(ServiceView.self), "StepUpProof": .model(StepUpProof.self), "StreamMessage": .model(StreamMessage.self),
        "StreamStep": .model(StreamStep.self), "StreamText": .model(StreamText.self), "StreamTurn": .model(StreamTurn.self),
        "StreamTurnSnapshot": .model(StreamTurnSnapshot.self), "TokenRefresh": .model(TokenRefreshRequest.self),
        "TurnStop": .model(TurnStop.self), "Upload": .model(Upload.self), "Work": .model(Work.self),
        "WorkChange": .model(WorkChange.self), "WorkChangePage": .model(WorkChangePage.self), "WorkDecision": .model(WorkDecision.self),
        "WorkPage": .model(WorkPage.self)
        ]
    }

    /// What this client sends for each schema an operation takes as its JSON request body.
    private static var requests: [String: () throws -> [String: Any]] {
        [
        "AgentPauseRequest": { try encodedJSON(AgentPauseRequest(reason: "Pause")) },
        "AgentResumeRequest": { try encodedJSON(AgentResumeRequest()) },
        "ForkCancel": { try encodedJSON(ForkCancel(reason: "Stop")) },
        "MessageSelection": { try encodedJSON(MessageExport.Selection(messageIds: ["m_123"])) },
        "StartSidechat": { try encodedJSON(StartSidechat(sidePoint: "0123456789abcdef0123456789abcdef", text: "Hello")) },
        "StartConversation": { try encodedJSON(StartConversation(clientMessageId: "message_123", agentId: "agent_1", text: "Hello")) },
        "RoutineUpdate": { try encodedJSON(RoutineUpdate(enabled: true)) },
        "InboxReplyDecision": { try encodedJSON(InboxReplyDecision(action: "discard", recoveryToken: "example")) },
        "InboxAllowRequest": { try encodedJSON(InboxAllowRequest(items: [InboxAllowItem(id: "item_1", fingerprint: "fp_1")])) },
        "OAuthStart": { try encodedJSON(OAuthStartRequest(provider: "ding", codeChallenge: String(repeating: "a", count: 43), codeChallengeMethod: "S256", redirectUri: "lumenbox://oauth/callback", state: nil)) },
        "OAuthExchange": { try encodedJSON(OAuthExchangeRequest(code: "c_1", codeVerifier: String(repeating: "v", count: 43), provider: "ding", redirectUri: "lumenbox://oauth/callback", deviceName: "Dee's iPhone", stepUp: StepUpKeyRegistration(stepUpKeyId: "iphone-15.stepup", stepUpPublicKey: "BIr0FApacPCld66LolzHhxmqUF_EfHLhWM3FzK-WlQvIv"))) },
        "DevicePairing": { try encodedJSON(DevicePairingRequest(code: "pair-code-1", deviceName: "Dee's iPad", stepUp: nil)) },
        "TokenRefresh": { try encodedJSON(TokenRefreshRequest(refreshToken: "lbxr_refresh_1")) },
        "DevicePushRequest": { try encodedJSON(DevicePushRequest(pushToken: "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]", connId: "org.example")) },
        "ApprovalDecision": { try encodedJSON(ApprovalDecision(decision: .allow, scope: .once, stepUp: StepUpProof(keyId: "iphone-15.stepup", signature: "MEUCIQCdkptDdprlV5P4b_GnhP6X4Cbs6gcNJCFgvJ_hDUZW2gIgQerwgIE8M2f_fl_o87fNZ95HZNyWKjjVKIh1Rgl3kSY"))) },
        "InboxAnswer": { try encodedJSON(InboxAnswer(action: .edit, body: "2.3.1 is out instead", stepUp: StepUpProof(keyId: "iphone-15.stepup", signature: "MEUCIQCdkptDdprlV5P4b_GnhP6X4Cbs6gcNJCFgvJ_hDUZW2gIgQerwgIE8M2f_fl_o87fNZ95HZNyWKjjVKIh1Rgl3kSY"))) },
        "WorkDecision": { try encodedJSON(WorkDecision(decision: .known(.putOff), until: "2026-12-01T09:00:00Z", note: "After the launch")) },
        "SendMessage": { try encodedJSON(SendMessage(clientMessageId: "0b8f3c1e-5f6f-4b1f-9a1e-6f4f1c2d3e4a", text: "Ship it", attachmentIds: ["up_1"])) },
        "CardAction": { try encodedJSON(CardAction(clientMessageId: "0b8f3c1e-5f6f-4b1f-9a1e-6f4f1c2d3e4b", surfaceId: "s_1", action: "approve", contextJson: #"{"id":"t1"}"#)) },
        "DesktopTicketRequest": { try encodedJSON(DesktopTicketRequest(mode: .known(.view))) },
        "DesktopClipboardRequest": { try encodedJSON(DesktopClipboardRequest(text: "Ship it", paste: true)) }
        ]
    }

    @Test("The package is the one the client pins, whole, with every file as its manifest lists it")
    func pinnedPackage() throws {
        let manifest = try ContractPackageFiles.loadManifest()
        #expect(manifest.name == VendoredContract.packageName)
        #expect(manifest.version == VendoredContract.packageVersion)
        #expect(manifest.api == VendoredContract.api)

        let contract = try ContractDocument.load()
        #expect(contract.openapi == "3.1.0")
        #expect(contract.version == manifest.api)
        #expect(manifest.files.contains { $0.path == "openapi/v1.openapi.json" && $0.role == "openapi" })

        // Every file is as its digest says it is, and nothing is in the package that the manifest
        // does not list: the pin names a package nobody edited on the way in.
        var listed: Set<String> = ["manifest.json"]
        for file in manifest.files {
            listed.insert(file.path)
            #expect(ContractDocument.roles.contains(file.role), "\(file.path) has role \(file.role)")
            let data = try ContractPackageFiles.data(file.path)
            #expect(data.count == file.bytes, "\(file.path) is \(data.count) bytes")
            #expect(ContractPackageFiles.sha256Hex(data) == file.sha256, "\(file.path) does not match its digest")
        }
        let present = FileManager.default.enumerator(at: ContractPackageFiles.root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.hasDirectoryPath == false }
            .map { String($0.path.dropFirst(ContractPackageFiles.root.path.count + 1)) } ?? []
        #expect(Set(present) == listed, "in the package but not in its manifest: \(Set(present).subtracting(listed).sorted())")

        // An example names the schema that describes it; an answer names the operation it is an
        // answer of, and an error names its code.
        let errorCodes = try #require(try contract.property("Error", "code")["x-extensible-enum"] as? [String])
        for file in manifest.files where ["response", "forward-compat", "event", "error"].contains(file.role) {
            let schema = try #require(file.schema, "\(file.path)")
            #expect(contract.schemaNames.contains(schema), "\(file.path) names schema \(schema)")
            if let operationId = file.operationId {
                #expect(contract.operations.contains { $0.id == operationId }, "\(file.path) names \(operationId)")
            } else {
                // Only an error shows no operation: the one a newer server may add, or a code of its own.
                #expect(file.role == "error" || (file.role == "forward-compat" && schema == "Error"), "\(file.path) names no operation")
            }
            if let code = file.code {
                #expect(errorCodes.contains(code), "\(file.path) shows \(code), which the document does not list")
            } else {
                #expect(file.role != "error", "\(file.path) names no code")
            }
        }
        let shown = Set(manifest.files.compactMap { $0.role == "error" ? $0.code : nil })
        #expect(shown.count == 48, "the package's error examples: \(shown.count)")
    }

    @Test("Every schema, every request body and every answer of the document has a model")
    func everySchemaHasAModel() throws {
        let contract = try ContractDocument.load()
        #expect(Set(contract.schemaNames) == Set(Self.readers.keys), "without a model: \(Set(contract.schemaNames).subtracting(Self.readers.keys).sorted())")

        var requestSchemas: Set<String> = []
        var answerSchemas: Set<String> = []
        #expect(contract.operations.count == 64)
        for operation in contract.operations {
            let schemas = contract.jsonSchemas(of: operation.operation)
            requestSchemas.formUnion(schemas.requests)
            answerSchemas.formUnion(schemas.responses)
        }
        #expect(requestSchemas == Set(Self.requests.keys), "request bodies without a sender: \(requestSchemas.subtracting(Self.requests.keys).sorted())")
        #expect(answerSchemas.isSubset(of: Self.readers.keys), "answers without a reader: \(answerSchemas.subtracting(Self.readers.keys).sorted())")
        // A request body takes nothing the document does not name, and nothing else is closed.
        #expect(Set(contract.schemaNames.filter { (try? contract.acceptsOnlyItsProperties($0)) == true }) == requestSchemas)
    }

    @Test("Every example in the package reads with the client's models, and what they write back is the contract's shape")
    func everyExampleReads() throws {
        let contract = try ContractDocument.load()
        let manifest = try ContractPackageFiles.loadManifest()
        var count = 0
        for file in manifest.files where ["response", "forward-compat", "event", "error"].contains(file.role) {
            count += 1
            let schemaName = try #require(file.schema, "\(file.path)")
            let reader = try #require(Self.readers[schemaName], "\(file.path): no model reads \(schemaName)")
            let data = try ContractPackageFiles.data(file.path)
            let schema = try contract.schema(schemaName)

            // As the server sent it. A forward-compat example carries fields and values this version
            // of the document does not have, by design; every other one is exactly the schema.
            let original = try jsonObject(data)
            if file.role != "forward-compat" {
                #expect(mismatches(original, schema, in: contract, at: schemaName).isEmpty, "\(file.path)")
            }
            // What the model keeps is still the contract's shape, all the way down.
            _ = try reader.read(data)
            let kept = try reader.writtenBack(data)
            #expect(mismatches(kept, schema, in: contract, at: schemaName).isEmpty, "\(file.path)")
        }
        // 60 answers, 48 errors, 5 stream events and 66 as a newer server sends them.
        var byRole: [String: Int] = [:]
        for file in manifest.files { byRole[file.role, default: 0] += 1 }
        #expect(byRole == ["openapi": 1, "response": 60, "error": 48, "event": 5, "forward-compat": 66, "vectors": 5])
        #expect(count == 179, "the package grew or shrank: \(count) examples")
    }

    @Test("Older conversations carry no read state, while a new conversation keeps its own unread count")
    func conversationRevisions() throws {
        let old = Data(#"{"id":"c1","agentId":"a1","agentName":"Writer","kind":"main","title":"Writer","running":false,"canWrite":true}"#.utf8)
        let legacy = try JSONDecoder().decode(Conversation.self, from: old)
        #expect(legacy.hasUnread == nil && legacy.unreadCount == nil && legacy.latest == nil)
        let data = try ContractPackageFiles.data("examples/responses/startConversation.json")
        let started = try JSONDecoder().decode(ConversationStarted.self, from: data)
        #expect(started.conversation.hasUnread == true)
        #expect(started.conversation.unreadCount == 9)
        #expect(started.conversation.latest?.kind == "agent")
        let cached = try JSONEncoder().encode(started)
        #expect(try JSONDecoder().decode(ConversationStarted.self, from: cached) == started)
    }

    @Test("An answer from a newer server still reads, with its unknown values kept as they came")
    func unknownValuesAreKept() throws {
        func newer<T: Codable>(_ type: T.Type, _ path: String) throws -> T {
            try JSONDecoder().decode(T.self, from: ContractPackageFiles.data("examples/forward-compat/\(path).json"))
        }

        let me = try newer(Me.self, "getMe")
        #expect(me.id == "dee")
        #expect(me.role == .other("added-later"))
        #expect(me.credential.kind == .other("added-later"))
        #expect(me.credential.scopes.allSatisfy { $0 == "added-later" })

        let signIn = try newer(DeviceSignIn.self, "exchangeOAuthCode")
        #expect(signIn.status == .other("added-later"))
        #expect(signIn.authenticated == nil)
        #expect(signIn.askedToJoin == nil)
        let tokens = try newer(DeviceTokens.self, "refreshDeviceToken")
        #expect(tokens.tokenType == "added-later")
        #expect(tokens.accessToken.hasPrefix("lbxd_"))

        let meta = try newer(ServerMeta.self, "getMeta")
        #expect(meta.api == "1.33")
        // The build names the server that answered; a field of it this client does not know is dropped.
        #expect(meta.build == ServerBuild(version: "0.5.24", commit: "0f7c3029"))
        #expect(meta.installation.mode == .other("added-later"))
        #expect(meta.capabilities.contains("listInbox"))
        // A value this client was not built with is never a failure, and never one of the known ones.
        #expect(OrganisationDiscoveryError.notAnOrganisation(mode: meta.installation.mode.rawValue) == .notAnOrganisation(mode: "added-later"))

        let device = try newer(DevicePage.self, "listDevices").items[0]
        #expect(device.platform == "added-later")
        #expect(device.signInMethod == .other("added-later"))
        #expect(device.push == false)
        #expect(try newer(AuthProviderList.self, "listAuthProviders").items[0].type == .other("added-later"))
        #expect(try newer(AgentPage.self, "listAgents").items[0].status == .other("added-later"))
        #expect(try newer(ConversationPage.self, "listConversations").items[0].kind == .other("added-later"))
        #expect(try newer(MessagePage.self, "listMessages").items.allSatisfy { $0.kind == .other("added-later") })

        // Numbers past what a double keeps exactly: a position in the change ledger, a file's size.
        let beyond: Int64 = 9_007_199_254_740_001
        let changes = try newer(Changes.self, "getChanges")
        #expect(changes.durableSeq == beyond)
        #expect(changes.items.first?.seq == beyond)
        #expect(changes.items.first?.type == .other("added-later"))
        #expect(changes.items.first?.op == .other("added-later"))
        let board = try newer(Board.self, "getBoard")
        #expect(board.columns.first?.id == .other("added-later"))
        #expect(board.columns.first?.cards.first?.state == .other("added-later"))
        #expect(board.columns.first?.cards.first?.deliverables?.first?.sizeBytes == beyond)
        let work = try newer(Work.self, "getWork")
        #expect(work.state == .other("added-later"))
        #expect(work.waitKind == .other("added-later"))
        #expect(try newer(Upload.self, "uploadFile").sizeBytes == beyond)
        #expect(try newer(WorkChangePage.self, "listWorkHistory").items.allSatisfy { $0.byKind == .other("added-later") })

        let inbox = try newer(InboxPage.self, "listInbox").items
        #expect(inbox.count == 5)
        #expect(inbox.allSatisfy { $0.kind == .other("added-later") })
        #expect(inbox.allSatisfy { $0.actions.allSatisfy { $0 == .other("added-later") } })
        #expect(inbox[0].draft?.kind == .other("added-later"))
        #expect(inbox[1].approval?.tier == .other("added-later"))
        #expect(inbox[1].approval?.scopes.allSatisfy { $0 == .other("added-later") } == true)
        // Nothing may be done here that this client knows how to do: it opens on the page.
        #expect(inbox.allSatisfy { !$0.allows(.approve) && !$0.allows(.allow) })

        let error = try newer(ApiErrorEnvelope.self, "error")
        #expect(error.code == "added-later")
        #expect(error.isAccessRemoved == false)
        #expect(try newer(DecisionAck.self, "decideWork").outcome == .other("added-later"))
        #expect(try newer(DevicePush.self, "setDevicePush").level == .other("added-later"))
        #expect(try newer(DesktopTicket.self, "issueDesktopTicket").mode == .other("added-later"))
        #expect(try newer(NotificationSummary.self, "getNotification").kind == .other("added-later"))
        let turn = try newer(ConversationEvent.self, "streamConversation.turn")
        #expect(turn.kind == .other("added-later"))
        #expect(turn.turn?.state == .other("added-later"))
        #expect(try newer(ConversationEvent.self, "streamConversation.text").kind == .other("added-later"))
        // A snapshot from a newer server: no turn to name reads as idle, never as a failure.
        let snapshot = try newer(ConversationEvent.self, "streamConversation.turn_snapshot")
        #expect(snapshot.kind == .other("added-later"))
        #expect(snapshot.turnSnapshot == StreamTurnSnapshot())
        #expect(snapshot.turnSnapshot?.isRunning == false)
        let sentNow = try newer(SendNow.self, "sendNow")
        #expect(sentNow.messageId.hasPrefix("VFFd"))
        #expect(sentNow.conversationId.hasPrefix("c_"))
        let pasted = try newer(DesktopClipboardResult.self, "desktopClipboard")
        #expect(pasted.text == "Text from the phone")
        #expect(pasted.pasted == true)
    }

    @Test("The server's own answers mean what the client reads in them")
    func answersReadWhole() throws {
        func answer<T: Codable>(_ type: T.Type, _ operation: String) throws -> T {
            try JSONDecoder().decode(T.self, from: ContractPackageFiles.data("examples/responses/\(operation).json"))
        }

        let inbox = try answer(InboxPage.self, "listInbox").items
        #expect(inbox.map(\.kind.rawValue) == ["outbox", "approval", "approval", "question", "undeliverable"])
        #expect(inbox.map(\.id) == ["outbox:dr-1", "approval:ap-reach", "approval:ap-self", "question:l2SPu4ijcj", "undeliverable:reply:fixture-reply"])
        #expect(inbox.allSatisfy { $0.decision })
        let draft = inbox[0]
        #expect(draft.allows(.approve) && draft.allows(.edit) && draft.allows(.reject) && !draft.allows(.allow))
        #expect(draft.stepUpRequired)
        #expect(draft.draft == InboxDraft(kind: .known(.message), target: "the newsletter list", body: "The December issue is out.", why: "The issue is ready"))
        // The approval's own id is what `POST /approvals/{id}` takes; the item's is for `/inbox/{id}/answer`.
        #expect(inbox[1].approval?.id == "ap-reach")
        #expect(inbox[1].approval?.tier == .known(.reach))
        #expect(inbox[1].approval?.scopes == [.known(.once), .known(.session)])
        #expect(inbox[2].stepUpRequired == false)
        #expect(inbox[3].allows(.answer) && inbox[3].question?.conversation == "main" && inbox[3].deadline == "2026-11-28T11:00:00Z")
        #expect(inbox[4].actions.map(\.rawValue) == ["read-reply", "resend-reply", "discard-reply", "open-on-page"])

        let board = try answer(Board.self, "getBoard")
        #expect(board.columns.map(\.id.rawValue) == ["open", "doing", "blocked", "review", "done", "dropped"])
        #expect(board.columns.map(\.total) == [3, 0, 1, 0, 0, 0])
        #expect(board.columns.map(\.cards.count) == board.columns.map(\.total))
        #expect(board.columns[0].cards[0].waitKind == .known(.question))
        #expect(board.columns[0].cards[0].deliverables?.map(\.id) == ["dl_dDEKZDE"])
        #expect(board.columns[0].cards[0].conversationId?.isEmpty == false)

        let changes = try answer(Changes.self, "getChanges")
        #expect(changes.durableSeq == 15)
        #expect(changes.items.map(\.seq) == [3, 5, 6, 7, 8, 10, 12, 13, 14, 15])
        #expect(changes.items.map(\.type.rawValue) == ["agent", "inbox", "inbox", "inbox", "inbox", "receipt", "agent", "message", "message", "conversation"])
        #expect(changes.items.map(\.id) == ["00000000-0000-4000-8000-000000000033", "question:ITIAVZYpWK", "outbox:dr-1", "approval:ap-reach", "approval:ap-self", "rc_LyjhYOOXlzzRmFgkVL3SfP", "00000000-0000-4000-8000-00000000003b", "m_dxFvgV3S3KuPmTIOIjdIja", "m_XNzM-r3hsd_MyBkOaNmm5R", "c_1e3sF6ZjtA62vMySYLY04WNB0bxLcibBQP1ZxEOxWlfSbody9DjS40K"])
        #expect(changes.reset == false && changes.hasMore == false)

        let notification = try answer(NotificationSummary.self, "getNotification")
        #expect(notification.seq == 6)
        #expect(notification.itemId == "outbox:dr-1")
        #expect(notification.kind == .known(.outbox))
        #expect(notification.title == inbox[0].title && notification.body == inbox[0].draft?.body)
        #expect(notification.work == nil)

        let ticket = try answer(DesktopTicket.self, "issueDesktopTicket")
        #expect(ticket.mode == .known(.view))
        #expect(ticket.path.hasSuffix(ticket.ticket))
        #expect(ticket.relayPath.hasSuffix(ticket.ticket))
        #expect(ticket.expiresInSeconds == 60)
        #expect(try answer(DevicePush.self, "setDevicePush").level == .known(.needsYouAndCompletions))
        #expect(try answer(DecisionAck.self, "decideWork").outcome == .known(.keptOpen))
        #expect(try answer(TurnStop.self, "stopTurn").stopped)
        #expect(try answer(Upload.self, "uploadFile").kind == .known(.image))
        #expect(try answer(Deliverable.self, "getDeliverable").sha256.count == 64)
        #expect(try answer(ServerMeta.self, "getMeta").api == "1.33")
        #expect(try answer(ServerMeta.self, "getMeta").build?.commit == "0f7c3029")
        // What the server may be asked of, as it names it: the two operations contract 1.11 added.
        #expect(try answer(ServerMeta.self, "getMeta").capabilities.contains("sendNow"))
        #expect(try answer(ServerMeta.self, "getMeta").capabilities.contains("desktopClipboard"))
        let sendNow = try answer(SendNow.self, "sendNow")
        let listed = try answer(ConversationPage.self, "listConversations").items[0]
        #expect(sendNow.conversationId == listed.id, "the conversation the message is queued in")
        let clipboard = try answer(DesktopClipboardResult.self, "desktopClipboard")
        #expect(clipboard.text == "Text from the phone" && clipboard.pasted == true)
        #expect(try answer(Me.self, "getMe").credential.kind == .known(.personal))
        let messages = try answer(MessagePage.self, "listMessages").items
        #expect(messages.map(\.kind.rawValue) == ["steps", "agent", "person", "agent"])
    }

    @Test("The stream events of the package are read by their kind, with what each one carries")
    func streamEventsRead() throws {
        func event(_ kind: String) throws -> ConversationEvent {
            try JSONDecoder().decode(ConversationEvent.self, from: ContractPackageFiles.data("examples/events/streamConversation.\(kind).json"))
        }
        let text = try event("text")
        #expect(text.kind == .known(.text))
        #expect(text.text?.delta == "Done.")
        #expect(text.message == nil)
        let turn = try event("turn")
        #expect(turn.kind == .known(.turn))
        #expect(turn.turn?.state == .known(.started))
        let sent = try event("sent")
        #expect(sent.kind == .known(.sent))
        #expect(sent.sent?.id.isEmpty == false)
        #expect(sent.message == nil)
        let message = try event("message")
        #expect(message.kind == .known(.message))
        #expect(message.message?.id == "m_OKZ8XouMEAnThSZankBOgJ")
        // The stream's first event: no turn is running, and nothing else is on it.
        let snapshot = try event("turn_snapshot")
        #expect(snapshot.kind == .known(.turnSnapshot))
        #expect(snapshot.turnSnapshot?.activeTurnId == nil)
        #expect(snapshot.text == nil && snapshot.turn == nil && snapshot.step == nil)
        // An event names its turn beside what it carries, and one that names none still reads.
        #expect(text.text?.turnId != nil && text.text?.turnId == turn.turn?.turnId)
        let withoutTurn = try JSONDecoder().decode(ConversationEvent.self, from: Data(#"{"kind":"text","text":{"delta":"Done."}}"#.utf8))
        #expect(withoutTurn.text?.turnId == nil && withoutTurn.text?.delta == "Done.")
    }

    @Test("Requests carry exactly the fields the server names, and meet their rules")
    func requestsMeetTheContract() throws {
        let contract = try ContractDocument.load()
        let pkce = PKCECode.generate()

        /// Whether `keys` are what the schema lets a client send: nothing it did not name (the server
        /// answers `api-param-unknown`), and everything it requires.
        func expectSendable(_ keys: [String], as schema: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let named = Set(((try? contract.properties(schema)) ?? [:]).keys)
            let required = (try? contract.required(schema)) ?? []
            #expect(required.isSubset(of: keys), "\(schema) requires \(required.sorted())", sourceLocation: sourceLocation)
            #expect(Set(keys).isSubset(of: named), "\(schema) does not take \(Set(keys).subtracting(named).sorted())", sourceLocation: sourceLocation)
        }
        func matches(_ value: String, _ pattern: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(value.range(of: pattern, options: .regularExpression) != nil, "\(value) does not match \(pattern)", sourceLocation: sourceLocation)
        }
        func pattern(_ schema: String, _ property: String) throws -> String {
            try #require(try contract.property(schema, property)["pattern"] as? String)
        }
        func takes(_ value: String, _ schema: String, _ property: String) throws {
            let choices = try #require(try contract.property(schema, property)["x-extensible-enum"] as? [String])
            #expect(choices.contains(value), "\(schema).\(property) does not take \(value)")
        }

        // Every request body, as the client sends one.
        for (schema, make) in Self.requests {
            let body = try make()
            expectSendable(Array(body.keys), as: schema)
            #expect(mismatches(body, try contract.schema(schema), in: contract, at: schema).isEmpty, "\(schema)")
        }

        let start = try encodedJSON(OAuthStartRequest(provider: "dt-acme", pkce: pkce, redirectUri: "lumenbox://oauth/callback", state: "state-1"))
        expectSendable(Array(start.keys), as: "OAuthStart")
        #expect(start["codeChallenge"] as? String == pkce.challenge)
        try matches(pkce.challenge, pattern("OAuthStart", "codeChallenge"))
        try takes(start["codeChallengeMethod"] as? String ?? "", "OAuthStart", "codeChallengeMethod")

        let exchange = try encodedJSON(OAuthExchangeRequest(code: "code_1", pkce: pkce, provider: "dt-acme", redirectUri: "lumenbox://oauth/callback", deviceName: "Dee's iPhone", stepUp: nil))
        expectSendable(Array(exchange.keys), as: "OAuthExchange")
        try matches(pkce.verifier, pattern("OAuthExchange", "codeVerifier"))
        try takes(exchange["platform"] as? String ?? "", "OAuthExchange", "platform")

        let key = StepUpKeyRegistration(stepUpKeyId: "iphone-15.stepup", stepUpPublicKey: "BIr0FApacPCld66LolzHhxmqUF_EfHLhWM3FzK-WlQvIv")
        let withKey = try encodedJSON(OAuthExchangeRequest(code: "code_1", pkce: pkce, provider: "dt-acme", redirectUri: "lumenbox://oauth/callback", deviceName: "Dee's iPhone", stepUp: key))
        expectSendable(Array(withKey.keys), as: "OAuthExchange")
        try matches(withKey["stepUpKeyId"] as? String ?? "", pattern("OAuthExchange", "stepUpKeyId"))
        try matches(withKey["stepUpPublicKey"] as? String ?? "", pattern("OAuthExchange", "stepUpPublicKey"))
        // A key as the signer registers it: the id the signer gives, and its public key as SPKI.
        let registered = try StepUpKeyRegistration(signer: BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup")))
        #expect(registered.stepUpKeyId == "iphone-15.stepup")
        #expect(registered.stepUpPublicKey.range(of: try pattern("OAuthExchange", "stepUpPublicKey"), options: .regularExpression) != nil)

        // A name longer than the server takes is cut to what it takes, on both ways in.
        for schema in ["OAuthExchange", "DevicePairing"] {
            let limit = try #require(try contract.property(schema, "deviceName")["maxLength"] as? Int)
            #expect(limit == OAuthExchangeRequest.deviceNameLimit)
        }
        let longName = String(repeating: "n", count: 200)
        let cut = try encodedJSON(OAuthExchangeRequest(code: "c", codeVerifier: pkce.verifier, provider: "dt-acme", redirectUri: "lumenbox://oauth/callback", deviceName: longName, stepUp: nil))
        #expect((cut["deviceName"] as? String)?.count == OAuthExchangeRequest.deviceNameLimit)
        let pair = try encodedJSON(DevicePairingRequest(code: "pair-code-1", deviceName: longName, stepUp: key))
        expectSendable(Array(pair.keys), as: "DevicePairing")
        #expect(pair["platform"] as? String == "ios")
        #expect((pair["deviceName"] as? String)?.count == OAuthExchangeRequest.deviceNameLimit)

        let refresh = try encodedJSON(TokenRefreshRequest(refreshToken: "lbxr_refresh_1"))
        expectSendable(Array(refresh.keys), as: "TokenRefresh")

        // A refusal carries no proof and no scope; an allowance carries both.
        let denial = try encodedJSON(ApprovalDecision(decision: .deny, reason: "Not today"))
        expectSendable(Array(denial.keys), as: "ApprovalDecision")
        #expect(Set(denial.keys) == ["decision", "reason"])
        let allowance = try Self.requests["ApprovalDecision"]!()
        #expect(allowance["decision"] as? String == "allow")
        #expect(allowance["scope"] as? String == "once")
        let proof = try #require(allowance["stepUp"] as? [String: Any])
        #expect(Set(proof.keys) == ["keyId", "signature"])

        // An answer's optional words go only with the action they belong to.
        let answer = try encodedJSON(InboxAnswer(action: .answer, text: "yes"))
        expectSendable(Array(answer.keys), as: "InboxAnswer")
        #expect(Set(answer.keys) == ["action", "text"])
        for action in InboxAction.allCases {
            #expect(try #require(try contract.property("InboxAnswer", "action")["x-extensible-enum"] as? [String]).contains(action.rawValue), "\(action.rawValue)")
        }

        let message = try encodedJSON(SendMessage(clientMessageId: "0b8f3c1e-5f6f-4b1f-9a1e-6f4f1c2d3e4a", text: "Ship it"))
        expectSendable(Array(message.keys), as: "SendMessage")
        try matches(message["clientMessageId"] as? String ?? "", pattern("SendMessage", "clientMessageId"))
        let action = try encodedJSON(CardAction(clientMessageId: "0b8f3c1e-5f6f-4b1f-9a1e-6f4f1c2d3e4b", surfaceId: "s_1", action: "approve"))
        expectSendable(Array(action.keys), as: "CardAction")

        let push = try Self.requests["DevicePushRequest"]!()
        try matches(push["pushToken"] as? String ?? "", pattern("DevicePushRequest", "pushToken"))
        try matches(push["connId"] as? String ?? "", pattern("DevicePushRequest", "connId"))
        let quiet = try encodedJSON(DevicePushRequest(pushToken: "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]", connId: "org.example", level: .known(.needsYou), quietFrom: "22:00", quietUntil: "07:00", timeZone: "Asia/Shanghai"))
        expectSendable(Array(quiet.keys), as: "DevicePushRequest")
        try matches(quiet["quietFrom"] as? String ?? "", pattern("DevicePushRequest", "quietFrom"))
        try matches(quiet["quietUntil"] as? String ?? "", pattern("DevicePushRequest", "quietUntil"))

        let putOff = try Self.requests["WorkDecision"]!()
        expectSendable(Array(putOff.keys), as: "WorkDecision")
        #expect(Set(putOff.keys) == ["decision", "until", "note"])
        let stop = try encodedJSON(WorkDecision(decision: .known(.stop)))
        #expect(Set(stop.keys) == ["decision"])
        // Nothing asked for is an empty body: `view` is the only mode, and the default.
        #expect(try encodedJSON(DesktopTicketRequest()).isEmpty)
        // To read the desktop's clipboard is to send nothing; to clear it is to send an empty string,
        // which is not the same request (`DesktopClipboardRequest`).
        #expect(try encodedJSON(DesktopClipboardRequest()).isEmpty)
        let cleared = try encodedJSON(DesktopClipboardRequest(text: ""))
        #expect(Set(cleared.keys) == ["text"])
        let written = try Self.requests["DesktopClipboardRequest"]!()
        expectSendable(Array(written.keys), as: "DesktopClipboardRequest")
        #expect(written["text"] as? String == "Ship it" && written["paste"] as? Bool == true)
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
