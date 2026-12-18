import Foundation
import CryptoKit
import Testing
@testable import Nostur

struct NWCPaymentTests {
    private let epoch = Date(timeIntervalSince1970: 0)

    // Synthetic timestamp, payment hash and signature. Never submitted to a wallet.
    private func invoice(_ amount: String) -> String {
        let bech = Bech32()
        let hash = Data(SHA256.hash(data: Data(repeating: 0, count: 32)))
        var words = Data(repeating: 0, count: 7)
        words.append(contentsOf: [1, 1, 20])
        words.append(bech.convertBits(idata: hash))
        words.append(Data(repeating: 0, count: 104))
        return bech.encode("lnbc" + amount, values: words)
    }

    @Test func fixedInvoice() throws {
        let raw = invoice("12340p")
        let payment = try NWCPayment(" LIGHTNING://" + raw.uppercased() + "\n", now: epoch)
        #expect(payment.msats == 1234)
        let params = try payment.params(for: 1234, now: epoch)
        #expect(params.invoice == raw)
        #expect(params.amount == nil)
        #expect(payment.verifies(String(repeating: "00", count: 32)))
        #expect(!payment.verifies(String(repeating: "01", count: 32)))
        #expect(!payment.verifies(nil))
        #expect(throws: NWCPayment.Problem.self) { try payment.params(for: 1235, now: epoch) }
        #expect(throws: NWCPayment.Problem.self) { try payment.params(for: 1234, now: epoch.addingTimeInterval(3600)) }
    }

    @Test func amountlessInvoice() throws {
        let payment = try NWCPayment(invoice(""), now: epoch)
        #expect(payment.msats == nil)
        #expect(try payment.params(for: 1000, now: epoch).amount == 1000)
        #expect(throws: NWCPayment.Problem.self) { try payment.params(for: 0, now: epoch) }
    }

    @Test func rejectsInvalidPayments() throws {
        #expect(throws: NWCPayment.Problem.self) { try NWCPayment(invoice("1p"), now: epoch) }
        #expect(throws: NWCPayment.Problem.self) { try NWCPayment(invoice("10u"), expected: 1000, now: epoch) }
        #expect(throws: NWCPayment.Problem.self) { try NWCPayment(invoice("10u"), now: epoch.addingTimeInterval(3601)) }
        #expect(throws: NWCPayment.Problem.self) { try NWCPayment("lnbc123") }
        #expect(throws: NWCPayment.Problem.self) { try NWCPayment(invoice(""), expected: 1000, now: epoch) }
        #expect(try NWCPayment(invoice("1"), now: epoch).msats == 100_000_000_000)
    }

    @Test func paymentEndpoints() throws {
        let url = "https://example.com/.well-known/lnurlp/alice"
        #expect(try NWCPayAddress.endpoint("alice@example.com").absoluteString == url)
        let qr = Bech32().encode("lnurl", values: Data(url.utf8), eightToFive: true)
        #expect(try NWCPayAddress.endpoint(qr.uppercased()).absoluteString == url)
        #expect(throws: NWCPayment.Problem.self) { try NWCPayAddress.endpoint("alice@wallet.example/other") }
        #expect(throws: NWCPayment.Problem.self) { try NWCPayAddress.endpoint("nostr+walletconnect://key?secret=abc") }
    }
}

extension NWCPaymentTests {
    @Test func hidesRedundantPaymentDescriptions() {
        let address = NWCPayAddress(recipient: "alice@example.com", memo: nil, callback: "", range: 1...1000)
        #expect(address.displayMemo(" Pay to Alice@example.com ") == nil)
        #expect(address.displayMemo("alice@example.com") == nil)
        #expect(address.displayMemo("Pay to alice@example.com for lunch") == "Pay to alice@example.com for lunch")
    }
}
