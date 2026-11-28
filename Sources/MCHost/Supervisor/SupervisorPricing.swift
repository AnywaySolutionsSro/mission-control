import Foundation

/// Token counts of one Messages API response (`usage`).
public struct SupervisorUsage: Codable, Sendable, Equatable {
    public var inputTokens = 0
    public var outputTokens = 0
    public var cacheReadTokens = 0
    public var cacheCreationTokens = 0

    public init() {}

    static func + (lhs: SupervisorUsage, rhs: SupervisorUsage) -> SupervisorUsage {
        var sum = SupervisorUsage()
        sum.inputTokens = lhs.inputTokens + rhs.inputTokens
        sum.outputTokens = lhs.outputTokens + rhs.outputTokens
        sum.cacheReadTokens = lhs.cacheReadTokens + rhs.cacheReadTokens
        sum.cacheCreationTokens = lhs.cacheCreationTokens + rhs.cacheCreationTokens
        return sum
    }
}

/// List prices in USD per million tokens, used to ESTIMATE what each request costs.
///
/// Source: anthropic.com/pricing, list prices as read for the Haiku and Sonnet tiers on
/// 2026-11-28 (Haiku $1 in / $5 out, Sonnet $3 in / $15 out; cache reads 0.1x input, cache
/// writes 1.25x input). They are estimates, not the bill: the ledger adds a 5 % margin and
/// the hard stop sits below the cap. Re-check them when a model or price changes; an
/// unknown model is priced at the highest rate here.
struct ModelPrice: Equatable, Sendable {
    let inputPerMTok: Double
    let outputPerMTok: Double
    var cacheReadPerMTok: Double { inputPerMTok * 0.1 }
    var cacheWritePerMTok: Double { inputPerMTok * 1.25 }

    static let table: [String: ModelPrice] = [
        "claude-haiku-5-5": ModelPrice(inputPerMTok: 1, outputPerMTok: 5),
        "claude-sonnet-5-5": ModelPrice(inputPerMTok: 3, outputPerMTok: 15),
    ]
    static let fallback = ModelPrice(inputPerMTok: 3, outputPerMTok: 15)

    static func of(_ model: String) -> ModelPrice {
        table[model] ?? fallback
    }

    /// The estimated list cost of `usage`, without the margin.
    func cost(_ usage: SupervisorUsage) -> Double {
        (Double(usage.inputTokens) * inputPerMTok + Double(usage.outputTokens) * outputPerMTok
            + Double(usage.cacheReadTokens) * cacheReadPerMTok
            + Double(usage.cacheCreationTokens) * cacheWritePerMTok) / 1_000_000
    }

    /// The most a request could cost: its whole body read as input at about three bytes per
    /// token (an overestimate), written to the cache, plus `maxTokens` of output.
    func worstCase(requestBytes: Int, maxTokens: Int) -> Double {
        let input = Double(requestBytes / 3 + 1)
        return (input * cacheWritePerMTok + Double(maxTokens) * outputPerMTok) / 1_000_000
    }
}
