import AppKit
import ObjectiveC

/// 비활성 창의 클릭도 앱까지 전달되게 한다 (macOS "first mouse").
/// 그 첫 클릭을 실제로 누를지 버릴지는 아래 ClickGuard 가 정한다.
enum FirstMouse {
    private static let imp: IMP = imp_implementationWithBlock({ (_: NSView, _: NSEvent?) -> Bool in true } as @convention(block) (NSView, NSEvent?) -> Bool)
    /// SwiftUI 쪽 뷰 클래스는 창이 뜬 뒤에야 로드되는 게 있어서 몇 번 더 적용한다
    static func enableRepeatedly() {
        enable()
        for d in [0.8, 2.5, 6.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { enable() } }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in enable() }
    }
    static func enable() {
        let sel = #selector(NSView.acceptsFirstMouse(for:))
        let imp = Self.imp
        // NSView 자체 + 이 메서드를 따로 덮어쓴 모든 화면 부품(SwiftUI 내부 뷰 포함)
        // 클래스 목록을 Swift 타입으로 바로 읽으면 일부 특수 클래스에서 앱이 죽는다 → 날 포인터로 읽는다
        var count: UInt32 = 0
        guard let list = objc_copyClassList(&count) else { return }
        let raw = UnsafeRawPointer(list).assumingMemoryBound(to: OpaquePointer.self)
        defer { free(UnsafeMutableRawPointer(mutating: raw)) }
        for i in 0..<Int(count) {
            let cls = unsafeBitCast(raw[i], to: AnyClass.self)
            guard isNSView(cls), let m = class_getInstanceMethod(cls, sel) else { continue }
            // 이 클래스가 직접 구현한 경우만 (상속받은 건 부모를 바꾸면 따라온다)
            if let sup = class_getSuperclass(cls), let sm = class_getInstanceMethod(sup, sel),
               method_getImplementation(sm) == method_getImplementation(m) { continue }
            if method_getImplementation(m) != imp { method_setImplementation(m, imp) }
        }
    }

    private static func isNSView(_ c: AnyClass) -> Bool {
        var k: AnyClass? = c
        while let cur = k {
            if ObjectIdentifier(cur) == ObjectIdentifier(NSView.self) { return true }
            k = class_getSuperclass(cur)
        }
        return false
    }
}

/// 다른 곳(다른 앱·메뉴 막대·위젯)을 눌렀다가 돌아오면 첫 클릭은 앱을 앞으로 가져오기만 한다.
/// (영상 위를 눌러 돌아올 때 멈춰 버리지 않게) 두 번째 클릭부터 눌린다.
@MainActor
enum ClickGuard {
    private static var away = false
    private static var monitors: [Any] = []

    static func install() {
        guard monitors.isEmpty else { return }
        // 다른 앱·메뉴 막대·제어 센터로 간 클릭
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { _ in
            MainActor.assumeIsolated { away = true }
        }) { monitors.append(m) }
        // ⌘Tab 처럼 클릭 없이 다른 앱으로 간 경우
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { away = true }
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: { e in
            MainActor.assumeIsolated { handle(e) }
        }) { monitors.append(m) }
    }

    private static func handle(_ e: NSEvent) -> NSEvent? {
        guard let w = e.window else { return e }
        // 우리 앱의 메뉴 막대 아이콘·다이내믹 아일랜드: 그대로 눌리고, 그다음 본 창 클릭은 앞으로 가져오기만
        if w.level.rawValue >= NSWindow.Level.statusBar.rawValue { away = true; return e }
        guard away, w.canBecomeMain else { return e }
        away = false
        // 닫기·최소화·확대 버튼은 바로 눌리게
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { w.standardWindowButton($0) }
        if buttons.contains(where: { $0.convert($0.bounds, to: nil).contains(e.locationInWindow) }) { return e }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        return nil
    }
}
