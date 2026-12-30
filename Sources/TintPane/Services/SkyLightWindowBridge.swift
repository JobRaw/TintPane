import CoreGraphics
import Darwin
import Foundation

/// 基于 macOS 底层窗口服务（SkyLight）的单窗实时查坐标与原子直移桥接（SIP 开启态可用）
/// 核心职责：
/// 1. 启动时动态加载 5 个核心符号，仅在符号缺失的极端环境下静默回退标准接口，绝不崩溃；
/// 2. 拖拽期间按屏幕最高刷新节拍提供微秒级单窗实时坐标直查，绕开全桌面窗口表序列化开销；
/// 3. 通过底层原子事务直接搬运我方进程自身创建的可见遮罩面板，省去常规 AppKit 移动 6~15ms 固有延迟；
/// 4. 零后台线程、零多余系统连接、零全局锁，绝不修改第三方进程窗口状态。
public final class SkyLightWindowBridge: @unchecked Sendable {
    public static let shared = SkyLightWindowBridge()

    // 源自 FelixKratz/JankyBorders (src/misc/extern.h) 与 koekeishiya/yabai (src/misc/extern.h) 核实的精确 C 签名
    private typealias SLSMainConnectionIDFunc = @convention(c) () -> Int32
    private typealias SLSGetWindowBoundsFunc = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> CGError
    private typealias SLSTransactionCreateFunc = @convention(c) (Int32) -> UnsafeMutableRawPointer?
    private typealias SLSTransactionMoveWindowWithGroupFunc = @convention(c) (UnsafeMutableRawPointer, UInt32, CGPoint) -> Void
    private typealias SLSTransactionCommitFunc = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void

    private static let skyLightFrameworkPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

    private struct ResolvedSymbols {
        let mainConnectionID: Int32
        let getWindowBounds: SLSGetWindowBoundsFunc
        let transactionCreate: SLSTransactionCreateFunc
        let transactionMoveWindowWithGroup: SLSTransactionMoveWindowWithGroupFunc
        let transactionCommit: SLSTransactionCommitFunc
    }

    private let symbols: ResolvedSymbols?

    private init() {
        self.symbols = Self.loadSymbols()
    }

    private static func loadSymbols() -> ResolvedSymbols? {
        guard let handle = dlopen(skyLightFrameworkPath, RTLD_LAZY) else {
            AppLogger.tracker.error("未能加载底层窗口服务动态库")
            return nil
        }

        func resolveRequired<T>(_ name: String, as type: T.Type) -> T? {
            guard let ptr = dlsym(handle, name) else {
                AppLogger.tracker.error("缺少底层窗口服务核心符号: \(name, privacy: .public)")
                return nil
            }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let mainConn = resolveRequired("SLSMainConnectionID", as: SLSMainConnectionIDFunc.self),
              let getBounds = resolveRequired("SLSGetWindowBounds", as: SLSGetWindowBoundsFunc.self),
              let txCreate = resolveRequired("SLSTransactionCreate", as: SLSTransactionCreateFunc.self),
              let txMove = resolveRequired("SLSTransactionMoveWindowWithGroup", as: SLSTransactionMoveWindowWithGroupFunc.self),
              let txCommit = resolveRequired("SLSTransactionCommit", as: SLSTransactionCommitFunc.self) else {
            return nil
        }

        let mainCID = mainConn()
        guard mainCID != 0 else {
            AppLogger.tracker.error("底层窗口服务主连接号无效")
            return nil
        }

        AppLogger.tracker.notice("底层窗口实时查窗与原子直移通道已启用: mainCID=\(mainCID, privacy: .public)")
        return ResolvedSymbols(
            mainConnectionID: mainCID,
            getWindowBounds: getBounds,
            transactionCreate: txCreate,
            transactionMoveWindowWithGroup: txMove,
            transactionCommit: txCommit
        )
    }

    /// 微秒级直查单个窗口在系统窗口服务中的实时 CG 坐标（左上角原点，避免全桌面窗口表序列化）
    public func windowBoundsCG(for windowID: CGWindowID) -> CGRect? {
        guard let symbols, windowID > 0 else { return nil }
        var frame = CGRect.zero
        let err = symbols.getWindowBounds(symbols.mainConnectionID, windowID, &frame)
        guard err == .success, frame.width >= 1, frame.height >= 1 else {
            return nil
        }
        return frame
    }

    /// 通过底层主连接原子事务亚毫秒直接搬运我方遮罩面板至指定 CG 左上角原点（绕过 AppKit setFrameOrigin 延迟）
    @discardableResult
    public func moveOverlayWindow(
        overlayWindowID: UInt32,
        toCGOrigin cgOrigin: CGPoint
    ) -> Bool {
        guard let symbols, overlayWindowID > 0 else { return false }
        guard let tx = symbols.transactionCreate(symbols.mainConnectionID) else {
            return false
        }
        // Apple Silicon 上底层事务搬运与提交均为无返回值调用，只要事务创建成功即视作提交完成
        symbols.transactionMoveWindowWithGroup(tx, overlayWindowID, cgOrigin)
        symbols.transactionCommit(tx, 0)
        Unmanaged<AnyObject>.fromOpaque(tx).release()
        return true
    }
}
