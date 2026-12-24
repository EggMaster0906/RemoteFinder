import os

/// RemoteKit 共用的 `os.Logger` 設定
public enum RemoteKitLog {
    public static let subsystem = "com.eggmaster.RemoteFinder"

    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
