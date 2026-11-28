import Foundation

/// The one list of file and folder names that commonly hold secrets, shared by everything
/// that hands a file's content to someone: artifacts and the review (to the laptop), the
/// supervisor's file tools (to a third-party API) and attachments (to an agent).
///
/// Matched case-insensitively on every path component, so a secret is refused whether it
/// is named itself or sits in a folder of secrets. A few template names (`.env.example`)
/// are let through: they are meant to be read and committed.
public enum SensitiveNames {
    /// Whole names: credential files, key stores, and folders of them (git's own data too).
    static let names: Set<String> = [
        ".git", ".ssh", ".aws", ".gnupg", ".docker", ".kube", ".azure", ".config", ".claude",
        ".netrc", ".npmrc", ".pypirc", ".pgpass", ".htpasswd", ".mcp.json", ".yarnrc.yml", "auth.json",
        ".dockercfg", ".vault-token", ".s3cfg", ".boto", "googleservice-info.plist", "google-services.json",
        "keychains",
    ]
    /// `.env`: `.env`, `.env.local`, `.envrc`. `id_`: every ssh key name (`id_rsa`,
    /// `id_ed25519_sk`, `id_ecdsa.pub`, ...).
    static let prefixes = [".env", "secret", "credential", "service-account", ".git-credentials", "id_"]
    /// `.env`: `prod.env`, `trello.env` and the like, which the `.env` prefix does not match.
    static let suffixes = [
        ".env", ".pem", ".key", ".p12", ".pfx", ".p8", ".ppk", ".keystore", ".jks", ".kdbx", ".gpg", ".asc",
        ".keychain", ".keychain-db", ".mobileprovision", ".tfstate", ".tfstate.backup", ".tfvars", ".xcconfig",
        ".sqlite", ".db", ".secret", ".secrets",
    ]
    /// Templates of environment files, which hold no values.
    static let templates: Set<String> = [".env.example", ".env.sample", ".env.template"]

    /// Whether one path component names a secret.
    public static func isSensitive(component: String) -> Bool {
        let name = CommandNormalizer.fold(component)
        guard !templates.contains(name) else { return false }
        return names.contains(name) || prefixes.contains(where: name.hasPrefix) || suffixes.contains(where: name.hasSuffix)
    }

    /// Whether any component of `path` (relative or absolute) names a secret.
    public static func isSensitive(path: String) -> Bool {
        path.split(separator: "/").contains { isSensitive(component: String($0)) }
    }
}
