//
//  SettingsStore.swift
//  Nostur
//
//  Created by Fabian Lachman on 23/02/2023.
//

import Foundation
import SwiftUI
import Combine

final class SettingsStore: ObservableObject {
    
    public static let shared = SettingsStore()
    static let deviceDefaultFiatCurrency = "__device_default__"
    
    public enum Keys {
        static let lastMaintenanceTimestamp:String = "last_maintenance_timestamp"
        
        static let isSignatureVerificationEnabled:String = "signature_verification_enabled"
        static let replaceNsecWithHunter2:String = "replace_nsec_with_hunter2"
        
        static let defaultZapAmount:String = "default_zap_amount"
        static let showFiat:String = "show_fiat"
        static let preferredFiatCurrency:String = "preferred_fiat_currency"
        static let defaultLightningWallet:String = "default_lightning_wallet"
//        static let hideEmojisInNames:String = "hide_emojis_in_names"
        static let hideBadges:String = "hide_badges"
        static let autoDownloadFrom:String = "autodownload_from"
        static let thunderzapLevel:String = "thunderzap_level"
        static let restrictAutoDownload:String = "restrict_autodownload"
        static let animatedPFPenabled:String = "animated_pfp_enabled"
        static let rowFooterEnabled:String = "row_footer_enabled"
        static let enableLiveEvents:String = "enable_live_events"
        static let autoScroll:String = "autoscroll"
        static let statusBubble:String = "statusBubble"
        static let fullWidthImages:String = "full_width_images"
        static let nestedRepliesEnabled:String = "nested_replies_enabled"
        static let defaultMediaUploadService:String = "media_upload_service"
        static let activeNWCconnectionId:String = "active_nwc_connection_id"
        static let fetchCounts:String = "fetch_counts"
        static let includeSharedFrom:String = "include_shared_from"
        
        static let webOfTrustLevel:String = "web_of_trust_level"
        static let autoHideBars:String = "auto_hide_bars"
        static let lowDataMode:String = "low_data_mode"
        static let footerButtons:String = "footer_buttons"
        
        static let nwcShowBalance:String = "nwc_show_balance"
        static let appWideSeenTracker:String = "app_wide_seen_tracker"
        static let appWideSeenTrackeriCloud:String = "app_wide_seen_tracker_icloud"
        static let mainWoTaccountPubkey:String = "main_wot_account_pubkey"
        
        static let postUserAgentEnabled:String = "post_user_agent_enabled"
        static let displayUserAgentEnabled:String = "display_user_agent_enabled"
        static let excludedUserAgentPubkeys:String = "excluded_user_agent_pubkeys"
        
        static let receiveLocalNotifications:String = "receive_local_notifications"
        static let receiveLocalNotificationsLimitToFollows:String = "receive_local_notifications_limit_to_follows"
        
        static let followRelayHints:String = "follow_relay_hints"
        static let enableOutboxRelays:String = "outbox_enabled"
        static let enableVPNdetection:String = "vpn_detection_enabled"
        static let enableOutboxPreview:String = "outbox_preview_enabled"
        
        static let proMode:String = "nostur_pro_mode"
        /// Mac Catalyst only: in-app post/UI text size (see `MacTextSizeOption`).
        static let macTextSize:String = "mac_text_size"
        
        static let blossomServerList:String = "blossom_server_list"
    }
    
    /// Discrete text size choices for Mac Catalyst (system Dynamic Type is unreliable there).
    public enum MacTextSizeOption: String, CaseIterable, Identifiable {
        case standard
        case large
        case extraLarge
        case huge
        
        public var id: String { rawValue }
        
        public var scale: CGFloat {
            switch self {
            case .standard: return 1.0
            case .large: return 1.15
            case .extraLarge: return 1.3
            case .huge: return 1.5
            }
        }
        
        public var dynamicTypeSize: DynamicTypeSize {
            switch self {
            case .standard: return .large
            case .large: return .xLarge
            case .extraLarge: return .xxLarge
            case .huge: return .xxxLarge
            }
        }
        
        public var label: String {
            switch self {
            case .standard:
                return String(localized: "Default", comment: "Mac text size setting: default size")
            case .large:
                return String(localized: "Large", comment: "Mac text size setting: large")
            case .extraLarge:
                return String(localized: "Extra Large", comment: "Mac text size setting: extra large")
            case .huge:
                return String(localized: "Huge", comment: "Mac text size setting: huge")
            }
        }
    }

//    private let cancellable: Cancellable
    private let defaults: UserDefaults

    let objectWillChange = PassthroughSubject<Void, Never>()
    
    enum WebOfTrustLevel: String {
        case off = "WOT_OFF"
        case on = "WOT_NORMAL" // Keep the stored value so existing "Normal" users stay on
        
        /// Maps the removed "strict" setting (and any unknown value) to on.
        static func normalized(_ raw: String?) -> String {
            raw == off.rawValue ? off.rawValue : on.rawValue
        }
    }
    
    public static let walletOptions:[LightningWallet] = [
        LightningWallet(name: "none", scheme: "lightning:"),
        LightningWallet(name: "Alby Go", scheme: "alby:"),
        LightningWallet(name: "BlueWallet", scheme: "bluewallet:lightning:"), // https://github.com/BlueWallet/BlueWallet/wiki/Deeplinking
        LightningWallet(name: "Breez", scheme: "breez:lightning:"), // https://github.com/breez/breezmobile/issues/300
        LightningWallet(name: "Cash App", scheme: "https://cash.app/launch/lightning/"),
        LightningWallet(name: "Glow (Breez)", scheme: "glow:"), // https://github.com/breez/glow-web/blob/74a77a8147575dc408fae5c761dbb203cc0bc608/src/utils/deepLink.test.ts#L25-L29
        LightningWallet(name: "Muun", scheme: "muun:"),
        LightningWallet(name: "Phoenix", scheme: "phoenix:lightning:"),
        LightningWallet(name: "Strike", scheme: "strike:"),
        LightningWallet(name: "Wallet of Satoshi", scheme: "walletofsatoshi:lightning:"), // guessed. must check if works
        LightningWallet(name: "Zebedee", scheme: "zebedee:lightning:"), // https://documentation.zebedee.io/docs/zbd-app-uri-schemes/
        LightningWallet(name: "Zeus", scheme: "zeusln:lightning:"), // https://github.com/ZeusLN/zeus/blob/b0d129114390d8c6f56904e6c7a7404ca09a80f5/ios/zeus/Info.plist#LL42C5-L42C27
        LightningWallet(name: "Alby (Nostr Wallet Connect)", scheme: "nostur:nwc:alby:"), // NWC
        LightningWallet(name: "Custom Nostr Wallet Connect...", scheme: "nostur:nwc:custom:") // CUSTOM NWC
    ]
    
    public static let mediaUploadServiceOptions:[MediaUploadService] = [

        MediaUploadService(name: "nostrcheck.me", request: { imageData, usePNG in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            let url = URL(string: "https://localhost")!
            var request = URLRequest(url: url)
            return request
        }, urlFromResponse: { (data, response, _) in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            return "https://localhost"
        }),
        
        MediaUploadService(name: "nostr.build", request: { imageData, usePNG in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            let url = URL(string: "https://localhost")!
            var request = URLRequest(url: url)
            return request
        }, urlFromResponse: { (data, response, _) in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            return "https://localhost"
        }),

        MediaUploadService(name: NIP96_LABEL, request: { imageData, usePNG in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            let url = URL(string: "https://localhost")!
            var request = URLRequest(url: url)
            return request
        }, urlFromResponse: { (data, response, _) in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            return "https://localhost"
        }),
        
        MediaUploadService(name: BLOSSOM_LABEL, request: { imageData, usePNG in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            let url = URL(string: "https://localhost")!
            var request = URLRequest(url: url)
            return request
        }, urlFromResponse: { (data, response, _) in
            // Dummy function body just to be compatible with MediaUploadService
            // We only need .name for the Picker in Settings, handle actual implementation with NostrEssentials Nip96Uploader
            return "https://localhost"
        })
        
    ]
    
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        
        defaults.register(defaults: [
            Keys.lastMaintenanceTimestamp: 0,
            Keys.replaceNsecWithHunter2: true,
            Keys.defaultZapAmount: 21,
            Keys.showFiat: true,
            Keys.preferredFiatCurrency: Self.deviceDefaultFiatCurrency,
//            Keys.hideEmojisInNames: false,
            Keys.hideBadges: false,
            Keys.autoDownloadFrom: AutodownloadLevel.onlyWoT.rawValue,
            Keys.thunderzapLevel: ThunderzapLevel.normal.rawValue,
            Keys.restrictAutoDownload: false,
            Keys.defaultLightningWallet: SettingsStore.walletOptions.first!.id,
            Keys.animatedPFPenabled: false,
            Keys.rowFooterEnabled: true,
            Keys.enableLiveEvents: true,
            Keys.autoScroll: false,
            Keys.fullWidthImages: true,
            Keys.nestedRepliesEnabled: true,
            Keys.defaultMediaUploadService: "nostr.build",
            Keys.statusBubble: false,
            Keys.activeNWCconnectionId: "",
            Keys.fetchCounts: true,
            Keys.webOfTrustLevel: WebOfTrustLevel.on.rawValue,
            Keys.includeSharedFrom: true,
            Keys.autoHideBars: false,
            Keys.isSignatureVerificationEnabled: true,
            Keys.lowDataMode: false,
            Keys.nwcShowBalance: false,
            Keys.footerButtons: "💬🔄+⚡️🔖",
            Keys.appWideSeenTracker: true,
            Keys.appWideSeenTrackeriCloud: true,
            Keys.mainWoTaccountPubkey: "",
            Keys.postUserAgentEnabled: true,
            Keys.displayUserAgentEnabled: false,
            Keys.excludedUserAgentPubkeys: "",
            Keys.receiveLocalNotifications: true,
            Keys.receiveLocalNotificationsLimitToFollows: false,
            Keys.followRelayHints: true,
            Keys.enableOutboxRelays: true,
            Keys.enableOutboxPreview: false,
            Keys.enableVPNdetection: false,
            Keys.macTextSize: MacTextSizeOption.standard.rawValue,
            Keys.blossomServerList: []
        ])

        // Don't use this anymore because re-renders too much, like when moving window on macOS
        // Manually call objectWillChange.send() now for changes that need screen updates
//        cancellable = NotificationCenter.default
//            .publisher(for: UserDefaults.didChangeNotification)
//            .print("UserDefaults.didChangeNotificatio")
//            .map { _ in () }
//            .subscribe(objectWillChange)
        
        // TODO: Refactor settings, better use all properties on SettingsStore directly instead of (slower) defaults.bool()
        // for now only a few that we need right now:
        _enableOutboxRelays = defaults.bool(forKey: Keys.enableOutboxRelays)
        _enableOutboxPreview = defaults.bool(forKey: Keys.enableOutboxPreview)
        _enableVPNdetection = defaults.bool(forKey: Keys.enableVPNdetection)
        _macTextSize = defaults.string(forKey: Keys.macTextSize) ?? MacTextSizeOption.standard.rawValue
        _animatedPFPenabledCache = defaults.bool(forKey: Keys.animatedPFPenabled)
        _showFiat = defaults.bool(forKey: Keys.showFiat)
        _lowDataModeCache = defaults.bool(forKey: Keys.lowDataMode)
        _rowFooterEnabled = defaults.bool(forKey: Keys.rowFooterEnabled)
        _displayUserAgentEnabled = defaults.bool(forKey: Keys.displayUserAgentEnabled)
        _restrictAutoDownload = defaults.bool(forKey: Keys.restrictAutoDownload)
        _autoDownloadFrom = defaults.string(forKey: Keys.autoDownloadFrom) ?? AutodownloadLevel.onlyWoT.rawValue
        _fullWidthImages = defaults.bool(forKey: Keys.fullWidthImages)
        _nestedRepliesEnabled = defaults.bool(forKey: Keys.nestedRepliesEnabled)
        _footerButtons = defaults.string(forKey: Keys.footerButtons) ?? "💬🔄+🔖"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            ViewModelCache.shared.footerButtons = self._footerButtons
        }
        _fetchCounts = defaults.bool(forKey: Keys.fetchCounts)
        _appWideSeenTracker = defaults.bool(forKey: Keys.appWideSeenTracker)
        _appWideSeenTrackeriCloud = defaults.bool(forKey: Keys.appWideSeenTrackeriCloud)
        _mainWoTaccountPubkey = defaults.string(forKey: Keys.mainWoTaccountPubkey) ?? ""
        Self.setSharedBlossomServerList(defaults.array(forKey: Keys.blossomServerList) as? [String] ?? [])
        Self.setSharedPostUserAgentState(
            enabled: defaults.bool(forKey: Keys.postUserAgentEnabled),
            excludedPubkeys: Set((defaults.string(forKey: Keys.excludedUserAgentPubkeys) ?? "").components(separatedBy: " "))
        )
        
        // Removed "strict" (follows-only). Anyone still on that setting gets the remaining on mode.
        if defaults.string(forKey: Keys.webOfTrustLevel) == "WOT_STRICT" {
            defaults.set(WebOfTrustLevel.on.rawValue, forKey: Keys.webOfTrustLevel)
        }
        
        // optimize
        self.updateNWCreadyCache()
    }
    
    var defaultMediaUploadService: MediaUploadService {
        get {
            return defaults.string(forKey: Keys.defaultMediaUploadService)
                .flatMap { id in
                    SettingsStore.mediaUploadServiceOptions.first(where: { service in
                        return service.id == id
                    })
                } ?? SettingsStore.mediaUploadServiceOptions.first!
        }

        set {
            defaults.set(newValue.id, forKey: Keys.defaultMediaUploadService); objectWillChange.send()
        }
    }
    
    var lastMaintenanceTimestamp: Int {
        set { defaults.set(newValue, forKey: Keys.lastMaintenanceTimestamp) }
        get { defaults.integer(forKey: Keys.lastMaintenanceTimestamp) }
    }
    
    var hideBadges: Bool {
        set { defaults.set(newValue, forKey: Keys.hideBadges); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.hideBadges) }
    }
    
    var includeSharedFrom: Bool {
        set { defaults.set(newValue, forKey: Keys.includeSharedFrom); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.includeSharedFrom) }
    }
    
    var postUserAgentEnabled: Bool {
        set {
            defaults.set(newValue, forKey: Keys.postUserAgentEnabled)
            Self.setSharedPostUserAgentState(enabled: newValue, excludedPubkeys: excludedUserAgentPubkeys)
            objectWillChange.send()
        }
        get { defaults.bool(forKey: Keys.postUserAgentEnabled) }
    }

    var statusBubble: Bool {
        set { defaults.set(newValue, forKey: Keys.statusBubble); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.statusBubble) }
    }
    
    var enableLiveEvents: Bool {
        set { defaults.set(newValue, forKey: Keys.enableLiveEvents); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.enableLiveEvents) }
    }
    
    var autoScroll: Bool {
        set { defaults.set(newValue, forKey: Keys.autoScroll); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.autoScroll) }
    }
    
    var nwcShowBalance: Bool {
        set { defaults.set(newValue, forKey: Keys.nwcShowBalance); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.nwcShowBalance) }
    }

//    var hideEmojisInNames: Bool {
//        set { defaults.set(newValue, forKey: Keys.hideEmojisInNames); objectWillChange.send() }
//        get { defaults.bool(forKey: Keys.hideEmojisInNames) }
//    }
    
    var isSignatureVerificationEnabled: Bool {
        set { 
            defaults.set(newValue, forKey: Keys.isSignatureVerificationEnabled)
            bg().perform {
                MessageParser.shared.isSignatureVerificationEnabled = newValue
            }
        }
        get { defaults.bool(forKey: Keys.isSignatureVerificationEnabled) }
    }
    
    var replaceNsecWithHunter2Enabled: Bool {
        set { defaults.set(newValue, forKey: Keys.replaceNsecWithHunter2) }
        get { defaults.bool(forKey: Keys.replaceNsecWithHunter2) }
    }
    
    // Updated from the root scene, never from a sheet or a compact Pro column.
    private(set) var phoneIsExpanded = false
    private(set) var phoneHasExpanded = false

    func updatePhoneLayout(isExpanded: Bool) {
        let hasExpanded = phoneHasExpanded || isExpanded
        let enableDefaultProMode = isExpanded && defaults.object(forKey: Keys.proMode) == nil
        guard phoneIsExpanded != isExpanded || phoneHasExpanded != hasExpanded || enableDefaultProMode else { return }
        // This store uses a custom publisher; @Published does not send through it.
        objectWillChange.send()
        phoneIsExpanded = isExpanded
        phoneHasExpanded = hasExpanded
        if enableDefaultProMode {
            // An absent preference means no choice yet. Never override a saved opt-out.
            defaults.set(true, forKey: Keys.proMode)
        }
    }

    var usesProColumns: Bool {
        proMode && (IS_CATALYST || phoneIsExpanded)
    }

    var proMode: Bool {
        set { objectWillChange.send(); defaults.set(newValue, forKey: Keys.proMode) }
        get { defaults.object(forKey: Keys.proMode) as? Bool ?? IS_CATALYST }
    }
    
    /// Mac Catalyst only. Changes update fonts and notify the UI to reparse post text.
    public var macTextSize: String {
        set {
            let value = MacTextSizeOption(rawValue: newValue)?.rawValue ?? MacTextSizeOption.standard.rawValue
            guard value != _macTextSize else { return }
            _macTextSize = value
            defaults.set(value, forKey: Keys.macTextSize)
            objectWillChange.send()
            if IS_CATALYST {
                NRTextParser.shared.refreshFontsForTextSize()
                sendNotification(.dynamicTextChanged)
            }
        }
        get { _macTextSize }
    }
    
    private var _macTextSize: String = MacTextSizeOption.standard.rawValue
    
    public var macTextSizeOption: MacTextSizeOption {
        get { MacTextSizeOption(rawValue: macTextSize) ?? .standard }
        set { macTextSize = newValue.rawValue }
    }
    
    /// Multiplier applied to post body fonts. Always `1.0` off Mac Catalyst.
    public var textSizeScale: CGFloat {
        guard IS_CATALYST else { return 1.0 }
        return macTextSizeOption.scale
    }

    var defaultZapAmount: Double {
        set { objectWillChange.send(); defaults.set(newValue, forKey: Keys.defaultZapAmount) }
        get { defaults.double(forKey: Keys.defaultZapAmount) }
    }
    
    var activeNWCconnectionId: String {
        set {
            objectWillChange.send();
            defaults.set(newValue, forKey: Keys.activeNWCconnectionId)
            updateNWCreadyCache()
        }
        get { defaults.string(forKey: Keys.activeNWCconnectionId) ?? "" }
    }
    
    var excludedUserAgentPubkeys: Set<String> {
        set {
            objectWillChange.send();
            defaults.set(newValue.joined(separator: " "), forKey: Keys.excludedUserAgentPubkeys)
            Self.setSharedPostUserAgentState(enabled: postUserAgentEnabled, excludedPubkeys: newValue)
        }
        get {
            guard let pubkeys = defaults.string(forKey: Keys.excludedUserAgentPubkeys) else { return [] }
            return Set(pubkeys.components(separatedBy: " "))
        }
    }

    var autoHideBars: Bool {
        set { defaults.set(newValue, forKey: Keys.autoHideBars); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.autoHideBars) }
    }

    var defaultLightningWallet: LightningWallet {
        get {
            return defaults.string(forKey: Keys.defaultLightningWallet)
                .flatMap { id in
                    SettingsStore.walletOptions.first(where: { wallet in
                        return wallet.id == id
                    })
                } ?? SettingsStore.walletOptions.first!
        }

        set {
            objectWillChange.send()
            defaults.set(newValue.id, forKey: Keys.defaultLightningWallet);
            updateNWCreadyCache()
        }
    }
    
    var receiveLocalNotifications: Bool {
        set { defaults.set(newValue, forKey: Keys.receiveLocalNotifications); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.receiveLocalNotifications) }
    }    
    
    var receiveLocalNotificationsLimitToFollows: Bool {
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.receiveLocalNotificationsLimitToFollows);
        }
        get { defaults.bool(forKey: Keys.receiveLocalNotificationsLimitToFollows) }
    }
    
    var thunderzapLevel: String {
        set {
            objectWillChange.send();
            defaults.set(newValue, forKey: Keys.thunderzapLevel)
        }
        get { defaults.string(forKey: Keys.thunderzapLevel) ?? ThunderzapLevel.normal.rawValue }
    }
    
    var followRelayHints: Bool {
        set { defaults.set(newValue, forKey: Keys.followRelayHints); objectWillChange.send() }
        get { defaults.bool(forKey: Keys.followRelayHints) }
    }
    
    // MARK: -- SPECIAL HANDLING FOR PERFORMANCE ON EVERYTHING BELOW:
    
    public var enableOutboxRelays: Bool {
        set {
            objectWillChange.send()
            _enableOutboxRelays = newValue
            defaults.set(newValue, forKey: Keys.enableOutboxRelays);
        }
        get { _enableOutboxRelays }
    }
    
    private var _enableOutboxRelays:Bool = false
    
    public var enableOutboxPreview: Bool {
        set {
            objectWillChange.send()
            _enableOutboxPreview = newValue
            defaults.set(newValue, forKey: Keys.enableOutboxPreview);
        }
        get { _enableOutboxPreview }
    }
    
    private var _enableOutboxPreview:Bool = false
    
    public var enableVPNdetection: Bool {
        set {
            objectWillChange.send()
            _enableVPNdetection = newValue
            defaults.set(newValue, forKey: Keys.enableVPNdetection);
        }
        get { _enableVPNdetection }
    }
    
    private var _enableVPNdetection:Bool = false
    
    var webOfTrustLevel: String {
        set {
            let value = WebOfTrustLevel.normalized(newValue)
            objectWillChange.send(); defaults.set(value, forKey: Keys.webOfTrustLevel)
            WebOfTrust.shared.webOfTrustLevel = value
        }
        get { WebOfTrustLevel.normalized(defaults.string(forKey: Keys.webOfTrustLevel)) }
    }
    
    // Instruments:
    // 10.00 ms    0.0%    0 s           SettingsStore.animatedPFPenabled.getter
    public var animatedPFPenabled: Bool {
        set {
            objectWillChange.send()
            _animatedPFPenabledCache = newValue
            defaults.set(newValue, forKey: Keys.animatedPFPenabled);
        }
        get { _animatedPFPenabledCache }
    }
    
    private var _animatedPFPenabledCache:Bool = false
    
    public var lowDataMode: Bool {
        set {
            objectWillChange.send()
            _lowDataModeCache = newValue
            defaults.set(newValue, forKey: Keys.lowDataMode);
        }
        get { _lowDataModeCache }
    }
    
    private var _lowDataModeCache:Bool = false
    
    var rowFooterEnabled: Bool {
        set {
            objectWillChange.send()
            _rowFooterEnabled = newValue
            defaults.set(newValue, forKey: Keys.rowFooterEnabled);
            if !newValue {
                defaults.set(false, forKey: Keys.fetchCounts);
            }
        }
        get { _rowFooterEnabled }
    }
    
    private var _rowFooterEnabled:Bool = true
    
    var displayUserAgentEnabled: Bool {
        set {
            objectWillChange.send()
            _displayUserAgentEnabled = newValue
            defaults.set(newValue, forKey: Keys.displayUserAgentEnabled);
        }
        get { _displayUserAgentEnabled }
    }
    
    private var _displayUserAgentEnabled:Bool = true
    
    var showFiat: Bool {
        set {
            objectWillChange.send()
            _showFiat = newValue
            defaults.set(newValue, forKey: Keys.showFiat);
            if newValue {
                ExchangeRateModel.shared.refreshNow()
            }
        }
        get { _showFiat }
    }
    
    var preferredFiatCurrency: String {
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Keys.preferredFiatCurrency)
            ExchangeRateModel.shared.refreshNow()
        }
        get { defaults.string(forKey: Keys.preferredFiatCurrency) ?? Self.deviceDefaultFiatCurrency }
    }
    
    private var _showFiat:Bool = true
    
    public var restrictAutoDownload: Bool {
        set {
            objectWillChange.send()
            _restrictAutoDownload = newValue
            defaults.set(newValue, forKey: Keys.restrictAutoDownload);
        }
        get { _restrictAutoDownload }
    }
    
    private var _restrictAutoDownload:Bool = false
    
    public var autoDownloadFrom: String {
        set {
            objectWillChange.send(); defaults.set(newValue, forKey: Keys.autoDownloadFrom)
            _autoDownloadFrom = newValue
        }
        get { defaults.string(forKey: Keys.autoDownloadFrom) ?? AutodownloadLevel.onlyWoT.rawValue }
    }
    
    private var _autoDownloadFrom:String = AutodownloadLevel.onlyWoT.rawValue
    
    // Starting iOS 26, full width is always on
    public var fullWidthImages: Bool {
        set {
            objectWillChange.send()
            _fullWidthImages = newValue
            defaults.set(newValue, forKey: Keys.fullWidthImages);
        }
        get {
            if AVAILABLE_26 {
                return true
            }
            return _fullWidthImages
        }
    }
    
    private var _fullWidthImages:Bool = false
    
    /// When true, post detail replies use nested indentation; when false, classic flat list.
    public var nestedRepliesEnabled: Bool {
        set {
            objectWillChange.send()
            _nestedRepliesEnabled = newValue
            defaults.set(newValue, forKey: Keys.nestedRepliesEnabled)
        }
        get { _nestedRepliesEnabled }
    }
    
    private var _nestedRepliesEnabled: Bool = true
    
    public var footerButtons: String {
        set {
            objectWillChange.send()
            _footerButtons = newValue
            defaults.set(newValue, forKey: Keys.footerButtons);
            ViewModelCache.shared.footerButtons = newValue
        }
        get { _footerButtons }
    }
    
    private var _footerButtons: String = "💬🔄+⚡️🔖"
    
    public var fetchCounts: Bool {
        set {
            objectWillChange.send()
            _fetchCounts = newValue
            defaults.set(newValue, forKey: Keys.fetchCounts);
        }
        get { _fetchCounts }
    }
    
    private var _fetchCounts:Bool = false
    
    public var appWideSeenTracker: Bool {
        set {
            objectWillChange.send()
            _appWideSeenTracker = newValue
            defaults.set(newValue, forKey: Keys.appWideSeenTracker);
        }
        get { _appWideSeenTracker }
    }
    
    private var _appWideSeenTracker:Bool = false
    
    public var appWideSeenTrackeriCloud: Bool {
        set {
            objectWillChange.send()
            _appWideSeenTrackeriCloud = newValue
            defaults.set(newValue, forKey: Keys.appWideSeenTrackeriCloud);
        }
        get { _appWideSeenTrackeriCloud }
    }
    
    private var _appWideSeenTrackeriCloud:Bool = false
    
    
    var blossomServerList: [String] {
        set {
            defaults.set(newValue, forKey: Keys.blossomServerList)
            Self.setSharedBlossomServerList(newValue)
        }
        get { defaults.array(forKey: Keys.blossomServerList) as? [String] ?? [] }
    }

    private static func setSharedBlossomServerList(_ serverList: [String]) {
        #if !targetEnvironment(macCatalyst)
        UserDefaults(suiteName: "group.com.nostur.Share")?.set(serverList, forKey: Keys.blossomServerList)
        #endif
    }

    private static func setSharedPostUserAgentState(enabled: Bool, excludedPubkeys: Set<String>) {
        #if !targetEnvironment(macCatalyst)
        let defaults = UserDefaults(suiteName: "group.com.nostur.Share")
        defaults?.set(enabled, forKey: Keys.postUserAgentEnabled)
        defaults?.set(excludedPubkeys.joined(separator: " "), forKey: Keys.excludedUserAgentPubkeys)
        defaults?.set(NIP89_APP_NAME, forKey: "nip89_app_name")
        defaults?.set(NIP89_APP_REFERENCE, forKey: "nip89_app_reference")
        defaults?.synchronize()
        #endif
    }
    
    // optimize
    
    public var nwcReady:Bool = false
    
    private func isNWCready() -> Bool {
        defaultLightningWallet.scheme.contains(":nwc:") && !activeNWCconnectionId.isEmpty
    }
    private func updateNWCreadyCache() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.objectWillChange.send();
            self.nwcReady = self.isNWCready()
        }
    }
    
    public var mainWoTaccountPubkey: String {
        set {
            objectWillChange.send()
            _mainWoTaccountPubkey = newValue
            defaults.set(newValue, forKey: Keys.mainWoTaccountPubkey);
        }
        get { _mainWoTaccountPubkey }
    }
    
    private var _mainWoTaccountPubkey:String = ""
    
    @MainActor
    static func shouldAutodownload(_ nrPost: NRPost, la laOrNil: LoggedInAccount? = nil) -> Bool {
        let la: LoggedInAccount? = laOrNil ?? AccountsState.shared.loggedInAccount
        guard let la else { return false }

        if AccountsState.shared.bgFullAccountPubkeys.contains(nrPost.pubkey) { return true }
        if la.isFollowing(pubkey: nrPost.pubkey) { return true }

        switch SettingsStore.shared.autoDownloadFrom {
        case AutodownloadLevel.all.rawValue:
            return true
        case AutodownloadLevel.onlyWoT.rawValue:
            guard WebOfTrust.shared.tresholdReached else { return true }
            return WebOfTrust.shared.isAllowed(nrPost.pubkey)
        case AutodownloadLevel.onlyWoTstrict.rawValue:
            return la.isFollowing(pubkey: nrPost.pubkey)
        default:
            return true
        }
    }
    
    @MainActor
    static func shouldAutodownload(_ nrPost: NRLiveEvent, la laOrNil: LoggedInAccount? = nil) -> Bool {
        let la: LoggedInAccount? = laOrNil ?? AccountsState.shared.loggedInAccount
        guard let la else { return false }

        if AccountsState.shared.bgFullAccountPubkeys.contains(nrPost.pubkey) { return true }
        if la.isFollowing(pubkey: nrPost.pubkey) { return true }

        switch SettingsStore.shared.autoDownloadFrom {
        case AutodownloadLevel.all.rawValue:
            return true
        case AutodownloadLevel.onlyWoT.rawValue:
            guard WebOfTrust.shared.tresholdReached else { return true }
            return WebOfTrust.shared.isAllowed(nrPost.pubkey)
        case AutodownloadLevel.onlyWoTstrict.rawValue:
            return la.isFollowing(pubkey: nrPost.pubkey)
        default:
            return true
        }
    }
    
    static func shouldAutodownload(_ nrChat: NRChatMessage) -> Bool {
        if nrChat.following { return true }
        if AccountsState.shared.bgFullAccountPubkeys.contains(nrChat.pubkey) { return true }
        switch SettingsStore.shared.autoDownloadFrom {
        case AutodownloadLevel.all.rawValue:
            return true
        case AutodownloadLevel.onlyWoT.rawValue:
            guard WebOfTrust.shared.tresholdReached else { return true }
            return WebOfTrust.shared.isAllowed(nrChat.pubkey)
        case AutodownloadLevel.onlyWoTstrict.rawValue:
            return isFollowing(nrChat.pubkey)
        default:
            return true
        }
    }
    
    static func shouldAutodownload(_ nxEvent: NXEvent) -> Bool {
        if AccountsState.shared.bgFullAccountPubkeys.contains(nxEvent.pubkey) { return true }
        switch SettingsStore.shared.autoDownloadFrom {
        case AutodownloadLevel.all.rawValue:
            return true
        case AutodownloadLevel.onlyWoT.rawValue:
            guard WebOfTrust.shared.tresholdReached else { return true }
            return WebOfTrust.shared.isAllowed(nxEvent.pubkey)
        case AutodownloadLevel.onlyWoTstrict.rawValue:
            return isFollowing(nxEvent.pubkey)
        default:
            return true
        }
    }
}

struct LightningWallet: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let scheme: String
}



enum AutodownloadLevel:String, CaseIterable, Localizable, Identifiable {
    case all = "AUTODOWNLOAD_ALL"
    case onlyWoT = "AUTODOWNLOAD_WOT_NORMAL"
    case onlyWoTstrict = "AUTODOWNLOAD_WOT_STRICT"
    
    var id:String {
        String(self.rawValue)
    }
}

enum ThunderzapLevel:String, CaseIterable, Localizable, Identifiable {
    case normal = "THUNDERZAP_NORMAL"
    case low = "THUNDERZAP_LOW"
    case off = "THUNDERZAP_OFF"
    
    var id:String {
        String(self.rawValue)
    }
}
