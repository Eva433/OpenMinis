import Foundation

/// Resolves Phase 0's stable, device-local Coke tenant for the main app.
///
/// The main app remains the only bootstrap writer. Extensions may consume an
/// owner already published in the App Group, but must not generate their own:
/// `UserDefaults` does not provide a cross-process compare-and-swap operation.
public enum CokeOwnerIdentityResolver {
    public static let defaultsKey = "coke.ownerUserId"

    /// Migrate the legacy main-app value into the shared suite without changing
    /// the owner that already scopes CokeStore rows and ChatStore outbox rows.
    ///
    /// Precedence is deliberately legacy-first. If both domains contain
    /// different valid values, the private main-app value is authoritative
    /// because released builds could already have durable data under it. The
    /// chosen value is mirrored to both domains for crash convergence and
    /// rollback compatibility.
    ///
    /// This precedence is valid only while the main app is Coke's sole writer.
    /// Before an extension may write owner-scoped data, replace this bootstrap
    /// protocol with a cross-process authority and migration handshake.
    public static func resolveMainAppOwnerID(
        sharedDefaults: UserDefaults?,
        legacyDefaults: UserDefaults,
        generateRawValue: () -> String = { UUID().uuidString.lowercased() }
    ) -> CokeOwnerID {
        let legacyValue = normalizedValue(in: legacyDefaults)
        let sharedValue = normalizedValue(in: sharedDefaults)

        let resolvedValue: String
        if let legacyValue {
            resolvedValue = legacyValue
        } else if let sharedValue {
            resolvedValue = sharedValue
        } else {
            guard let generatedValue = normalizedValue(generateRawValue()) else {
                preconditionFailure("Generated ownerUserId must not be empty or whitespace")
            }
            resolvedValue = generatedValue
        }

        // Write the legacy domain first. If the process stops between writes,
        // the next launch selects the same authority and completes the mirror.
        legacyDefaults.set(resolvedValue, forKey: defaultsKey)
        sharedDefaults?.set(resolvedValue, forKey: defaultsKey)
        return CokeOwnerID(rawValue: resolvedValue)
    }

    /// Read the owner published by the main app without generating or writing.
    /// Extension processes must use this consumer path and treat `nil` as
    /// "bootstrap the main app first."
    public static func publishedOwnerID(
        sharedDefaults: UserDefaults?
    ) -> CokeOwnerID? {
        guard let sharedValue = normalizedValue(in: sharedDefaults) else {
            return nil
        }
        return CokeOwnerID(rawValue: sharedValue)
    }

    private static func normalizedValue(in defaults: UserDefaults?) -> String? {
        guard let rawValue = defaults?.object(forKey: defaultsKey) as? String else {
            return nil
        }
        return normalizedValue(rawValue)
    }

    private static func normalizedValue(_ rawValue: String) -> String? {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }
}
