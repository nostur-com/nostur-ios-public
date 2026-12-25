//
//  RemoteSignerManager.swift
//  Nostur
//
//  Created by Fabian Lachman on 30/06/2023.
//

import Foundation
import Combine
import NostrEssentials

// TODO: The happy paths works fine, but need to handle errors, timeouts, etc and notify user instead of silent fail.
class RemoteSignerManager: ObservableObject {
    
    static let shared = RemoteSignerManager()
    
    @Published var state: STATE = .disconnected {
        didSet {
            if state == .connected {
                lastConnectedAt = Date.now
            }
        }
    }
    
    private var secret: String? = nil
    
    public var didRecentlyConnect: Bool {
        guard let lastConnectedAt else { return false }
        return Date.now.timeIntervalSince(lastConnectedAt) < 60
    }
    
    private var lastConnectedAt: Date?
    
    @Published var error = ""
    @Published var ncRelay = ""
    
    var invalidRelayAddress: Bool {
        if let url = URL(string: ncRelay) {
            if url.absoluteString.lowercased().prefix(6) == "wss://" { return false }
            if url.absoluteString.lowercased().prefix(5) == "ws://" { return false }
        }
        return true
    }
    
    var backlog = Backlog(timeout: 15, auto: true, backlogDebugName: "RemoteSignerManager")
    let decoder = JSONDecoder()
    var account: CloudAccount? = nil
    var subscriptions = Set<AnyCancellable>()
    private var getPublicKeyFallbackWorkItem: DispatchWorkItem?
    
    // Queue of commands to execute when we receive a response
    private let signatureCallbacks = RemoteSignerCallbacks()

    public func cancelSignatureRequest(_ requestID: String) {
        _ = signatureCallbacks.take(requestID)
    }

    private func startIdentityResolutionAfterConnect() {
        getPublicKeyFallbackWorkItem?.cancel()
        let fallbackWorkItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.state == .connecting else { return }
            self.state = .connected
            if let account = self.account {
#if DEBUG
                L.og.info("🏰 NIP46 identity_resolution=fallback_bunker_pubkey pubkey=\(account.publicKey) signer=\(account.ncRemoteSignerPubkey)")
#endif
            }
#if DEBUG
            L.og.info("🏰 Remote Signer connected without get_public_key response, continuing with bunker pubkey")
#endif
        }
        getPublicKeyFallbackWorkItem = fallbackWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: fallbackWorkItem)
        getPublicKey()
    }

    private func finishIdentityResolutionConnected() {
        getPublicKeyFallbackWorkItem?.cancel()
        getPublicKeyFallbackWorkItem = nil
        state = .connected
    }
    
    private init() {
        listenForNCMessages()
    }
    
    private func listenForNCMessages() {
        receiveNotification(.receivedMessage)
            .filter { ($0.object as? NXRelayMessage)?.event?.kind == .ncMessage }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self = self else { return }
                let message = notification.object as! NXRelayMessage
                guard let event = message.event else { return }
                guard event.kind == .ncMessage else { return }
                guard let account = self.account else { return }
                guard let sessionPrivateKey = account.privateKey else { return }
             
                guard let decrypted = Keys.decryptDirectMessageContent(withPrivateKey: sessionPrivateKey, pubkey: event.publicKey, content: event.content) ?? Keys.decryptDirectMessageContent44(withPrivateKey: sessionPrivateKey, pubkey: event.publicKey, content: event.content) else {
#if DEBUG
                    L.og.error("🏰 Could not decrypt ncMessage, \(event.eventJson())")
#endif
                    return
                }
                guard let ncResponse = try? decoder.decode(NCResponse.self, from: decrypted.data(using: .utf8)!) else {
#if DEBUG
                    L.og.error("🏰 Could not decode remote signer response")
#endif
                    return
                }
                 
                if let command = signatureCallbacks.take(ncResponse.id) {
                    // SIGNED EVENT RESPONSE
                    if let error = ncResponse.error {
#if DEBUG
                        L.og.error("🏰 Remote Signer error signing event: \(error) ")
#endif
                        Importer.shared.listStatus.send("nsecBunker: \(error)")
                        return
                    }
                    guard let result = ncResponse.result else {
#if DEBUG
                        L.og.error("🏰 Remote Signer Unknown or missing result \(decrypted) ")
#endif
                        return
                    }
#if DEBUG
                        if !ncResponse.id.hasPrefix("sign-event-browser-") { L.og.error("🏰 Remote Signer result event \(decrypted)") }
#endif
                    guard let nEvent = try? decoder.decode(NEvent.self, from: result.data(using: .utf8)!) else {
#if DEBUG
                        L.og.error("🏰 Remote Signer error decoding signed result event \(decrypted)")
#endif
                        return
                    }
                    command(nEvent)
                    return
                }
                
                // CONNECT RESPONSE
                if ncResponse.id.prefix(8) == "connect-" {
                    guard let result = ncResponse.result else {
#if DEBUG
                        L.og.error("🏰 ncMessage does not have result, \(event.eventJson()) - \(decrypted)")
#endif
                        return
                    }
                    if result == "auth_url" { // ugh need useless OAuth like flow now
                        DispatchQueue.main.async {
                            self.state = .connecting
#if DEBUG
                            L.og.debug("🏰 Remote Signer connection needs auth_url oauth type handling ")
                            L.og.info("🏰 result: \(result) -- \(event.eventJson()) - \(decrypted)")
#endif
                            self.startIdentityResolutionAfterConnect()
                        }
                    }                   
                    else if (result == "ack" || result == secret) {
                        DispatchQueue.main.async {
                            self.state = .connecting
#if DEBUG
                            L.og.debug("🏰 Remote Signer ack success ")
#endif
                            self.startIdentityResolutionAfterConnect()
                        }
                    }
                    else {
                        DispatchQueue.main.async {
                            self.error = "Unable to connect"
                            self.state = .error
#if DEBUG
                                L.og.error("🏰 result: \(result) -- \(event.eventJson()) - \(decrypted)")
#endif
                        }
                    }
                }
                
                // DESCRIBE RESPONSE - Using this to check connectivity
                else if ncResponse.id.prefix(9) == "describe-" {
                    guard let result = ncResponse.result else {
#if DEBUG
                        L.og.error("🏰 ncMessage does not have result, \(event.eventJson()) - \(decrypted)")
#endif
                        return
                    }
                    if result.contains("\"describe\"") { // should be something like "[\"connect\",\"sign_event\",\"nip04_encrypt\",\"nip04_decrypt\",\"get_public_key\",\"describe\",\"publish_event\"]"
                        DispatchQueue.main.async {
                            self.state = .connected
#if DEBUG
                            L.og.debug("🏰 Remote Signer connection success ")
                            L.og.debug("🏰 result: \(result) -- \(event.eventJson()) - \(decrypted)")
#endif
                        }
                    }
                }
                
                // GET_PUBLIC_KEY RESPONSE - Using this to check connectivity as alternative for when "describe" is not available (nak bunker)
                else if ncResponse.id.prefix(15) == "get_public_key-" {
                    if let error = ncResponse.error {
                        DispatchQueue.main.async {
                            if let account = self.account {
#if DEBUG
                                L.og.info("🏰 NIP46 identity_resolution=fallback_bunker_pubkey reason=get_public_key_error pubkey=\(account.publicKey) signer=\(account.ncRemoteSignerPubkey)")
#endif
                            }
#if DEBUG
                            L.og.info("🏰 Remote Signer get_public_key unsupported/failed (\(error)), continuing with bunker pubkey")
#endif
                            self.finishIdentityResolutionConnected()
                        }
                        return
                    }

                    guard let result = ncResponse.result else {
#if DEBUG
                        L.og.error("🏰 ncMessage does not have result, \(event.eventJson()) - \(decrypted)")
#endif
                        DispatchQueue.main.async {
                            if let account = self.account {
#if DEBUG
                                L.og.info("🏰 NIP46 identity_resolution=fallback_bunker_pubkey reason=get_public_key_missing_result pubkey=\(account.publicKey) signer=\(account.ncRemoteSignerPubkey)")
#endif
                            }
                            self.finishIdentityResolutionConnected()
                        }
                        return
                    }
                    if isValidPubkey(result) { // should be a valid pubkey
                        
                        let newAccountPubkey = result // for readability
                        
                        // override
                        DispatchQueue.main.async {
                            guard let account = self.account else { return }
                            
                            // response from remote bunker pubkey should be this accounts .ncRemoteSignerPubkey
                            guard account.ncRemoteSignerPubkey == event.publicKey else { return }
                            
                            guard account.publicKey != newAccountPubkey else {
                                self.finishIdentityResolutionConnected()
#if DEBUG
                                L.og.info("🏰 Remote Signer get_public_key success, but pubkey is already set to set to: \(account.publicKey)")
#endif
                                return
                            }

                            // use the new pubkey received from bunker
                            let oldAccountPubkey = account.publicKey
                            account.publicKey = newAccountPubkey
                            
                            // Also update CloudFeeds
                            let context = viewContext()
                            let fr = CloudFeed.fetchRequest()
                            fr.predicate = NSPredicate(format: "type = %@ AND accountPubkey = %@", CloudFeedType.following.rawValue, oldAccountPubkey)
                            
                            let followingFeeds: [CloudFeed] = (try? context.fetch(fr)) ?? []
                            for feed in followingFeeds {
                                feed.accountPubkey = newAccountPubkey
                            }
                            
                            if context.hasChanges {
                                try? context.save()
                            }
                            
                            if AccountsState.shared.activeAccountPublicKey == oldAccountPubkey {
                                AccountsState.shared.activeAccountPublicKey = newAccountPubkey
                                AccountsState.shared.loggedInAccount?.account.publicKey = newAccountPubkey
                                FollowingGuardian.shared.didReceiveContactListThisSession = false // It was for the old pubkey
                                FollowingGuardian.shared.accountPubkey = newAccountPubkey
                                
                                AccountsState.shared.loadAccountsState(loadAnyAccount: false) // Need load account because pubkey changed
                            }
                            
                            self.finishIdentityResolutionConnected()
#if DEBUG
                            L.og.info("🏰 NIP46 identity_resolution=resolved_pubkey pubkey=\(account.publicKey) signer=\(account.ncRemoteSignerPubkey)")
                            L.og.info("🏰 Remote Signer get_public_key success, pubkey set to: \(account.publicKey)")
#endif
                            
                            // Need to (re)load following feed with new pubkey
                            sendNotification(.revertToOwnFeed) // normally used for reverting from someone else's feed, but also does the job
                            
                            // Need to run onboarding again because changed pubkey
                            Task { @MainActor in
                                do {
                                    try await NewOnboardingTracker.shared.start(accountObjectID: account.objectID, pubkey: newAccountPubkey)
                                }
                                catch {
                                    L.og.error("🔴🔴 Failed to start onboarding")
                                }
                            }
                        }
                    }
                    else {
                        DispatchQueue.main.async {
                            if let account = self.account {
#if DEBUG
                                L.og.info("🏰 NIP46 identity_resolution=fallback_bunker_pubkey reason=get_public_key_invalid pubkey=\(account.publicKey) signer=\(account.ncRemoteSignerPubkey)")
#endif
                            }
#if DEBUG
                            L.og.info("🏰 Remote Signer get_public_key returned invalid pubkey, continuing with bunker pubkey")
#endif
                            self.finishIdentityResolutionConnected()
                        }
                    }
#if DEBUG
                    L.og.debug("🏰 result: \(result) -- \(event.eventJson()) - \(decrypted)")
#endif
                }
                
                // SIGNED EVENT RESPONSE
                else if ncResponse.id.prefix(11) == "sign-event-" {
                    // SIGNED EVENT RESPONSE
                    if let error = ncResponse.error {
#if DEBUG
                        L.og.error("🏰 Remote Signer error signing event, error: \(error), decrypted: \(decrypted) ")
#endif
                        return
                    }
                    guard let result = ncResponse.result else {
#if DEBUG
                        L.og.error("🏰 Remote Signer Unknown or missing result \(decrypted) ")
#endif
                        return
                    }
                    self.handleSignedEvent(eventString:result)
                }
            }
            .store(in: &subscriptions)
    }
    
    @MainActor
    private func connectToBunker(sessionPublicKey: String, relay: String) {
        ConnectionPool.shared.addNCConnection(connectionId: sessionPublicKey, url: relay) { conn in
            if !conn.isConnected {
                conn.connect()
            }
        }
    }
    
    public func setAccount(_ account: CloudAccount) {
        guard self.account != account else { return }
        self.account = account
        guard let sessionPrivateKey = account.privateKey else { return }
        guard let keys = try? Keys(privateKeyHex: sessionPrivateKey) else { return }
        // connect to NC relay, the session public key is used as id
        if account.ncRelay != "" {
            Task { @MainActor in
                self.connectToBunker(sessionPublicKey: keys.publicKeyHex, relay: account.ncRelay)
            }
        }
    }
    
    public func connect(_ account: CloudAccount, token: String? = nil) {
        // When the connection is made, we set ns.setAccount with connectingAccount
        state = .connecting
        secret = token
        self.account = account
        
        // Generate session key, the private key is stored in keychain, it will be accessed by looking up (account.ncRemoteSignerPubkey_ ?? account.publicKey) in the NC keychain
        guard let ncClientPubkey = try? NIP46SecretManager.shared.generateKeysForAccount(account) else {
            state = .error; return 
        }
        
        account.isNC = true
        account.ncClientPubkey_ = ncClientPubkey // need to listen for NC messages on this (can be different from user pubkey)
        let ncRemoteSignerPubkey = account.ncRemoteSignerPubkey
        
        // account does not have a .privateKey, but because isNC=true it will look up in NIP46SecretManager for a session private key and use that instead
        guard let sessionPrivateKey = account.privateKey else { state = .error; return }
        guard let keys = try? Keys(privateKeyHex: sessionPrivateKey) else { state = .error; return }
        
        // connect to NC relay, the ncRemoteSignerPubkey is used as id
        Task { @MainActor in
            self.connectToBunker(sessionPublicKey: ncRemoteSignerPubkey, relay: self.ncRelay)
        }
        
        // the connect request. NIP-46 params: [remote-signer pubkey, optional secret/redemption token,
        // optional requested perms, optional client metadata]. Client metadata (NIP-46 PR #2381) lets the
        // remote signer label this connection; it is a display hint only and is not authenticated. An empty
        // string is passed for requested perms so the metadata occupies the required fourth position.
        let clientMetadata: String = {
            let meta = ["name": "Nostur", "url": "https://nostur.com", "image": "https://nostur.com/nostur.png"]
            guard let data = try? JSONEncoder().encode(meta), let json = String(data: data, encoding: .utf8) else { return "" }
            return json
        }()
        let request = NCRequest(id: "connect-\(UUID().uuidString)", method: "connect", params: [ncRemoteSignerPubkey, token ?? "", "", clientMetadata])
        let encoder = JSONEncoder()
        
        guard let requestJsonData = try? encoder.encode(request) else { state = .error; return }
        
        guard let requestJsonString = String(data: requestJsonData, encoding: .utf8) else { state = .error; return }
        
        var ncReq = NEvent(content: requestJsonString)
        ncReq.kind = .ncMessage
        ncReq.tags.append(NostrTag(["p", ncRemoteSignerPubkey]))
        
#if DEBUG
        L.og.debug("🏰 ncReq (unencrypted): \(ncReq.eventJson())")
#endif
        
        guard let encrypted = Keys.encryptDirectMessageContent44(withPrivatekey: keys.privateKeyHex, pubkey: ncRemoteSignerPubkey, content: ncReq.content) else {
#if DEBUG
            L.og.error("🏰 🔴🔴 Could not encrypt content for ncMessage")
#endif
            return
        }
        
        ncReq.content = encrypted
        
        guard let signedReq = try? ncReq.sign(keys) else { state = .error; return }
     
#if DEBUG
        L.og.debug("🏰 ncReqSigned (encrypted): \(signedReq.wrappedEventJson())")
#endif
        
        // Wait 2.5 seconds for NC connection
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            // Setup the NC subscription that listens for NC messages
            // filter: authors (remote signer pubkey), #p (our session pubkey)
            req(RM.getNCResponses(pubkey: keys.publicKeyHex, bunkerPubkey: ncRemoteSignerPubkey, subscriptionId: "NC"), activeSubscriptionId: "NC")
            
            // Send connection request
            ConnectionPool.shared.sendMessage(
                NosturClientMessage(
                    clientMessage: NostrEssentials.ClientMessage(type: .EVENT),
                    onlyForNCRelay: true,
                    relayType: .READ,
                    nEvent: signedReq
                ),
                accountPubkey: account.publicKey
            )
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { // Must wait until connected to bunker relay
            if self.state != .connected {
                self.error = "Connection timed out"
                self.state = .error
            }
        }
    }
    
    // The browser cryptor owns the matching response and cancellation lifetime.
    @MainActor
    func sendBrowserCryptoMessage(_ event: NEvent, usingAccount account: CloudAccount, sessionPublicKey: String) {
        setAccount(account)
        req(RM.getNCResponses(pubkey: sessionPublicKey, bunkerPubkey: account.ncRemoteSignerPubkey,
                              subscriptionId: "NC"), activeSubscriptionId: "NC")
        ConnectionPool.shared.sendMessage(
            NosturClientMessage(clientMessage: NostrEssentials.ClientMessage(type: .EVENT), onlyForNCRelay: true,
                               relayType: .READ, nEvent: event),
            accountPubkey: account.publicKey)
    }

    // Ask nsecBunker for signature for given event, runs whenSigned(..) callback with signed event after
    public func requestSignature(forEvent event: NEvent, usingAccount: CloudAccount? = nil, requestID: String = "sign-event-\(UUID().uuidString)", whenSigned: ((NEvent) -> Void)? = nil) {
        guard let account = (usingAccount ?? account) else { return }
        
        // account does not have a .privateKey, but because isNC=true it will look up in NIP46SecretManager for a session private key and use that instead
        guard let sessionPrivateKey = account.privateKey else { return }
        guard let keys = try? Keys(privateKeyHex: sessionPrivateKey) else { return }
        
        var unsignedEvent = event
        unsignedEvent.publicKey = account.publicKey
        let unsignedEventWithId = unsignedEvent.withId()
            
        let commandId = requestID
        let request = NCRequest(id: commandId, method: "sign_event", params: [unsignedEventWithId.eventJson()])
        let encoder = JSONEncoder()
        
        guard let requestJsonData = try? encoder.encode(request) else { return }
        
        guard let requestJsonString = String(data: requestJsonData, encoding: .utf8) else { return }
        
        var ncReq = NEvent(content: requestJsonString)
        ncReq.kind = .ncMessage
        ncReq.tags.append(NostrTag(["p", account.ncRemoteSignerPubkey]))
#if DEBUG
        if !requestID.hasPrefix("sign-event-browser-") { L.og.debug("🏰 ncReq (unencrypted): \(ncReq.eventJson())") }
#endif
        
        guard let encrypted = Keys.encryptDirectMessageContent44(withPrivatekey: keys.privateKeyHex, pubkey: account.ncRemoteSignerPubkey, content: ncReq.content) else {
#if DEBUG
            L.og.error("🏰🔴🔴 Could not encrypt content")
#endif
            return
        }
        
        ncReq.content = encrypted
        
        guard let signedReq = try? ncReq.sign(keys) else { return }
        
#if DEBUG
        if !requestID.hasPrefix("sign-event-browser-") { L.og.debug("🏰 ncReqSigned (encrypted): \(signedReq.wrappedEventJson())") }
#endif
        
        // set account so the response is decrypted using the correct account
        self.setAccount(account)
        
        if let whenSigned {
            signatureCallbacks.register(commandId, callback: whenSigned)
        }
        
        // Make sure "NC" subscription is active
        req(RM.getNCResponses(pubkey: keys.publicKeyHex, bunkerPubkey: account.ncRemoteSignerPubkey, subscriptionId: "NC"), activeSubscriptionId: "NC")
        
        // Send message to nsecBunker
        ConnectionPool.shared.sendMessage(
            NosturClientMessage(
                clientMessage: NostrEssentials.ClientMessage(type: .EVENT),
                onlyForNCRelay: true,
                relayType: .READ,
                nEvent: signedReq
            ),
            accountPubkey: account.publicKey
        )
    }
    
    
    public func describe() {
        guard let account = Thread.isMainThread ? account : account?.toBG() else { return }
        
        // account does not have a .privateKey, but because isNC=true it will look up in NIP46SecretManager for a session private key and use that instead
        guard let sessionPrivateKey = account.privateKey else { return }
        guard let keys = try? Keys(privateKeyHex: sessionPrivateKey) else { return }
            
        let commandId = "describe-\(UUID().uuidString)"
        let request = NCRequest(id: commandId, method: "describe", params: [])
        let encoder = JSONEncoder()
        
        guard let requestJsonData = try? encoder.encode(request) else { return }
        
        guard let requestJsonString = String(data: requestJsonData, encoding: .utf8) else { return }
        
        var ncReq = NEvent(content: requestJsonString)
        ncReq.kind = .ncMessage
        ncReq.tags.append(NostrTag(["p", account.ncRemoteSignerPubkey]))
        
#if DEBUG
        L.og.debug("🏰 ncReq (unencrypted): \(ncReq.eventJson())")
#endif
        
        guard let encrypted = Keys.encryptDirectMessageContent44(withPrivatekey: keys.privateKeyHex, pubkey: account.ncRemoteSignerPubkey, content: ncReq.content) else {
#if DEBUG
            L.og.error("🏰🔴🔴 Could not encrypt content")
#endif
            return
        }
        
        ncReq.content = encrypted
        
        guard let signedReq = try? ncReq.sign(keys) else { return }
      
#if DEBUG
        L.og.debug("🏰 ncReqSigned (encrypted): \(signedReq.wrappedEventJson())")
#endif
        
        // Make sure "NC" subscription is active
        req(RM.getNCResponses(pubkey: keys.publicKeyHex, bunkerPubkey: account.ncRemoteSignerPubkey, subscriptionId: "NC"), activeSubscriptionId: "NC")
        
        // Send message to nsecBunker
        ConnectionPool.shared.sendMessage(
            NosturClientMessage(
                clientMessage: NostrEssentials.ClientMessage(type: .EVENT),
                onlyForNCRelay: true,
                relayType: .READ,
                nEvent: signedReq
            ),
            accountPubkey: account.publicKey
        )
    }
    
    public func getPublicKey() {
        guard let account = Thread.isMainThread ? account : account?.toBG() else { return }
        
        // account does not have a .privateKey, but because isNC=true it will look up in NIP46SecretManager for a session private key and use that instead
        guard let sessionPrivateKey = account.privateKey else { return }
        guard let keys = try? Keys(privateKeyHex: sessionPrivateKey) else { return }
            
        let commandId = "get_public_key-\(UUID().uuidString)"
        let request = NCRequest(id: commandId, method: "get_public_key", params: [])
        let encoder = JSONEncoder()
        
        guard let requestJsonData = try? encoder.encode(request) else { return }
        
        guard let requestJsonString = String(data: requestJsonData, encoding: .utf8) else { return }
        
        var ncReq = NEvent(content: requestJsonString)
        ncReq.kind = .ncMessage
        ncReq.tags.append(NostrTag(["p", account.ncRemoteSignerPubkey]))

#if DEBUG
        L.og.debug("🏰 ncReq (unencrypted): \(ncReq.eventJson())")
#endif
        
        guard let encrypted = Keys.encryptDirectMessageContent44(withPrivatekey: keys.privateKeyHex, pubkey: account.ncRemoteSignerPubkey, content: ncReq.content) else {
#if DEBUG
            L.og.error("🏰🔴🔴 Could not encrypt content")
#endif
            return
        }
        
        ncReq.content = encrypted
        
        guard let signedReq = try? ncReq.sign(keys) else { return }
        
#if DEBUG
        L.og.debug("🏰 ncReqSigned (encrypted): \(signedReq.wrappedEventJson())")
#endif
        
        // Make sure "NC" subscription is active
        req(RM.getNCResponses(pubkey: keys.publicKeyHex, bunkerPubkey: account.ncRemoteSignerPubkey, subscriptionId: "NC"), activeSubscriptionId: "NC")
        
        // Send message to nsecBunker
        ConnectionPool.shared.sendMessage(
            NosturClientMessage(
                clientMessage: NostrEssentials.ClientMessage(type: .EVENT),
                onlyForNCRelay: true,
                relayType: .READ,
                nEvent: signedReq
            ),
            accountPubkey: account.publicKey
        )
    }

    // Best-effort NIP-46 logout: tells the remote signer to tear down this client's pairing.
    // Per NIP-46 the client should delete its client keypair on logout; callers delete the session
    // keypair (NIP46SecretManager) after calling this. Signers (Clave/Spectr) auto-allow logout (no
    // user prompt) and treat it as a no-op when there is no live session, so it is always safe to send.
    public func logout(usingAccount: CloudAccount? = nil) {
        guard let account = (usingAccount ?? (Thread.isMainThread ? account : account?.toBG())) else { return }
        guard account.isNC else { return }

        // account does not have a .privateKey, but because isNC=true it will look up in NIP46SecretManager for a session private key and use that instead
        guard let sessionPrivateKey = account.privateKey else { return }
        guard let keys = try? Keys(privateKeyHex: sessionPrivateKey) else { return }

        let ncRemoteSignerPubkey = account.ncRemoteSignerPubkey
        let ncRelay = account.ncRelay

        // Make sure we have a live connection to the signer's relay, otherwise the logout event has
        // nowhere to go (e.g. logging out a remote-signer account that isn't the active one).
        if !ncRelay.isEmpty {
            Task { @MainActor in
                self.connectToBunker(sessionPublicKey: ncRemoteSignerPubkey, relay: ncRelay)
            }
        }

        let commandId = "logout-\(UUID().uuidString)"
        let request = NCRequest(id: commandId, method: "logout", params: [])
        let encoder = JSONEncoder()

        guard let requestJsonData = try? encoder.encode(request) else { return }

        guard let requestJsonString = String(data: requestJsonData, encoding: .utf8) else { return }

        var ncReq = NEvent(content: requestJsonString)
        ncReq.kind = .ncMessage
        ncReq.tags.append(NostrTag(["p", ncRemoteSignerPubkey]))

        guard let encrypted = Keys.encryptDirectMessageContent44(withPrivatekey: keys.privateKeyHex, pubkey: ncRemoteSignerPubkey, content: ncReq.content) else {
#if DEBUG
            L.og.error("🏰🔴🔴 Could not encrypt content for logout")
#endif
            return
        }

        ncReq.content = encrypted

        guard let signedReq = try? ncReq.sign(keys) else { return }

        // Send message to remote signer
        ConnectionPool.shared.sendMessage(
            NosturClientMessage(
                clientMessage: NostrEssentials.ClientMessage(type: .EVENT),
                onlyForNCRelay: true,
                relayType: .READ,
                nEvent: signedReq
            ),
            accountPubkey: account.publicKey
        )
    }

    private func handleSignedEvent(eventString: String) {
#if DEBUG
        L.og.info("🏰 Remote Signer signed event received, ready to publish: \(eventString)")
#endif
        let accountPubkey = parsePubkey(eventString)
        
        ConnectionPool.shared.sendMessage(
            NosturClientMessage(
                clientMessage: NostrEssentials.ClientMessage(type: .EVENT),
                relayType: .WRITE,
                message: "[\"EVENT\",\(eventString)"
            ),
            accountPubkey: accountPubkey
        ) // TODO: Outbox needs to know p's for inbox relays?
    }
    
    enum STATE: Int {
        case disconnected = 0
        case connecting = 1
        case connected = 2
        case error = 3
    }
}

func parsePubkey(_ eventString:String) -> String? {
    guard let dataFromString = eventString.data(using: .utf8, allowLossyConversion: false) else {
        return nil
    }
    let decoder = JSONDecoder()
    if let mMessage = try? decoder.decode(MinimalMessage.self, from: dataFromString) {
        return mMessage.pubkey
    }
    return nil
}


public func batchSignEvents(_ eventsToSign: [NEvent], account: CloudAccount, onFinish: @escaping ([String: NEvent]) -> Void) {
    var signedEvents: [String: NEvent] = [:]
    
    Task { @MainActor in
        if account.isNC {
            for event in eventsToSign {
                RemoteSignerManager.shared.requestSignature(forEvent: event, usingAccount: account) { signedEvent in
                    signedEvents[signedEvent.id] = signedEvent
                    
                    if signedEvents.count == eventsToSign.count {
                        onFinish(signedEvents)
                    }
                }
            }
        }
        else {
            guard let pk = account.privateKey, let keys = try? NostrEssentials.Keys(privateKeyHex: pk) else {
                sendNotification(.anyStatus, ("Problem with account/key", "APP_NOTICE"))
                return
            }
            for var event in eventsToSign {
                if let signedEvent = try? event.sign(keys) {
                    signedEvents[signedEvent.id] = signedEvent
                }
            }
            
            onFinish(signedEvents)
        }
    }
}
