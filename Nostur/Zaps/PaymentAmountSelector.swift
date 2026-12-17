//
//  PaymentAmountSelector.swift
//  Nostur
//
//  Created by Fabian Lachman on 13/02/2023.
//

import SwiftUI

struct PaymentAmountSelector: View {
    private let paymentInfo: PaymentInfo
    
    init(paymentInfo: PaymentInfo) {
        self.paymentInfo = paymentInfo
    }
    
    private func amountSelected(customZap: CustomZap) {
        let amount = customZap.amount
        let zapMessage = customZap.publicNote
        
        // Fix: #0    (null) in Swift runtime failure: Double value cannot be converted to UInt64 because the result would be greater than UInt64.max ()
        guard (amount * 1000) <= Double(UInt64.max) else {
            L.og.error("🔴🔴 amount too large \(amount)")
            DispatchQueue.main.async {
                sendNotification(.anyStatus, ("Problem with amount", "APP_NOTICE"))
            }
            return
        }
        
        guard let account = account() else { return }
        guard let anyLud = paymentInfo.nrContact?.anyLud, anyLud == true else { return }
        let pubkey = paymentInfo.nrContact!.pubkey
        let eventId = (paymentInfo.nrPost?.id ?? paymentInfo.zapEtag) ?? nil
        let aTag = paymentInfo.zapAtag ?? nil

        if let strikeLocation = paymentInfo.strikeLocation {
            sendNotification(.lightningStrike, LightningStrike(location: strikeLocation, amount: amount, sideStrikeWidth: paymentInfo.sideStrikeWidth))
            SoundManager.shared.playThunderzap()
        }
        ViewUpdates.shared.zapStateChanged.send(ZapStateChange(pubkey: pubkey, eTag: eventId, aTag: aTag, zapState: .initiated))

        // Try to use NIP-65 kind 10002 relays first
        let relays = if !account.accountRelays.filter({ $0.write }).isEmpty {
            account.accountRelays.filter({ $0.write }).map({ $0.url })
        } else { // else fall back to app confired relays
            ConnectionPool.shared.connections.values
                .filter {  // don't inculude localhost / 127.0.x.x / ws:// (non-wss)
                    !$0.relayData.url.contains("//localhost") && !$0.relayData.url.contains("ws:/") && !$0.relayData.url.contains("s:/127.0") && $0.relayData.url != "local"
                }
                .filter { $0.relayData.write && !$0.isNWC }
                .map { $0.url }
        }
        
        let isNC = account.isNC
        
        if (paymentInfo.supportsZap) {
            do {
                if customZap.privateZap {
                    guard !isNC else {
                        DispatchQueue.main.async {
                            sendNotification(.anyStatus, ("Private zaps require local signing key", "APP_NOTICE"))
                        }
                        return
                    }
                    guard let accountPrivateKey = account.privateKey else {
                        DispatchQueue.main.async {
                            sendNotification(.anyStatus, ("Private zaps require local signing key", "APP_NOTICE"))
                        }
                        return
                    }
                    
                    guard let signedZapRequestNote = privateZapRequest(
                        forPubkey: pubkey,
                        senderPrivateKey: customZap.anonymousZap ? nil : accountPrivateKey,
                        senderPubkey: account.publicKey,
                        andEvent: eventId,
                        andATag: aTag,
                        withMessage: zapMessage,
                        relays: relays
                    ) else {
                        DispatchQueue.main.async {
                            sendNotification(.anyStatus, ("Could not create private zap request", "APP_NOTICE"))
                        }
                        return
                    }
                    
                    if paymentInfo.withPending, let aTag = paymentInfo.zapAtag {
                        DispatchQueue.main.async {
                            sendNotification(.receivedPendingZap,
                                             NRChatPendingZap(
                                                id: signedZapRequestNote.id,
                                                pubkey: signedZapRequestNote.publicKey,
                                                createdAt: Date(timeIntervalSince1970: Double(signedZapRequestNote.createdAt.timestamp)),
                                                aTag: aTag,
                                                amount: Int64(amount),
                                                nxEvent: NXEvent(pubkey: signedZapRequestNote.publicKey, kind: 9734),
                                                content: NRContentElementBuilder.shared.buildElements(input: zapMessage, fastTags: signedZapRequestNote.fastTags, primaryColor: Themes.default.theme.primary).0,
                                                via: via(signedZapRequestNote)
                                             ))
                        }
                    }
                    
                    Task {
                        await requestInvoice(amount: amount, zapRequestNote: signedZapRequestNote)
                    }
                    return
                }
                
                var zapRequestNote = zapRequest(forPubkey: pubkey, andEvent: eventId, andATag: aTag, withMessage: zapMessage, relays: relays)
                
                zapRequestNote.publicKey = account.publicKey
                if (SettingsStore.shared.postUserAgentEnabled && !SettingsStore.shared.excludedUserAgentPubkeys.contains(zapRequestNote.publicKey)) {
                    zapRequestNote.tags.append(NostrTag(["client", NIP89_APP_NAME, NIP89_APP_REFERENCE]))
                }
                
                if isNC {
                    RemoteSignerManager.shared.requestSignature(forEvent: zapRequestNote, usingAccount: account, whenSigned: { signedZapRequestNote in
                        Task {
                            
                            if paymentInfo.withPending, let aTag = paymentInfo.zapAtag {
                                DispatchQueue.main.async {
                                    sendNotification(.receivedPendingZap,
                                                     NRChatPendingZap(
                                                        id: signedZapRequestNote.id,
                                                        pubkey: signedZapRequestNote.publicKey,
                                                        createdAt: Date(timeIntervalSince1970: Double(signedZapRequestNote.createdAt.timestamp)),
                                                        aTag: aTag,
                                                        amount: Int64(amount),
                                                        nxEvent: NXEvent(pubkey: signedZapRequestNote.publicKey, kind: 9734),
                                                        content: NRContentElementBuilder.shared.buildElements(input: signedZapRequestNote.content, fastTags: signedZapRequestNote.fastTags, primaryColor: Themes.default.theme.primary).0,
                                                        via: via(zapRequestNote)
                                                     )
                                    )
                                }
                            }
                            
                            await requestInvoice(amount: amount, zapRequestNote: signedZapRequestNote)
                        }
                        
                    })
                }
                else {
                    let signedZapRequestNote = try account.signEvent(zapRequestNote)
                    
                    if paymentInfo.withPending, let aTag = paymentInfo.zapAtag {
                        DispatchQueue.main.async {
                            sendNotification(.receivedPendingZap,
                                             NRChatPendingZap(
                                                id: signedZapRequestNote.id,
                                                pubkey: signedZapRequestNote.publicKey,
                                                createdAt: Date(timeIntervalSince1970: Double(signedZapRequestNote.createdAt.timestamp)), aTag: aTag,
                                                amount: Int64(amount),
                                                nxEvent: NXEvent(pubkey: signedZapRequestNote.publicKey, kind: 9734), content: [],
                                                via: via(zapRequestNote)
                                             ))
                        }
                    }
                    
                    Task {
                        await requestInvoice(amount: amount, zapRequestNote: signedZapRequestNote)
                    }
                }
            }
            catch {
                sendNotification(.anyStatus, (String(localized: "Could not sign the zap request"), "APP_NOTICE"))
            }
        }
        else {
            Task {
                await requestInvoice(amount: amount)
            }
        }
    }

    // The amount sheet dismisses immediately, before the invoice arrives.
    @MainActor
    private func requestInvoice(amount: Double, zapRequestNote: NEvent? = nil) async {
        let response = try? await LUD16.getInvoice(url: paymentInfo.callback, amount: UInt64(amount * 1000), zapRequestNote: zapRequestNote)
        guard let invoice = response?.pr?.trimmingCharacters(in: .whitespacesAndNewlines), !invoice.isEmpty else {
            sendNotification(.anyStatus, (String(localized: "Could not fetch a Lightning invoice"), "APP_NOTICE"))
            return
        }

        if SettingsStore.shared.nwcReady {
            if !nwcSendPayInvoiceRequest(invoice) {
                sendNotification(.anyStatus, (String(localized: "There was a problem, could not send sats"), "APP_NOTICE"))
            }
            return
        }

        let wallet = SettingsStore.shared.defaultLightningWallet
        guard let url = URL(string: wallet.scheme + invoice), await UIApplication.shared.open(url) else {
            let message = wallet.scheme == "lightning:"
                ? String(localized: "Could not open a Lightning wallet")
                : String(localized: "Could not open \(wallet.name) for this invoice")
            sendNotification(.anyStatus, (message, "APP_NOTICE"))
            return
        }
    }

    var body: some View {
        VStack {
            ZapCustomizerSheet(name: (paymentInfo.nrPost?.anyName ?? paymentInfo.nrContact?.anyName) ?? "", supportsZap: paymentInfo.supportsZap, sendAction: { customZap in
                amountSelected(customZap: customZap)
            })
        }
    }
    
}

struct PaymentAmountSelector_Previews: PreviewProvider {
    static var previews: some View {
        let paymentInfo = PaymentInfo(min: 21, max: 1000000, callback: "", supportsZap: true)
        PreviewContainer {
            PaymentAmountSelector(paymentInfo: paymentInfo)
        }
    }
}

func mapLinearToExponential(value: Float, min: Float, max: Float, exponent: Float = 3) -> Float {
//    let exponent: Float = 3 // You can adjust this value to change the sensitivity

    let normalizedValue = (value - min) / (max - min)
    let exponentialValue = pow(normalizedValue, exponent)
    return min + (max - min) * exponentialValue
}

func mapExponentialToLinear(value: Float, min: Float, max: Float, exponent: Float = 3) -> Float {
    let normalizedValue = (value - min) / (max - min)
    let linearValue = pow(normalizedValue, 1/exponent)
    return min + (max - min) * linearValue
}
