import Foundation
import CryptoKit

struct NWCPayment {
    let invoice: String
    let decoded: Bolt11.Invoice
    let address: NWCPayAddress?
    let msats: Int64?

    enum Problem: LocalizedError {
        case invalid, expired, mismatch, unavailable, amount, changed
        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "Enter a Lightning invoice, Lightning address or LNURL-pay code.")
            case .expired: return String(localized: "This invoice has expired. Ask for a new one.")
            case .mismatch: return String(localized: "The invoice amount doesn’t match the requested amount.")
            case .unavailable: return String(localized: "Couldn’t get a payment request from this address.")
            case .amount: return String(localized: "Enter a valid amount in whole sats.")
            case .changed: return String(localized: "The wallet changed. Close this sheet and start again.")
            }
        }
    }

    var expires: Date { decoded.date.addingTimeInterval(decoded.expiry ?? 3600) }

    static func normalize(_ input: String) throws -> String {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 8192 else { throw Problem.invalid }
        if value.lowercased().hasPrefix("lightning:") {
            value.removeFirst(10)
            if value.hasPrefix("//") { value.removeFirst(2) }
        }
        guard !value.isEmpty, value.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Problem.invalid }
        return value
    }

    init(_ input: String, address: NWCPayAddress? = nil, expected: Int64? = nil, now: Date = .now) throws {
        let value = try Self.normalize(input)
        guard value == value.lowercased() || value == value.uppercased(),
              let decoded = Bolt11.decode(string: value), decoded.paymentHash != nil,
              let separator = value.lastIndex(where: { $0 == "1" }) else { throw Problem.invalid }
        invoice = value.lowercased()
        self.decoded = decoded
        self.address = address
        let prefix = Bolt11.Prefix.forNetwork(decoded.network).rawValue
        let digits = value[..<separator].dropFirst(prefix.count)
        if digits.isEmpty {
            msats = nil
        } else {
            // Bolt11's display decoder only handles amounts with a unit suffix.
            let amount: Decimal
            if digits.allSatisfy(\.isNumber), let btc = Int64(digits) {
                amount = Decimal(btc) * 100_000_000
            } else if let sats = decoded.amount, digits.dropLast().allSatisfy(\.isNumber) {
                amount = sats
            } else { throw Problem.invalid }
            let exact = amount * 1000
            guard exact > 0, exact <= Decimal(Int64.max), Decimal(exact.int64) == exact else { throw Problem.invalid }
            msats = exact.int64
        }
        if let expected, msats != expected { throw Problem.mismatch }
        guard expires > now else { throw Problem.expired }
    }

    func verifies(_ preimage: String?) -> Bool {
        guard let preimage, preimage.utf8.count == 64, let bytes: Data = try? preimage.hexa() else { return false }
        return Data(SHA256.hash(data: bytes)) == decoded.paymentHash
    }

    func params(for amount: Int64, now: Date = .now) throws -> NWCRequest.NWCParams {
        guard expires > now else { throw Problem.expired }
        guard amount > 0, msats == nil || msats == amount else { throw Problem.mismatch }
        return .init(amount: msats == nil ? amount : nil, invoice: invoice)
    }
}

struct NWCPayAddress {
    let recipient: String
    let memo: String?
    let callback: String
    let range: ClosedRange<Int64>

    static func endpoint(_ value: String) throws -> URL {
        if value.lowercased().hasPrefix("lnurl1"), let url = try? Bech32.decode(lnurl: value),
           url.scheme == "https", url.host != nil, url.user == nil, url.password == nil {
            return url
        }
        guard value.range(of: #"^[a-zA-Z0-9._+-]+@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+$"#, options: .regularExpression) != nil,
              let domain = value.split(separator: "@").last,
              let url = URL(string: "https://\(domain)/.well-known/lnurlp/\(value.prefix { $0 != "@" })") else {
            throw NWCPayment.Problem.invalid
        }
        return url
    }

    static func lookup(_ value: String) async throws -> Self {
        let url = try endpoint(value)
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
              let info = try? JSONDecoder().decode(LUD16response.self, from: data),
              info.tag == "payRequest", let callback = info.callback,
              let target = URLComponents(string: callback), target.scheme == "https", target.host != nil,
              target.user == nil, target.password == nil, target.fragment == nil,
              target.queryItems?.contains(where: { $0.name.lowercased() == "amount" }) != true,
              let min = info.minSendable, let max = info.maxSendable,
              min > 0, max >= min, max <= UInt64(Int64.max) else { throw NWCPayment.Problem.unavailable }
        let metadata = try? JSONDecoder().decode([[String]].self, from: Data(info.metadata.utf8))
        let memo = metadata?.first { $0.count == 2 && $0.first == "text/plain" }?.last
        return Self(recipient: value.contains("@") ? value : (url.host ?? value),
                    memo: memo, callback: callback, range: Int64(min)...Int64(max))
    }

    func resolve(_ msats: Int64) async throws -> NWCPayment {
        guard range.contains(msats) else { throw NWCPayment.Problem.amount }
        guard let invoice = try await LUD16.getInvoice(url: callback, amount: UInt64(msats)).pr else {
            throw NWCPayment.Problem.unavailable
        }
        return try NWCPayment(invoice, address: self, expected: msats)
    }
}

extension NWCPayAddress {
    // Providers often use the Lightning address itself as the default memo.
    func displayMemo(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let name = recipient.lowercased()
        return [name, "pay to " + name, "payment to " + name].contains(text.lowercased()) ? nil : text
    }
}
