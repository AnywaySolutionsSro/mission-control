import Foundation

/// The version line shown in the app ("AI Mission Control 1.00.00").
public enum AppVersion {
    static let developmentLabel = "AI Mission Control (development build)"

    /// Releases are MAJOR.MINOR.PATCH with two-digit MINOR and PATCH and no leading zero in
    /// MAJOR; anything else in
    /// Info.plist is shown as a development build rather than displayed verbatim.
    public static func label(info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String,
              version.wholeMatch(of: /(0|[1-9][0-9]*)\.[0-9]{2}\.[0-9]{2}/) != nil
        else { return developmentLabel }
        return "AI Mission Control \(version)"
    }
}
