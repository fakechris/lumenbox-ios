# lumenbox-ios

Native iOS client (Swift 6 / SwiftUI) for **LumenBox** (`fakechris/lumenbox`, `docs/106` & `docs/110`).

Supports both **Personal mode** (multiple paired Macs over direct LAN/tailnet or untrusted E2EE relay using `Noise_NK` + `Noise_IK`) and **Organisation mode** (any number of enterprise servers using DingTalk / Feishu OAuth + PKCE, rotating hardware-held device tokens, and automatic remote wipe) inside a single multi-installation app.

## Architecture

| Module | Responsibility |
|---|---|
| `LumenBoxContract` | The `/api/v1` models, written field for field from the server's contract package (`Contracts/lumenbox-contract/`, pinned at `VendoredContract`: device credentials, agents, work and the board, the change ledger, conversations and their stream events, files, desktop tickets, the inbox, wakes), and forward-compatible `OpenEnum<T>` / `.other(rawTag)` decoders for every enumeration the server marks extensible (`docs/106 §4.1`, `docs/110 §1`). |
| `LumenBoxRelay` | Zero-dependency `CryptoKit` implementation of `Noise_NK_25519_ChaChaPoly_SHA256` (QR `#fragment` pairing), `Noise_IK_25519_ChaChaPoly_SHA256` (mutual session reconnect), X25519 low-order point rejection, and authenticated `65,509`-byte chunk framing, both handshakes and their transport records held to the official Cacophony vectors (`docs/110 §3.2`). On top of it the session layer: `WebSocketRelayConnector` (`URLSessionWebSocketTask` pairing and `Noise_IK` reconnect over concurrently probed direct / relay candidates), `RelayMux` (actor mirroring `src/mobile-relay/mux.ts`: credit-based flow control, authenticated `stream_end`, truncation on unauthenticated EOF), and `NWBrowsingLanDiscovery` for `_lumenbox._tcp` (`docs/110 §3.1`–`§3.3`). |
| `LumenBoxTransport` | Abstract `APITransport` interface with `DirectHTTPSTransport` (`Idempotency-Key`, cross-process App Group refresh lock, `401 access-removed` remote wipe), `EncryptedRelayTransport` (direct-first candidate probing with relay fallback), and `RelayMuxTransport` (the same `/api/v1` calls over a live multiplexed session); and the server's `text/event-stream` (`StreamingTransport`, a `ServerEventStream` over `URLSession` or over a relay wire's bytes, `ServerSentEvents` parsing it a line at a time — `docs/110 §2`). |
| `LumenBoxStorage` | Multi-installation isolation (`<= 1` personal Mac + `N` organisation connections), isolated Keychain namespaces & 256-bit database keys, the list of installations written down so the next launch finds them, top-level `Needs you` badge projection, and cold-launch reinstall Keychain wipe (`docs/110 §3.4`, `§4.5`). Per-connection offline cache `ConnectionOfflineStore`: system `SQLite3` rows sealed with `ChaChaPoly` under the connection's own key, `durableSeq` watermark, idempotent offline send queue, and `wipeConnection` closing the handle before removing the database with its `-wal` / `-shm` sidecars (`docs/110 §2`). The share queue (`ShareQueue`, `INV-3048`): what another app shared, kept in the installation's own directory beside its offline store — the words, the target and the material as sealed rows of their own, each file written whole next to them — staged as it is read and taken back by a sheet dismissed, put in under the installation's lock, and what a stop left of an earlier share swept away an hour later. |
| `LumenBoxPush` | `LumenPushToken[...]` capability wrapper validation and `UNNotificationServiceExtension` Wake-Only pull pipeline (`{ connId, seq }` -> authoritative fetch + lock-screen redaction defaulting on + offline fallback, `docs/110 §5`, `INV-2699`): approval descriptions, draft bodies and secrets never enter any notification even when lock-screen redaction is turned off, ordinary "needs you" items stay `.active` (never `.timeSensitive`), quiet-hours items are `.passive`, and only server-escalated urgent events use `.timeSensitive`; a banner that was fetched carries the badge's share of the installation the push named (`NeedsYouBadgeShare`; the app counts every installation while it is open, `INV-2697`); a banner says about itself only which wake it is for and, once the notification was read, the item it names — `connId`, `seq`, `itemId`, `kind` and nothing else, the reference kept under lock-screen redaction because it is not shown, a fallback naming nothing (`WakeNotificationReference`, `INV-2687`); a banner may offer buttons — allow once, refuse, or open and verify — only for a tool approval that offers them now, each asking for the device to be unlocked first, never under lock-screen redaction, never while `AppLock` is enabled, and never `always` (`NeedsYouQuickActions`, `INV-2283`, `INV-2699`); allowing once and refusing run in the background without opening the app (`NeedsYouActionRunner` in `LumenBoxAuth`), re-reading `/inbox` by `itemId`, submitting under a persisted `Idempotency-Key` within a 25 s deadline, removing the banner silently on success (recording a dock receipt), and replacing the banner with what failed and why on any timeout, status change or error so tapping lands on the recoverable dock card; `PushSessionLedger` keeps, per connection, the sign-in it was last seen in and when that one began, so a banner delivered to the sign-in before is known for the one before's. For 我 (`INV-2701`): `WakeLedger` writes down each wake the extension is called for — when, for which connection, and whether the notification was read, never a word of it — in the App Group's defaults for thirty days; `LoopLedger` keeps the taps and answers of loop ① by their times alone and `LoopStatistics` counts them (woken, tapped, answered, the middle time from a tap to the answer that followed, and those within the budget); `NotificationDeliveryDiagnosis` says, link by link, where a banner stops on its way to the phone and what to do there — Focus is the one link no API lets the app see, and the server's own two wait for the server; `PushMasterSwitch` turns every installation's notifications off at once, remembering each one's level by its pairing, and on again; `PushToldLedger` says when each connection last took this phone's push. |
| `LumenBoxSecurity` | Biometric step-up signing for high-risk approvals: `BiometricStepUpSigner` over a Secure Enclave P-256 key bound to `.biometryCurrentSet` (Keychain-protected fallback, rotation after a biometry change), the server's own signed text (`lumenbox-step-up/1\n<deviceId>\n<item id>\n<decision>\n<detail>`, `src/web/client-api/step-up.ts`; the SHA-256 of the words for an edited draft or a saved secret) shared byte-for-byte with Android, `StepUpProof` as the contract has it (`{keyId, signature}`; how the key was unlocked stays on the phone), an injectable `HardwareStepUpKeyProvider`, `StepUpApprovalSubmitter` posting `ApprovalDecision`, and `InboxStepUp` for the proofs of `InboxAnswer` (`docs/106 §4.2`, `docs/110 §4.4`). |
| `LumenBoxAuth` | Organisation sign-in with device credentials (`docs/110 §4`, `/api/v1` contract 1.34): discovery through `GET /api/v1/meta` and `/auth/providers`; OAuth 2.0 + PKCE `S256` (RFC 7636) through `ASWebAuthenticationSession`, coming back on `lumenbox://oauth/callback` (an https app link is parsed the same way, as `docs/110 §4.4` requires before general availability); `POST /auth/oauth/exchange` registering the device's step-up public key; sign-in with a pairing code (`lumenbox://pair#…`); `DeviceSession` (the 15-minute access token in memory only, the refresh token in the installation's own Keychain namespace and rotated under the App Group file lock with a persisted `Idempotency-Key`, `409 refresh-superseded` followed to the newer token, `asked_to_join`, the device list with removal, and the `401 access-removed` wipe — which reports what it could not destroy, to be finished later; the encrypted cache belongs to the person who signed in, and another person signing in on the same phone gets none of it); `DeviceAuthenticatedTransport`; `OrganisationSignInFlow`, the state the sign-in screens read; and `ScanFlow`, one scan from the code to the home screen: what the code is, whose it is and how long it works are asked of its server (`POST /auth/pair/describe`) or its Mac (`describe` inside the pairing channel, `docs/110 §3.2.1`) without spending it, an older one is confirmed without them, and the names are let go when the code's time is over. `InboxFlow` answers what waits in an installation from the phone (`INV-2246`): the `Needs you` list read and cached, each approval allowed for this call or the session or refused, questions and paused runs answered, drafts sent, edited or rejected, a secret sent to the vault and nowhere else, work decided — with a proof from the device's step-up key wherever the server asks for one, made before anything is queued or sent; an answer that is not a secret is queued with its `Idempotency-Key` and acknowledged when the server takes it, so one that could not be sent goes later under the same key, and is not asked for again meanwhile; a reading of the list that began before an answer was taken does not bring the answered item back (`INV-3148`); one answer is made at a time, and an editor stays open with what was written when its answer did not go through. `ConversationsFlow` lists an installation's conversations (`INV-2247`), caught up from the change ledger (`GET /changes`, its position kept for the next launch) whenever it is read and kept current from `GET /events` while the list is on screen; `ConversationFlow` is one of them — the record cached, the agent's words as they come off its stream (standing in for the message that keeps them until the server says it is kept), a message sent once under its `clientMessageId` as its `Idempotency-Key` and queued before it is sent, a turn stopped, a card's button pressed, a file uploaded; `BoardFlow` the board, the work, and a deliverable's bytes read through its link, checked against their digest and kept for the visit; `RosterFlow` an installation's agents, the host’s running work by agent, and the work of the agent whose conversation is on screen in every state, read and cached — only the latest reading asked for kept, of two under way at once (`INV-2697`, `INV-2698`) — `RosterPresentation` lays out the roster (an agent to a line: what waits on the person first, then what is being worked on, then what is new, then the rest), `NeedsYouOrdering` is the one order of what waits, read by the first screen's box, its tightest three and the `Needs you` list alike, and `NeedsYouBox` what waits across every installation on the phone, each inbox read once and put together. A conversation's dock (`INV-2698`): `NeedDock` is what it holds — the agent's items in the shared order, what each item's `actions` offer from its card, and the one line of fact under its title from the item's own fields; `NeedDockState` is where it stands from showing to showing (paging, the place the next takes when one is answered, the line an answer leaves); `NeedDockLayout` its height rules (one line with the keyboard up, two folded, open within a share of the height with the composer to one line); `AgentWork` what else a conversation stands on — the agent's unfinished work, the deliverable behind a file it sent by the file's name, and the tasks its words name by their id as whole words (and the record a work page shows of the one it was opened with and the board's — the later, or at the same moment each filled in from the other, `reconciled`); `InstallationProblem` why anything on an installation's `/api/v1` did not go through, from an answer or from what the way threw. `PushNotificationRouting` says where a tapped banner goes, decided at the tap from what waits now (`INV-2687`): the item read by its id — the conversation whose dock holds it, the task's page, or `Needs you` finding it; a work ending to the board; and nowhere for an installation removed, or signed in again since the banner was delivered. `NeedsYouGroup` puts what waits in the Mac's five groups, `NeedsYouAsking` says which words each kind asks in, `NeedsYouOpening` where a row goes and `TaskList` what the tasks list shows (`INV-2700`); `WorkTree` is the tree a top-level task made; `BoardFlow` also reads a task's history, the work made for its top-level task, and takes a decision about one — the server's refusal coming back as it said it; `InboxFlow` and `BoardFlow` tell, with the time and nothing else, when an answer or a decision went through. `InstallationStanding` is how an installation stands as 我 says it — reached, on its own network, through the relay or a server; reached for again; asleep; the sign-in run out; nothing answering — from a personal Mac's phase or from how a request of an organisation's server ended; `AppLock` is the app behind the device's own lock, covered from the first frame and whenever it leaves the front; `DiagnosticsBundle` is what troubleshooting exports — counts, watermarks, times and the names of states, written field by field and nothing else (`INV-2701`). `PersonalMacFlow` is what the personal-Mac screens read (`INV-2244`): the pairing link checked before anything is sent, a `Noise_IK` session kept open again whenever one closes (a second, two, four… up to a minute apart), the Mac's `host_sleeping` shown at once with when it was last seen and written down for the next launch, and what it has waiting counted and cached; its state machine runs in `swift test`. Under it `PersonalRelaySession` is a personal Mac on this phone (`docs/110 §3.2.1`): the `Noise_NK` pairing is the sign-in, so the token pair its answer carries is kept the same way, and from then on every request and stream of the `Noise_IK` sessions carries the bearer, refreshed through the session itself with the refresh credential (a Mac from before the pairing was a sign-in answers no pair and is talked to without one). A share from another app (`INV-3048`): `ShareIntake` says what will go of what was handed over — the words, a title, a link, files — and what will not, each cut or refusal named (`ShareNotice`), as the Android app does; `ShareReader` reads it in the share sheet's own process, one item at a time, a file before anything else the item may carry, refusing what is too large, too many, empty, unreadable or short of memory, and puts the share in the installation's queue without asking a server; `ShareOutboxFlow` sends what the queue holds when the app is next in front — to an agent its own conversation, opened once and written down so that a stop resumes it word for word, to a conversation the person picked one message — and says of each what became of it; `SharePick` offers the agents written to last first, from what the app last cached, and `ShareSuggestions` tells the system of a share sent to an agent, for the system's share sheet to offer that agent. Inbox tools (`INV-2997`): the list of what waits read with a filter (`InboxFilteredFlow`: by agent, by kind, what is only to read, words — nothing of it kept; an item found is answered where it waits); several low-risk approvals allowed at once (`InboxBatch`, `InboxFlow.allowTogether`: only an approval that offers `allow`, needs no step-up and was listed with its fingerprint goes, fifty a request, each named by its id and that fingerprint, for this call each — what the server allowed leaves the list, what it refused stays with why, and a request that did not go through leaves everything waiting, nothing queued); what became of what waited (`InboxReceiptsFlow`: read forward from the place kept in the installation's store, a page after a page while more follow, each kept once, the newest thousand); the boxes held (`BoxesFlow`: how each stands, how much waits in it, and a hand-over whose sign-ins may not have been cleared); and pausing or resuming an agent (`AgentControlFlow`: a reason of 200 characters at most, and a resume proven by the device's step-up key over `resume` and the agent's id); and the server's own push log for this device, with a test wake (`PushDiagnosticsFlow`, `INV-2998`: how the server reads what this device asked for, and what became of its recent wakes). |
| `App/` & `Extensions/` | SwiftUI application shell and its `NotificationService` and `ShareExtension` targets wired via XcodeGen (`project.yml`), in three tabs (`INV-2697`): conversations — the first screen, where the installation named at the top is switched without leaving, what waits across every installation on the phone is counted together in a box, and the installation's agents are listed one to a line (a tap opens the agent's own conversation, and its others are a tap away from there); matters — what waits across every installation, answered from the phone (`NeedsYouScreen`: a card per item, a step-up prompt on what needs one, a write-only field for a secret), and the installation's tasks (`INV-2700`); and me, in seven parts (`INV-2701`): installations — the installations on this phone, each with how it is reached and how it stands in one sentence that says what to do about it (`InstallationStanding`: never that a connection failed), and only the number of what waits there, the scanner — also a button on the first screen — which takes an organisation's sign-in code, its address code or a personal Mac's code alike, from the camera (`AVFoundation`), a photo, a link typed in, or a link opened from another app — and, typed, an organisation's bare address — and asks once, naming the organisation and the account or the Mac as its server says them and for no longer than the code works (`ScanScreen`) — and, under an installation, its asleep banner, its read-only desktop — asked again on its own after a drop, a few times and waiting longer before each, a refusal excepted (`INV-2998`) — and leaving it; notifications — every installation at once by one switch (`PushMasterSwitch`), and under it each one's level, quiet hours and lock-screen redaction (`PushPreferencesScreen`, where it was), and why a banner may not have arrived, link by link (`NotificationDeliveryDiagnosis`); troubleshooting — each installation's position in its change ledger, loop ① on this phone in counts and times (`LoopStatistics`), and a diagnostics bundle of those alone (`DiagnosticsBundle`); appearance; security — the app behind the device's own lock (`AppLock`); the devices of each organisation; and the account. The step-up key is one for every installation, registered at each sign-in and unlocked by biometry, then the system passcode, then — for a personal Mac on a phone with no screen lock — two digits typed; an organisation's server is shown nothing of the kind, and asks for a screen lock instead (`StepUpAuthPolicyCoordinator`, `INV-2589`). The conversations of an installation and one of them with the agent's words as they come, a composer with photos, files and a voice memo (`PhotosPicker`, a file importer, `AVAudioRecorder`; `POST /uploads`), a card's buttons and a question's options pressed, a turn stopped, what was sent shown until the record has it; the board with each card's words and its deliverables in QuickLook (`INV-2247`). What waits is read in the Mac's five groups (waiting for your answer, for your approval, ready for your review, stuck, other things to handle; something only to know is among the other things), each item's first words from its kind — all sixteen, and one this app was not built with saying only its own title and detail — and its buttons from its `actions` and nothing else: offered nothing, there is nothing to press, and no kind says to handle it elsewhere (`INV-2700`). A row goes to the conversation whose dock holds the item, to its task's page, or opens where it lies. The tasks are a list — what the person owes first of all or everything, by an agent — or the board, in the contract's six states with what is owed on each; a task's page says what is owed, goes back to the conversation its agent was asked in, takes the four decisions there (counted as done, kept open, put off until a chosen time, stopped after a confirmation — the server's refusal said as it said it, `decision-refused`), and shows what was made for it as a tree and what happened to it. A conversation (`INV-2698`): the tab bar gone; a bar at the top with the host’s filtered activity counts (or a neutral task link on older servers), opened to each piece of work; and, above the composer and outside what scrolls, the dock — one card of what the agent waits for, its buttons from the item's `actions` and nothing where it offers none, two lines folded and one with the keyboard up, opened in place within 45% of the height with the composer's field to one line (what the composer holds — the files Send will send, a recording under way — stays visible) and what does not fit scrolling inside; an answer that needs words is typed into the card's own sheet; answered, the next of the agent's takes its place and the last leaves one line, with the way to what waits elsewhere when something does; the box on the first screen opens the conversation whose dock holds the item. A tapped push banner goes to where its item is (`INV-2687`): the installation's inbox is read at the tap, and the tap lands in the item's conversation with its dock finding it, on the task's page, or in `Needs you` with the item found — or a line saying it no longer needs the person; a banner about a work that ended opens the board; a banner delivered to the sign-in before the last one, or to an installation since removed, opens nothing; a push that arrives while the app is in front is shown as a banner all the same (`PushNotificationDelegate` is the notification center's own delegate). A file the agent sent opens whole in QuickLook, with the way to keep it, when a piece of work handed it over, and an image small enough is drawn as itself; a task named in the words opens its page. From another app's share sheet (`ShareExtension`, `INV-3048`): where the share goes — an agent, or a conversation this phone may write in — a word beside it, and what of what was handed over will go and what will not; nothing is asked of a server there, the share is put in the chosen installation's queue and sent when the app is next in front, which says how many went and, of each that did not, why. |

## The contract package

`Contracts/lumenbox-contract/` is the server's `clients/contract/` at one version (`docs/110 §6.1`), taken whole: the OpenAPI document, an example of every answer, error and stream event, an example of each as a newer server would send it, and the crypto vectors. `VendoredContract.packageVersion` in `Sources/LumenBoxContract` is the pin. Nothing in the directory is edited by hand: `ContractPackageTests` checks every file against the digest in its `manifest.json`, reads all 175 examples with the models, and fails when the package names a schema without a model.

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

`App/Localizable.xcstrings` holds every sentence the app and its extensions can show: English is the source, Simplified Chinese (`zh-Hans`) the translation. `App/zh-Hans.lproj/InfoPlist.strings` has the camera and Face ID prompts in Chinese. The libraries say nothing to the person: they return `PersonalMacFlow.Problem`, `OrganisationSignInFlow.Problem`, `DeviceSessionError` and the like, and `App/Localization.swift` turns each into a sentence.

To add a screen:

- A string literal handed to SwiftUI is looked up as it is — `Text("Pair a personal Mac")`, `Button("Cancel")`, a navigation title — and so is `String(localized: "…")`.
- Anything with a variable in it goes through `L10n.format`, with a key that holds `%@` / `%lld` where the variable goes: `L10n.format("Finding %@…", address)`. Never Swift interpolation, which would make a different key for every value.
- An extension has no `L10n` (the app and the extensions are type-checked together): there a key with a variable in it goes through `String(format: String(localized: "…"), …)`.
- Give every new key its Simplified Chinese in the catalog. `LocalizationTests` reads the sources and the catalog, and fails when a sentence is missing from either side, when one has no Chinese, or when a literal is interpolated.

## Verification

The first iOS release targets iOS 17.4 or later for a small-group organisation trial via TestFlight.
Before that organisation trial, register the exact HTTPS redirect in `AGENTBOX_APP_REDIRECTS`,
use it for the app's sign-in redirect, add the Associated Domains entitlement and matching AASA
file, and verify the callback on a signed device. This is an organisation sign-in requirement,
not a TestFlight upload requirement: a personal Mac pairing trial does not exercise OAuth.
Verify the shared Keychain and production APNs on a signed device before distribution.

```bash
python3 Scripts/check-public-repo.py && swift test
```

The core UI suite uses the real app screens with a Debug-only Simulator fixture instead of an
organisation server. Use an available iPhone Simulator ID from `xcrun simctl list devices available`:

```bash
xcodegen generate
xcodebuild -project LumenBox.xcodeproj -scheme LumenBox \
  -destination "id=<iPhone Simulator ID>" -parallel-testing-enabled NO test
```

The XCTest result includes screenshots of the sign-in form, a new conversation and its streamed
reply and attachment, Needs you and its receipt, the board and its deliverable, and the task opened
from a local notification banner. This suite does not exercise live enterprise sign-in or the
push gateway. Production APNs, shared Keychain entitlements, and HTTPS Associated Domains still
need verification on a signed physical device.

The app screens (`App/`) are not part of the package tests. Type-check them against the iOS Simulator, in Swift 6 mode, once XcodeGen has not been run:

```bash
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
swift build --triple arm64-apple-ios17.4-simulator --sdk "$SDK"
xcrun swiftc -typecheck -sdk "$SDK" -target arm64-apple-ios17.4-simulator -swift-version 6 \
  -I .build/arm64-apple-ios-simulator/debug/Modules App/*.swift
```

The type-check is quick and stops short of a build: it let `AppModel.init` read a computed property before every stored property had its value, which Xcode refuses, so from INV-2244 to INV-2524 the app did not build. Before a pull request that touches `App/`, run the Simulator suite above as CI does, or build the app with:

```bash
xcodegen generate
xcodebuild -project LumenBox.xcodeproj -scheme LumenBox -destination 'generic/platform=iOS Simulator' build
```

`LumenBox.xcodeproj`, `App/Info.plist` and the entitlements files are made by `xcodegen generate`; they are not tracked, so delete them afterwards.

Without XcodeGen, what a build adds over the type-check can be had by compiling each target's module whole, to an object file and in the language mode `project.yml` gives the targets (Swift 5). The checks a build makes and a type-check does not run there — a bare `return` from a failable initialiser of a structure, which is not `return nil`, went through the type-check and failed the build (`INV-2687`):

```bash
xcrun swiftc -wmo -emit-object -sdk "$SDK" -target arm64-apple-ios17.4-simulator -swift-version 5 \
  -I .build/arm64-apple-ios-simulator/debug/Modules -o /tmp/lumenbox-app.o App/*.swift
xcrun swiftc -wmo -emit-object -sdk "$SDK" -target arm64-apple-ios17.4-simulator -swift-version 5 \
  -I .build/arm64-apple-ios-simulator/debug/Modules -o /tmp/lumenbox-service.o Extensions/NotificationService/*.swift
xcrun swiftc -wmo -emit-object -sdk "$SDK" -target arm64-apple-ios17.4-simulator -swift-version 5 \
  -I .build/arm64-apple-ios-simulator/debug/Modules -o /tmp/lumenbox-share.o Extensions/ShareExtension/*.swift
```

## License

Licensed under the **PolyForm Shield License 1.0.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

### Launch recovery and release health

After two cold starts without the main screen, the next start skips opening the
model and starting notification sync. **Try normal launch** retries without
deleting accounts or resetting the app lock. Only reaching the main screen
resets the counter. The counter is independent of diagnostics.

**Me → Keep launch and activity diagnostics** (also available before sign-in and in safe
mode) keeps the last 20 results locally, excluded from backup. Turning it off
deletes the journal and fault marker and cancels uploads. Enabling takes effect
for future cold starts. No diagnostic traffic by default. For managed devices,
use iOS managed app configuration (com.apple.configuration.managed):

- HealthEnabled (Boolean): false forces off.
- HealthOrigin: bare HTTPS origin of the enterprise collector.
- HealthWriteToken: dedicated, revocable, ingest-only Bearer credential;
  never a Box session token. Treat managed configuration as device-readable.

**Trace future sends on each host** is a separate opt-in, off by default.
Neither local records nor collector sharing enables it. While enabled, new
conversations and follow-ups (including shares) carry an authenticated
`X-LumenBox-Send-Trace: v1:ios:<random UUIDv4 as 32 lowercase hex digits>:<Unix ms>`
inside HTTPS or the encrypted relay request. The journal retains up to 256
entries keyed by a digest of the retry key, pruned on access after 15 minutes.
Disabling tracing or diagnostics clears them. Previously queued sends never
acquire a new ID on replay. Hosts without tracing can ignore the header.

Only with both settings and the user's separate sharing switch do new launches
qualify for POST /v1/release-health. Changing destinations or credentials
invalidates pending delivery. Terminal records are sent on a later launch,
with at most three attempts for network errors, 429 and 5xx. No redirects.
The v1 record contains a fresh UUID per cold start, build dimensions, startup,
session, safeMode and null anr; only stackHash is optional. A storage failure or
confirmed crash before ready counts as failed. The app records clean only on
willTerminate; background suspension, force quit, watchdog, memory pressure and
unobserved exits without positive evidence remain unknown, not clean or crash.

The same controls cover login (organisation OAuth/QR and personal Mac pairing),
first reply to a new conversation, actual notification service wakes (not taps),
and share import through acceptance by the server. Extensions only write locally.
The app drains up to 64 retained attempts on launch, activation and new events.
Changing consent, origin or credential clears the previous queue. No local
history is promoted to shared. Incomplete app-only attempts are interrupted
on relaunch; extension attempts may span launches and expire after a day.

Each POST /v1/journeys contains schema 1, a fresh lowercase UUIDv4 per attempt,
platform ios, version, build, osMajor, channel, event, outcome, duration bucket
and code. A started record precedes its terminal record with the same UUID.
Only a 204 acknowledges delivery; network errors, 429 and 5xx retain the same
payload for retry. No message, device or account identifiers, raw errors,
notification references, exact timestamps or share material are uploaded.

For distribution pass MARKETING_VERSION, CURRENT_PROJECT_VERSION and
RELEASE_CHANNEL=testflight or appstore to xcodebuild archive (default dev).
Use a unique numeric build for each binary. Run
`Scripts/archive-release-symbols.sh <signed.xcarchive> <private-directory>`
on that exact archive before uploading. Keep that directory access-controlled,
outside Git and public CI artifacts. The script checks executable/dSYM UUIDs
for the app and extensions. Unsigned validation exercises the same check.

For fatal signals with default handlers the app temporarily records only
image-relative app code offsets (PC then ARM64 LR, zero for non-app frames).
On next launch it hashes nonzero offsets as lowercase hex without prefixes,
joined by colons, using SHA-256; no eligible frame means no hash. Match a
separately obtained Apple crash report by build and binary UUID, subtract the
image load address and hash the same frames to compare with a collector group.
Use the matching dSYM and original load address with atos to resolve those PCs.
A fingerprint alone is not reversible and does not replace an Apple report.
