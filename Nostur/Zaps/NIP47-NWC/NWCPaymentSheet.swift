import SwiftUI
import NavigationBackport

struct PaymentWallet: Identifiable {
    let connection: NWCWalletClient.Connection
    let encryption: String
    let name: String
    var startScanning = false
    var id: String { connection.id }
}

struct NWCPaymentSheet: View {
    let wallet: PaymentWallet
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var input = ""
    @State private var sats = ""
    @State private var scanner = false
    @State private var busy = false
    @State private var error: String?
    @State private var step = Step.input

    private enum Step {
        case input
        case amount(AmountTarget)
        case review(NWCPayment, Int64)
        case result(String, String, String)
    }

    private enum AmountTarget {
        case invoice(NWCPayment)
        case address(NWCPayAddress)

        func resolve(_ msats: Int64) async throws -> NWCPayment {
            switch self {
            case .invoice(let payment): return payment
            case .address(let address): return try await address.resolve(msats)
            }
        }
    }

    @State private var previousTarget: AmountTarget?
    @State private var openedScanner = false
    @FocusState private var editing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var title: LocalizedStringKey {
        switch step {
        case .input: return "Pay"
        case .amount: return "Enter amount"
        case .review: return "Review payment"
        case .result: return ""
        }
    }

    private var canGoBack: Bool {
        switch step {
        case .amount, .review: return true
        default: return false
        }
    }

    private var compact: Bool {
        if case .input = step { return !typeSize.isAccessibilitySize }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 24) {
                    switch step {
                    case .input:
                        PaymentInput(input: $input, scan: { scanner = true }, paste: paste, submit: { prepare(input) })
                    case .amount(let target):
                        switch target {
                        case .invoice(let payment):
                            PaymentRecipient(address: nil, description: payment.decoded.description)
                        case .address(let address):
                            PaymentRecipient(address: address, description: nil)
                        }
                        PaymentAmount(sats: $sats, fixed: nil, focus: $editing)
                        if case .address(let address) = target, let value = enteredAmount, !address.range.contains(value) {
                            Text("Enter between \(NWCTransaction.formattedSats(address.range.lowerBound)) and \(NWCTransaction.formattedSats(address.range.upperBound)) sats")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    case let .review(payment, amount):
                        PaymentRecipient(address: payment.address, description: payment.decoded.description)
                        PaymentAmount(sats: .constant(""), fixed: amount, focus: $editing)
                        PaymentDetails(payment: payment, walletName: wallet.name)
                    case let .result(icon, label, detail):
                        VStack(spacing: 18) {
                            Image(systemName: icon).font(.system(size: 68)).foregroundStyle(theme.accent)
                            Text(label).font(.largeTitle.bold())
                            Text(detail).font(.title3).foregroundStyle(.secondary)
                        }
                        .padding(.top, 80)
                    }
                    if let error {
                        Text(error).font(.subheadline).foregroundStyle(.red)
                    }
                    if busy, case .input = step { ProgressView("Checking payment…") }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
            switch step {
            case .amount(let target):
                PaymentAction(title: "Review payment", busy: busy) {
                    guard let amount = enteredAmount else { return }
                    run {
                        let invoice = try await target.resolve(amount)
                        editing = false
                        previousTarget = target
                        step = .review(invoice, amount)
                    }
                }
                .disabled(!canReview(target))
            case let .review(payment, amount):
                PaymentAction(title: "Pay \(NWCTransaction.formattedSats(amount)) sats", busy: busy) {
                    run { try await send(payment, amount: amount) }
                }
            default: EmptyView()
            }
        }
        .padding(.horizontal, 22)
        .frame(maxWidth: 540)
        .frame(maxWidth: .infinity)
        .background(theme.listBackground.ignoresSafeArea())
        .disabled(busy)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if canGoBack {
                    Button("Back", systemImage: "chevron.left", action: back).disabled(busy)
                } else {
                    Button("Dismiss", systemImage: "xmark") { dismiss() }.disabled(busy)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if canGoBack {
                    Button("Dismiss", systemImage: "xmark") { dismiss() }.disabled(busy)
                }
            }
        }
        .sheet(isPresented: $scanner) {
            NBNavigationStack {
                NWCQRScannerSheet(instruction: String(localized: "Scan a Lightning payment QR code")) { prepare($0) }
            }
        }
        .onAppear {
            if wallet.startScanning && !openedScanner {
                openedScanner = true
                scanner = true
            }
        }
        .modifier(PaymentSize(compact: compact))
    }

    private var enteredAmount: Int64? {
        guard let value = Int64(sats), value > 0, value <= Int64.max / 1000 else { return nil }
        return value * 1000
    }

    private func canReview(_ target: AmountTarget) -> Bool {
        guard let amount = enteredAmount else { return false }
        if case .address(let address) = target { return address.range.contains(amount) }
        return true
    }

    private func back() {
        error = nil
        if case .review = step, let previousTarget {
            step = .amount(previousTarget)
        } else {
            editing = false
            previousTarget = nil
            sats = ""
            step = .input
        }
    }

    private func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            error = String(localized: "No payment details on the clipboard.")
            return
        }
        prepare(text)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func prepare(_ raw: String) {
        run {
            let value = try NWCPayment.normalize(raw)
            if value.contains("@") || value.lowercased().hasPrefix("lnurl1") {
                let address = try await NWCPayAddress.lookup(value)
                input = value
                if address.range.lowerBound == address.range.upperBound {
                    let amount = address.range.lowerBound
                    step = .review(try await address.resolve(amount), amount)
                } else {
                    step = .amount(.address(address))
                }
            } else {
                let invoice = try NWCPayment(value)
                input = value
                if let amount = invoice.msats {
                    step = .review(invoice, amount)
                } else {
                    step = .amount(.invoice(invoice))
                }
            }
        }
    }

    private func send(_ payment: NWCPayment, amount: Int64) async throws {
        guard let current = NWCWalletClient.Connection.current(), current.id == wallet.id,
              current.walletPubkey == wallet.connection.walletPubkey, current.pubkey == wallet.connection.pubkey else {
            throw NWCPayment.Problem.changed
        }
        let params = try payment.params(for: amount)
        defer { refresh() }
        do {
            let result = try await NWCWalletClient.shared.request("pay_invoice", params: params, connection: current, encryption: wallet.encryption)
            guard payment.verifies(result.preimage) else { throw NWCWalletClient.Failure.invalidResponse }
            step = .result("checkmark.circle.fill", String(localized: "Payment sent"), String(localized: "\(NWCTransaction.formattedSats(amount)) sats"))
            if SettingsStore.shared.nwcShowBalance { nwcSendBalanceRequest() }
        } catch NWCWalletClient.Failure.wallet(let reason) {
            step = .result("exclamationmark.circle", String(localized: "Payment failed"), reason)
        } catch {
            step = .result("clock", String(localized: "Payment unconfirmed"), String(localized: "Check your wallet activity before trying again. The payment may have gone through."))
        }
    }
}

private struct PaymentSize: ViewModifier {
    let compact: Bool
    func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            content.presentationDetents(compact ? [.medium, .large] : [.large])
        } else {
            content
        }
    }
}

private struct PaymentInput: View {
    @Environment(\.theme) private var theme
    @Binding var input: String
    let scan: () -> Void
    let paste: () -> Void
    let submit: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            HStack(spacing: 14) {
                if !IS_CATALYST {
                    PaymentShortcut(title: "Scan QR", symbol: "qrcode.viewfinder", action: scan)
                }
                PaymentShortcut(title: "Paste", symbol: "doc.on.clipboard", action: paste)
            }
            HStack(spacing: 10) {
                Image(systemName: "bolt.fill").foregroundStyle(theme.accent)
                TextField("Lightning address, invoice or LNURL", text: $input)
                    .multilineTextAlignment(.leading)
                    .textFieldStyle(.plain)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .onSubmit(submit)
                if !input.isEmpty {
                    Button { input = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.accessibilityLabel("Clear")
                    Button(action: submit) {
                        Image(systemName: "arrow.right.circle.fill").font(.title)
                    }.accessibilityLabel("Continue")
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 60)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(theme.primary.opacity(0.22)))
        }
    }
}

private struct PaymentShortcut: View {
    @Environment(\.theme) private var theme
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 32, weight: .medium)).foregroundStyle(theme.accent)
                Text(title).font(.headline)
            }
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity, minHeight: 116)
            .background(theme.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct PaymentAmount: View {
    @Binding var sats: String
    let fixed: Int64?
    let focus: FocusState<Bool>.Binding
    @ObservedObject private var exchangeRate = ExchangeRateModel.shared

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let fixed {
                    Text(NWCTransaction.formattedSats(fixed))
                } else {
                    TextField("0", text: Binding(get: { sats }, set: { value in
                        guard value.count <= 16, value.allSatisfy({ $0.isASCII && $0.isNumber }) else { return }
                        sats = value
                    }))
                        .font(.system(size: min(60, 300 / CGFloat(max(1, sats.count))), weight: .semibold, design: .rounded))
                        .accessibilityLabel("Amount in sats")
                        .textFieldStyle(.plain)
                        .keyboardType(.numberPad)
                        .focused(focus)
                        .fixedSize(horizontal: true, vertical: false)
                        .task { focus.wrappedValue = true }
                }
                Text("sats").font(.title2.weight(.medium)).foregroundStyle(.secondary)
            }
            .font(.system(size: 60, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.35)
            let value = fixed.map { Double($0) / 1000 } ?? Double(sats) ?? 0
            if let fiat = exchangeRate.formattedFiatValue(sats: value) {
                Text(fiat).font(.title3).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { if fixed == nil { focus.wrappedValue = true } }
    }
}

private struct PaymentRecipient: View {
    @Environment(\.theme) private var theme
    let address: NWCPayAddress?
    let description: String?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: address == nil ? "bolt.fill" : "at")
                .font(.title2.weight(.semibold))
                .foregroundStyle(theme.accent)
                .frame(width: 52, height: 52)
                .background(theme.accent.opacity(0.14), in: Circle())
            if let address {
                Text(verbatim: address.recipient).font(.headline)
                if let memo = address.displayMemo(address.memo) {
                    Text(verbatim: memo).foregroundStyle(.secondary)
                }
                if let note = address.displayMemo(description), note != address.displayMemo(address.memo) {
                    Text(verbatim: note).foregroundStyle(.secondary)
                }
            } else {
                Text(description.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Lightning invoice"))
                    .font(.headline)
            }
        }
    }
}

private struct PaymentDetails: View {
    let payment: NWCPayment
    let walletName: String
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("From").foregroundStyle(.secondary)
                Spacer()
                Text(walletName).fontWeight(.medium)
            }
            Divider()
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Expires \(payment.expires.formatted())")
                    Text(payment.invoice).font(.caption.monospaced()).textSelection(.enabled)
                }
                .multilineTextAlignment(.leading)
                .padding(.top, 12)
            } label: {
                Text("Invoice details")
            }
        }
        .padding(18)
        .background(theme.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        Text("Your wallet may charge a routing fee.").font(.footnote).foregroundStyle(.secondary)
    }
}

private struct PaymentAction: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled
    let title: LocalizedStringKey
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if busy { ProgressView().tint(theme.listBackground) }
                Text(title).font(.headline)
            }
            .padding(.horizontal)
            .frame(maxWidth: .infinity, minHeight: 56)
            .foregroundStyle(theme.listBackground)
            .background(theme.primary, in: Capsule())
            .opacity(enabled || busy ? 1 : 0.38)
        }
        .buttonStyle(.plain)
        .padding(.vertical, 12)
    }
}
