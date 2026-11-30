import Testing
@testable import MCHost

/// `Dictionary(firstOfEachKey:)` and `withValue(_:forKey:)`, which the Supervisor and the
/// doctor build their lookups with.
@Suite struct DictionaryFirstOfEachKeyTests {
    @Test func aRepeatedKeyKeepsItsFirstValueAndNeverTraps() {
        let pairs = [("a", 1), ("b", 2), ("a", 3)]
        #expect(Dictionary(firstOfEachKey: pairs) == ["a": 1, "b": 2])
        #expect(Dictionary<String, Int>(firstOfEachKey: []).isEmpty)
    }

    @Test func aValueSetOnACopyReplacesOnlyThatKeyOfTheCopy() {
        let original = ["a": 1, "b": 2]
        #expect(original.withValue(9, forKey: "a") == ["a": 9, "b": 2])
        #expect(original.withValue(3, forKey: "c") == ["a": 1, "b": 2, "c": 3])
        #expect(original == ["a": 1, "b": 2])
    }
}
