# lumenbox-ios

Native iOS client (Swift 6 / SwiftUI) for **LumenBox** (`fakechris/lumenbox`, `docs/106` & `docs/110`).

Supports both **Personal mode** (one paired Mac over direct LAN/tailnet or untrusted E2EE relay using `Noise_NK` + `Noise_IK`) and **Organisation mode** (any number of enterprise servers using DingTalk / Feishu OAuth + PKCE, rotating hardware-held device tokens, and automatic remote wipe) inside a single multi-installation app.

## Architecture

| Module | Responsibility |
|---|---|
| `LumenBoxContract` | The `/api/v1` models, written field for field from the server's contract package (`Contracts/lumenbox-contract/`, pinned at `VendoredContract`: device credentials, agents, work and the board, the change ledger, conversations and their stream events, files, desktop tickets, the inbox, wakes), and forward-compatible `OpenEnum<T>` / `.other(rawTag)` decoders for every enumeration the server marks extensible (`docs/106 §4.1`, `docs/110 §1`). |
| `LumenBoxRelay` | Zero-dependency `CryptoKit` implementation of `Noise_NK_25519_ChaChaPoly_SHA256` (QR `#fragment` pairing), `Noise_IK_25519_ChaChaPoly_SHA256` (mutual session reconnect), X25519 low-order point rejection, and authenticated `65,509`-byte chunk framing, both handshakes and their transport records held to the official Cacophony vectors (`docs/110 §3.2`). On top of it the session layer: `WebSocketRelayConnector` (`URLSessionWebSocketTask` pairing and `Noise_IK` reconnect over concurrently probed direct / relay candidates), `RelayMux` (actor mirroring `src/mobile-relay/mux.ts`: credit-based flow control, authenticated `stream_end`, truncation on unauthenticated EOF), and `NWBrowsingLanDiscovery` for `_lumenbox._tcp` (`docs/110 §3.1`–`§3.3`). |
| `LumenBoxTransport` | Abstract `APITransport` interface with `DirectHTTPSTransport` (`Idempotency-Key`, cross-process App Group refresh lock, `401 access-removed` remote wipe), `EncryptedRelayTransport` (direct-first candidate probing with relay fallback), and `RelayMuxTransport` (the same `/api/v1` calls over a live multiplexed session); and the server's `text/event-stream` (`StreamingTransport`, a `ServerEventStream` over `URLSession` or over a relay wire's bytes, `ServerSentEvents` parsing it a line at a time — `docs/110 §2`). |
| `LumenBoxStorage` | Multi-installation isolation (`<= 1` personal Mac + `N` organisation connections), isolated Keychain namespaces & 256-bit database keys, the list of installations written down so the next launch finds them, top-level `Needs you` badge projection, and cold-launch reinstall Keychain wipe (`docs/110 §3.4`, `§4.5`). Per-connection offline cache `ConnectionOfflineStore`: system `SQLite3` rows sealed with `ChaChaPoly` under the connection's own key, `durableSeq` watermark, idempotent offline send queue, and `wipeConnection` closing the handle before removing the database with its `-wal` / `-shm` sidecars (`docs/110 §2`). |
| `LumenBoxPush` | `LumenPushToken[...]` capability wrapper validation and `UNNotificationServiceExtension` Wake-Only pull pipeline (`{ connId, seq }` -> authoritative fetch + lock-screen redaction + offline fallback, `docs/110 §5`); a banner that was fetched carries the badge's share of the installation the push named (`NeedsYouBadgeShare`; the app counts every installation while it is open, `INV-2697`). |
| `LumenBoxSecurity` | Biometric step-up signing for high-risk approvals: `BiometricStepUpSigner` over a Secure Enclave P-256 key bound to `.biometryCurrentSet` (Keychain-protected fallback, rotation after a biometry change), the server's own signed text (`lumenbox-step-up/1\n<deviceId>\n<item id>\n<decision>\n<detail>`, `src/web/client-api/step-up.ts`; the SHA-256 of the words for an edited draft or a saved secret) shared byte-for-byte with Android, `StepUpProof` as the contract has it (`{keyId, signature}`; how the key was unlocked stays on the phone), an injectable `HardwareStepUpKeyProvider`, `StepUpApprovalSubmitter` posting `ApprovalDecision`, and `InboxStepUp` for the proofs of `InboxAnswer` (`docs/106 §4.2`, `docs/110 §4.4`). |
| `LumenBoxAuth` | Organisation sign-in with device credentials (`docs/110 §4`, `/api/v1` contract 1.11): discovery through `GET /api/v1/meta` and `/auth/providers`; OAuth 2.0 + PKCE `S256` (RFC 7636) through `ASWebAuthenticationSession`, coming back on `lumenbox://oauth/callback` (an https app link is parsed the same way, as `docs/110 §4.4` requires before general availability); `POST /auth/oauth/exchange` registering the device's step-up public key; sign-in with a pairing code (`lumenbox://pair#…`); `DeviceSession` (the 15-minute access token in memory only, the refresh token in the installation's own Keychain namespace and rotated under the App Group file lock with a persisted `Idempotency-Key`, `409 refresh-superseded` followed to the newer token, `asked_to_join`, the device list with removal, and the `401 access-removed` wipe — which reports what it could not destroy, to be finished later; the encrypted cache belongs to the person who signed in, and another person signing in on the same phone gets none of it); `DeviceAuthenticatedTransport`; and `OrganisationSignInFlow`, the state the sign-in screens read. `InboxFlow` answers what waits in an installation from the phone (`INV-2246`): the `Needs you` list read and cached, each approval allowed for this call or the session or refused, questions and paused runs answered, drafts sent, edited or rejected, a secret sent to the vault and nowhere else, work decided — with a proof from the device's step-up key wherever the server asks for one, made before anything is queued or sent; an answer that is not a secret is queued with its `Idempotency-Key` and acknowledged when the server takes it, so one that could not be sent goes later under the same key, and is not asked for again meanwhile; one answer is made at a time, and an editor stays open with what was written when its answer did not go through. `ConversationsFlow` lists an installation's conversations (`INV-2247`), caught up from the change ledger (`GET /changes`, its position kept for the next launch) whenever it is read and kept current from `GET /events` while the list is on screen; `ConversationFlow` is one of them — the record cached, the agent's words as they come off its stream (standing in for the message that keeps them until the server says it is kept), a message sent once under its `clientMessageId` as its `Idempotency-Key` and queued before it is sent, a turn stopped, a card's button pressed, a file uploaded; `BoardFlow` the board, the work, and a deliverable's bytes read through its link and checked against their digest; `RosterFlow` an installation's agents and the work each has in `doing`, read and cached (`INV-2697`) — `RosterPresentation` lays out the roster (an agent to a line: what waits on the person first, then what is being worked on, then what is new, then the rest), `NeedsYouOrdering` is the one order of what waits, read by the first screen's box, its tightest three and the `Needs you` list alike, and `NeedsYouBox` what waits across every installation on the phone, each inbox read once and put together; `InstallationProblem` why anything on an installation's `/api/v1` did not go through, from an answer or from what the way threw. `PersonalMacFlow` is what the personal-Mac screens read (`INV-2244`): the pairing link checked before anything is sent, a `Noise_IK` session kept open again whenever one closes (a second, two, four… up to a minute apart), the Mac's `host_sleeping` shown at once with when it was last seen and written down for the next launch, and what it has waiting counted and cached; its state machine runs in `swift test`. Under it `PersonalRelaySession` is a personal Mac on this phone (`docs/110 §3.2.1`): the `Noise_NK` pairing is the sign-in, so the token pair its answer carries is kept the same way, and from then on every request and stream of the `Noise_IK` sessions carries the bearer, refreshed through the session itself with the refresh credential (a Mac from before the pairing was a sign-in answers no pair and is talked to without one). |
| `App/` & `Extensions/` | SwiftUI application shell and `NotificationService` target wired via XcodeGen (`project.yml`), in three tabs (`INV-2697`): conversations — the first screen, where the installation named at the top is switched without leaving, what waits across every installation on the phone is counted together in a box, and the installation's agents are listed one to a line (a tap opens the agent's own conversation, and its others are a tap away from there); matters — what waits across every installation, answered from the phone (`NeedsYouScreen`: a card per item, a step-up prompt on what needs one, a write-only field for a secret), and the installation's tasks; and me — the installations on this phone (each with only the number of what waits there), signing in to an organisation, a personal Mac paired by scanning its QR code with the camera (`AVFoundation`), entering its link, or opening its link from another app — each stopping first at the Mac's relay and public-key fingerprint, which is confirmed before anything is sent — and, under an installation, its asleep banner, its devices, its notifications and leaving it. The step-up key is one for every installation, registered at each sign-in and unlocked by biometry, then the system passcode, then — for a personal Mac on a phone with no screen lock — two digits typed; an organisation's server is shown nothing of the kind, and asks for a screen lock instead (`StepUpAuthPolicyCoordinator`, `INV-2589`). The conversations of an installation and one of them with the agent's words as they come, a composer with photos, files and a voice memo (`PhotosPicker`, a file importer, `AVAudioRecorder`; `POST /uploads`), a card's buttons and a question's options pressed, a turn stopped, what was sent shown until the record has it; the board with each card's words and its deliverables in QuickLook (`INV-2247`). |

## The contract package

`Contracts/lumenbox-contract/` is the server's `clients/contract/` at one version (`docs/110 §6.1`), taken whole: the OpenAPI document, an example of every answer, error and stream event, an example of each as a newer server would send it, and the crypto vectors. `VendoredContract.packageVersion` in `Sources/LumenBoxContract` is the pin. Nothing in the directory is edited by hand: `ContractPackageTests` checks every file against the digest in its `manifest.json`, reads all 118 examples with the models, and fails when the package names a schema without a model.

To move to a newer server:

```bash
Scripts/sync-contract.sh <tag-or-commit> [path-to-lumenbox-checkout]
```

then change `packageVersion` with it, add what the package grew, and run the tests. `ContractVectorsTests` replays the package's Noise handshakes, record framing and one whole multiplexer exchange through this client's own code, byte for byte against what the server's implementation produced.

## The pairing link

`Tests/LumenBoxKitTests/Fixtures/pairing-offer-vectors.json` holds pairing links (`lumenbox://pair#…`) minted by the server's own `PairingOfferManager.mintOffer` and read by its own `parsePairingOfferUri` (`src/mobile-relay/pairing.ts`); `PairingOfferVectorTests` reads each one with this client and expects what the server read. The link is not part of the contract package, and the hand-written links in `PairingOfferTests` only show what this client makes of each part; these show it makes the same thing out of what the server writes. `serverCommit` in the file is the pin. To follow a newer server:

```bash
Scripts/sync-pairing-vectors.sh <tag-or-commit> [path-to-lumenbox-checkout]
```

It needs Node 22.18 or later and Git: the two server files use Node's built-ins only and are exported with `git archive`, so the server is not built. The Mac's randomness is replaced by a fixed stream, so the same commit gives the same file; when the server changes the link, the difference in the file is what `ParsedPairingOffer.parse` has to follow.

## The app's words

`App/Localizable.xcstrings` holds every sentence the app and its notification extension can show: English is the source, Simplified Chinese (`zh-Hans`) the translation. `App/zh-Hans.lproj/InfoPlist.strings` has the camera and Face ID prompts in Chinese. The libraries say nothing to the person: they return `PersonalMacFlow.Problem`, `OrganisationSignInFlow.Problem`, `DeviceSessionError` and the like, and `App/Localization.swift` turns each into a sentence.

To add a screen:

- A string literal handed to SwiftUI is looked up as it is — `Text("Pair a personal Mac")`, `Button("Cancel")`, a navigation title — and so is `String(localized: "…")`.
- Anything with a variable in it goes through `L10n.format`, with a key that holds `%@` / `%lld` where the variable goes: `L10n.format("Finding %@…", address)`. Never Swift interpolation, which would make a different key for every value.
- Give every new key its Simplified Chinese in the catalog. `LocalizationTests` reads the sources and the catalog, and fails when a sentence is missing from either side, when one has no Chinese, or when a literal is interpolated.

## Verification

```bash
swift test
```

The app screens (`App/`) are not part of the package tests. Type-check them against the iOS Simulator, in Swift 6 mode, once XcodeGen has not been run:

```bash
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
swift build --triple arm64-apple-ios17.0-simulator --sdk "$SDK"
xcrun swiftc -typecheck -sdk "$SDK" -target arm64-apple-ios17.0-simulator -swift-version 6 \
  -I .build/arm64-apple-ios-simulator/debug/Modules App/*.swift
```

The type-check is quick and stops short of a build: it let `AppModel.init` read a computed property before every stored property had its value, which Xcode refuses, so from INV-2244 to INV-2524 the app did not build. Before a pull request that touches `App/`, build it once, as CI does:

```bash
xcodegen generate
xcodebuild -project LumenBox.xcodeproj -scheme LumenBox -destination 'generic/platform=iOS Simulator' build
```

`LumenBox.xcodeproj`, `App/Info.plist` and the entitlements files are made by `xcodegen generate`; they are not tracked, so delete them afterwards.

## License

Licensed under the **PolyForm Shield License 1.0.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
