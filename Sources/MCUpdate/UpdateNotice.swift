/// The text added to the update prompt on a machine that runs the host.
public enum UpdateNotice {
    /// How many decisions wait for the user, and that they survive the restart (the store
    /// keeps them and in-flight hooks reconnect), or nil when none are pending.
    public static func pendingDecisions(_ count: Int) -> String? {
        switch count {
        case ...0: nil
        case 1: "1 decision is pending — it will survive the restart."
        default: "\(count) decisions are pending — they will survive the restart."
        }
    }
}
