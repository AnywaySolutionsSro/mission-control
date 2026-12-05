import Foundation
import Testing
@testable import MCCore

/// W4-SEC2: one denylist for every reader that hands file content to someone.
struct SensitiveNamesTests {
    /// Each name was on at least one of the earlier lists (artifacts, supervisor, review);
    /// every reader now refuses all of them.
    @Test(arguments: [
        ".env", ".env.local", ".envrc", "prod.env", "trello.env", ".git", ".ssh", ".aws", ".gnupg", ".docker", ".kube",
        ".azure", ".config", ".claude", ".netrc", ".npmrc", ".pypirc", ".pgpass", ".htpasswd", ".mcp.json",
        ".yarnrc.yml", "auth.json", ".dockercfg", ".vault-token", ".s3cfg", ".boto", "GoogleService-Info.plist",
        "google-services.json", "Keychains", "secrets.json", "secret.txt", "credentials", "credentials.json",
        "service-account-prod.json", ".git-credentials", "id_rsa", "id_ed25519_sk", "id_ecdsa.pub", "id_dsa",
        "server.pem", "tls.KEY", "cert.p12", "cert.pfx", "AuthKey.p8", "putty.ppk", "release.keystore", "app.jks",
        "vault.kdbx", "backup.gpg", "key.asc", "login.keychain", "login.keychain-db", "dev.mobileprovision",
        "terraform.tfstate", "terraform.tfstate.backup", "prod.tfvars", "Secrets.xcconfig", "app.sqlite", "data.db",
        "api.secret", "app.secrets",
    ])
    func everyListedNameIsSensitive(_ name: String) {
        #expect(SensitiveNames.isSensitive(component: name))
        #expect(SensitiveNames.isSensitive(path: "src/" + name))
    }

    @Test(arguments: ["README.md", "main.swift", ".env.example", ".env.sample", ".ENV.TEMPLATE", "identity.swift", "index.html"])
    func ordinaryNamesAndTemplatesAreNot(_ name: String) {
        #expect(!SensitiveNames.isSensitive(component: name))
    }

    @Test func aFolderOfSecretsMakesEverythingInItSensitive() {
        #expect(SensitiveNames.isSensitive(path: ".aws/config"))
        #expect(SensitiveNames.isSensitive(path: "/Users/me/project/.git/config"))
        #expect(!SensitiveNames.isSensitive(path: "docs/guide/intro.md"))
    }

    @Test func theArtifactsShareTheList() {
        #expect(ArtifactScope.isSensitive(component: "prod.env"))
        #expect(ArtifactScope.isSensitive(component: ".mcp.json"))
        #expect(!ArtifactScope.isSensitive(component: "report.html"))
    }
}
