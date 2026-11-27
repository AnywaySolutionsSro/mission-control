/// Quoting for the single remote command string (`nc -U <socket>`).
public enum ShellQuote {
    private static let maxRemoteArgumentLength = 1024
    private static let remoteArgumentScalars: Set<Unicode.Scalar> = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/ @:+-".unicodeScalars
    )

    /// Wraps `s` in single quotes, encoding each `'` as `'\''`.
    ///
    /// This targets POSIX `sh`. The remote login shell may be fish or csh, where
    /// quoting rules differ, so callers building a remote command string must first
    /// check `isSafeRemoteArgument(_:)` and refuse arguments that fail it.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// True for 1…1024 characters drawn only from `A-Z a-z 0-9 . _ / space @ : + -`:
    /// no quotes, backslash, `$`, backtick, `~`, newline or NUL. Such an argument means
    /// the same thing inside single quotes in sh, bash, zsh, fish and csh.
    public static func isSafeRemoteArgument(_ s: String) -> Bool {
        !s.isEmpty
            && s.utf8.count <= maxRemoteArgumentLength
            && s.unicodeScalars.allSatisfy(remoteArgumentScalars.contains)
    }
}
