public enum SessionNaming {
    private static let maxProjectLength = 40
    private static let idLength = 6
    private static let fallbackProject = "session"

    /// `<project slug, at most 40 chars>-<first 6 id chars>`, all in `[a-z0-9-]`.
    public static func name(project: String, id: String) -> String {
        var slug = slugify(project)
        slug = String(slug.prefix(maxProjectLength))
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = fallbackProject }
        let suffix = String(id.lowercased().unicodeScalars.filter(isAllowed).map(Character.init).prefix(idLength))
        return suffix.isEmpty ? slug : slug + "-" + suffix
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    /// Lowercase, runs of other characters collapse to one `-`, no leading `-`.
    private static func slugify(_ text: String) -> String {
        var result = ""
        for scalar in text.lowercased().unicodeScalars {
            if isAllowed(scalar) {
                result.unicodeScalars.append(scalar)
            } else if !result.isEmpty, !result.hasSuffix("-") {
                result.append("-")
            }
        }
        return result
    }
}
