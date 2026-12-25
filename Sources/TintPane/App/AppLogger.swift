import OSLog

/// 全工程统一结构化日志入口（按业务子域分流，便于通过系统日志工具按子系统检索）
public enum AppLogger {
    public static let subsystem = "com.tintpane.app"

    public static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
    public static let permission = Logger(subsystem: subsystem, category: "permission")
    public static let config = Logger(subsystem: subsystem, category: "config")
    public static let tracker = Logger(subsystem: subsystem, category: "tracker")
    public static let matcher = Logger(subsystem: subsystem, category: "matcher")
    public static let overlay = Logger(subsystem: subsystem, category: "overlay")
    public static let hotkey = Logger(subsystem: subsystem, category: "hotkey")
}
