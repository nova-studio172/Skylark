import Foundation
import LocalAuthentication
import SwiftUI

// MARK: - Vault models
//
// Passwords, payment cards and postal addresses live only in the
// Keychain (JSON-encoded arrays under vaultPasswords / vaultCards /
// vaultAddresses), never in UserDefaults and never in the Skylark
// JSON backup. The only way they leave the device is an explicit
// Safari-format export, which callers should gate behind
// `BiometricAuth.authenticate`.

struct SavedPassword: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String = ""
    var url: String = ""
    var username: String = ""
    var password: String = ""
    var notes: String = ""
    /// otpauth:// URI for TOTP, as in Safari's Passwords.csv OTPAuth column.
    var otpAuth: String = ""

    /// Host used for autofill matching, normalized (lowercase, no www.).
    var host: String? { Vault.host(from: url) }
}

struct PaymentCard: Identifiable, Codable, Equatable {
    var id = UUID()
    /// Cardholder name.
    var name: String = ""
    var number: String = ""
    var expiryMonth: Int = 0
    var expiryYear: Int = 0
    var cvc: String = ""
    var cardName: String? = nil
    var lastUsedAt: Date? = nil

    /// Digits only — the dedupe / display-normalization key.
    var digits: String { number.filter(\.isNumber) }
    var last4: String { String(digits.suffix(4)) }
}

struct PostalAddress: Identifiable, Codable, Equatable {
    var id = UUID()
    var country: String = ""
    var name: String = ""
    var organization: String = ""
    var street: String = ""
    var city: String = ""
    var state: String = ""
    var zip: String = ""
    var phone: String = ""
    var email: String = ""
}

// MARK: - Vault store

@MainActor
final class Vault: ObservableObject {
    static let shared = Vault()

    @Published var passwords: [SavedPassword] = []
    @Published var cards: [PaymentCard] = []
    @Published var addresses: [PostalAddress] = []

    private enum Key {
        static let passwords = "vaultPasswords"
        static let cards = "vaultCards"
        static let addresses = "vaultAddresses"
    }

    init() {
        let decoder = JSONDecoder()
        if let data = Keychain.getData(Key.passwords),
           let value = try? decoder.decode([SavedPassword].self, from: data) {
            passwords = value
        }
        if let data = Keychain.getData(Key.cards),
           let value = try? decoder.decode([PaymentCard].self, from: data) {
            cards = value
        }
        if let data = Keychain.getData(Key.addresses),
           let value = try? decoder.decode([PostalAddress].self, from: data) {
            addresses = value
        }
    }

    /// Persist all three collections to the Keychain.
    func save() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(passwords) {
            Keychain.setData(data, for: Key.passwords)
        }
        if let data = try? encoder.encode(cards) {
            Keychain.setData(data, for: Key.cards)
        }
        if let data = try? encoder.encode(addresses) {
            Keychain.setData(data, for: Key.addresses)
        }
    }

    // MARK: Passwords

    /// Insert, or replace in place if the id already exists.
    func addPassword(_ password: SavedPassword) {
        if let index = passwords.firstIndex(where: { $0.id == password.id }) {
            passwords[index] = password
        } else {
            passwords.append(password)
        }
        save()
    }

    /// Replace by id; inserts if not present (same as addPassword).
    func updatePassword(_ password: SavedPassword) { addPassword(password) }

    func deletePassword(_ password: SavedPassword) { deletePassword(id: password.id) }

    func deletePassword(id: UUID) {
        passwords.removeAll { $0.id == id }
        save()
    }

    func deletePasswords(at offsets: IndexSet) {
        passwords.remove(atOffsets: offsets)
        save()
    }

    /// Saved logins whose host matches `host` by domain suffix, in
    /// either direction: a login saved for example.com matches
    /// login.example.com, and one saved for login.example.com is
    /// offered on example.com. Exact-host matches come first, then
    /// the most specific (longest) host.
    func passwords(forHost host: String) -> [SavedPassword] {
        guard let target = Self.normalizedHost(host) else { return [] }
        return passwords
            .compactMap { password -> (SavedPassword, String)? in
                guard let saved = password.host,
                      saved == target
                        || target.hasSuffix("." + saved)
                        || saved.hasSuffix("." + target)
                else { return nil }
                return (password, saved)
            }
            .sorted { lhs, rhs in
                let lhsExact = lhs.1 == target
                let rhsExact = rhs.1 == target
                if lhsExact != rhsExact { return lhsExact }
                return lhs.1.count > rhs.1.count
            }
            .map(\.0)
    }

    // MARK: Cards

    func addCard(_ card: PaymentCard) {
        if let index = cards.firstIndex(where: { $0.id == card.id }) {
            cards[index] = card
        } else {
            cards.append(card)
        }
        save()
    }

    func updateCard(_ card: PaymentCard) { addCard(card) }

    func deleteCard(_ card: PaymentCard) { deleteCard(id: card.id) }

    func deleteCard(id: UUID) {
        cards.removeAll { $0.id == id }
        save()
    }

    func deleteCards(at offsets: IndexSet) {
        cards.remove(atOffsets: offsets)
        save()
    }

    // MARK: Addresses

    func addAddress(_ address: PostalAddress) {
        if let index = addresses.firstIndex(where: { $0.id == address.id }) {
            addresses[index] = address
        } else {
            addresses.append(address)
        }
        save()
    }

    func updateAddress(_ address: PostalAddress) { addAddress(address) }

    func deleteAddress(_ address: PostalAddress) { deleteAddress(id: address.id) }

    func deleteAddress(id: UUID) {
        addresses.removeAll { $0.id == id }
        save()
    }

    func deleteAddresses(at offsets: IndexSet) {
        addresses.remove(atOffsets: offsets)
        save()
    }

    // MARK: Host normalization

    /// Extract and normalize the host from a URL string that may or
    /// may not carry a scheme ("example.com/login" works).
    nonisolated static func host(from urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let host = URL(string: candidate)?.host else { return nil }
        return normalizedHost(host)
    }

    nonisolated static func normalizedHost(_ host: String) -> String? {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Strip a port if one slipped in with a bare host.
        if let colon = value.lastIndex(of: ":"),
           value[value.index(after: colon)...].allSatisfy(\.isNumber) {
            value = String(value[..<colon])
        }
        while value.hasSuffix(".") { value.removeLast() }
        if value.hasPrefix("www.") { value = String(value.dropFirst(4)) }
        return value.isEmpty ? nil : value
    }
}

// MARK: - Biometric gate

enum BiometricAuth {
    /// Authenticate with Face ID / Touch ID, falling back to the
    /// device passcode (`.deviceOwnerAuthentication`).
    ///
    /// Returns false on cancel or failure. Returns true when the
    /// device has no passcode set (`.passcodeNotSet`) or biometry is
    /// unavailable (`.biometryNotAvailable`): there is nothing to
    /// authenticate against, so blocking would make export/viewing
    /// impossible on such a device rather than safer. Callers that
    /// need a stricter policy should check for a passcode themselves.
    static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if let code = (error as? LAError)?.code,
               code == .passcodeNotSet || code == .biometryNotAvailable {
                return true
            }
            return false
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication,
                                   localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}
