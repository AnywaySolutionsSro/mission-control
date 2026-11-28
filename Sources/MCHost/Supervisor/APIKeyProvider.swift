protocol APIKeyProvider: Sendable { func apiKey() async -> String? }
