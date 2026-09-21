import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// TV Control 模式（AX 语义导航）：
///
/// 与 MouseMode 同范式：默认路径永远是用户的普通按钮绑定；本模式只在用户经
/// 「TV Control 模式开关」Action 显式触发、且前台 App 在 profileOptions 里
/// 允许（tvControlEnabled）时才接管。接管范围最小化：方向=在当前窗口可操作
/// AX 控件间移动语义焦点，OK=激活（AXPress，其次控件实际暴露的非菜单 action），
/// Back=退出。其余键（音量/语音/电源/TV 等）照常走普通映射。
///
/// AX 实测基线（tools/axprobe.swift）：Safari 按钮可 AXFocused+AXPress；系统设置
/// Sidebar 可聚焦，但部分 AXRow 写 AXFocused 返回 -25205（不支持组件焦点），只
/// 暴露 AXShowDefaultUI——「树里可见」≠「可聚焦」，激活必须按控件实际暴露的
/// action 走；且每次操作后树会漂移，element 引用必须重抓，不能跨事件复用。
///
/// 失败语义：进入条件不满足 → 不进入（事件放行普通绑定）；移动无候选 → 保持
/// 模式；激活失败/前台切换 → 退出模式且当前事件不重放（避免 AX 失败后普通键
/// 又发一遍 Return 造成重复触发）。绝不自动转鼠标点击。
final class TVControl: @unchecked Sendable {
    static let shared = TVControl()

    // MARK: - 方向候选（纯函数，SelfTest 覆盖）

    /// 候选控件的几何/状态子集（运行时从 AX 快照投影，测试用构造值）。
    struct Candidate: Equatable {
        let frame: CGRect
        var enabled: Bool = true
        var focusable: Bool = false
    }

    /// 方向候选评分（系数与 axprobe 实测一致）：
    ///   score = 主方向距离 + 2×垂直偏心 − 投影重叠奖励 − 可聚焦奖励，取最小。
    /// 重叠奖励让「同一列/行的下一个控件」赢过斜向更近的控件；可聚焦奖励在
    /// 平手时偏向文本框/按钮这类真正接受 AXFocused 的控件。
    static func nearestCandidate(from frame: CGRect, direction: RemoteKey,
                                 in candidates: [Candidate]) -> Int? {
        guard direction == .up || direction == .down
                || direction == .left || direction == .right else { return nil }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var best: (index: Int, score: Double)?
        for (index, node) in candidates.enumerated() {
            guard node.enabled else { continue }
            let other = CGPoint(x: node.frame.midX, y: node.frame.midY)
            let primary: CGFloat
            let cross: CGFloat
            switch direction {
            case .up:    primary = center.y - other.y; cross = abs(center.x - other.x)
            case .down:  primary = other.y - center.y; cross = abs(center.x - other.x)
            case .left:  primary = center.x - other.x; cross = abs(center.y - other.y)
            case .right: primary = other.x - center.x; cross = abs(center.y - other.y)
            default:     continue
            }
            guard primary > 0 else { continue }   // 自身/同中心容器主距离为 0，天然排除
            let overlap: CGFloat
            switch direction {
            case .up, .down:
                overlap = max(0, min(frame.maxX, node.frame.maxX) - max(frame.minX, node.frame.minX))
            case .left, .right:
                overlap = max(0, min(frame.maxY, node.frame.maxY) - max(frame.minY, node.frame.minY))
            default: overlap = 0
            }
            var score = Double(primary) + Double(cross) * 2
            if overlap > 0 { score -= 180 }
            if node.focusable { score -= 30 }
            if best == nil || score < best!.score { best = (index, score) }
        }
        return best?.index
    }

    // MARK: - 状态（全部由串行 q 保护；activeFlag 供 tap 回调热路径无阻塞读）

    private let q = DispatchQueue(label: "com.miremote.tvcontrol")
    private let activeFlag = OSAllocatedUnfairLock(initialState: false)
    private var allowedBundles: Set<String> = []
    private var session: Navigator?

    var isActive: Bool { activeFlag.withLock { $0 } }

    /// 状态钩子：GUI/CLI 接线（主线程回调）。note=进入成功提示 / 未进入原因 / 退出原因。
    nonisolated(unsafe) static var onStateChange: ((_ active: Bool, _ note: String?) -> Void)?

    // MARK: - 配置注入（AppServices.applyConfig）

    func applyConfig(_ config: MappingConfig) {
        // 只认 App profile（bundle id）；global 不做总开关——模式必须按 App 显式开启。
        let allowed = Set((config.profileOptions ?? [:]).compactMap { name, opts -> String? in
            (name != "global" && opts.tvControlEnabled == true) ? name : nil
        })
        q.async { [weak self] in
            guard let self else { return }
            self.allowedBundles = allowed
            // 配置侧关掉当前会话的 App：立即退出，不让模式残留在失效白名单上。
            if let nav = self.session, !allowed.contains(nav.bundleID) {
                self.deactivateLocked(reason: "TV Control 已在场景配置中关闭")
            }
        }
    }

    // MARK: - 进出模式（ActionRunner 调用）

    func toggle() {
        q.async {
            if self.session != nil {
                self.deactivateLocked(reason: "再次触发开关")
            } else {
                self.attemptActivateLocked()
            }
        }
    }

    /// 显式退出（逃生兜底/暂停遥控），幂等。
    func deactivate() {
        q.async { [weak self] in
            guard let self, self.session != nil else { return }
            self.deactivateLocked(reason: "TV Control 已退出")
        }
    }

    private func attemptActivateLocked() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier else {
            return notify(active: false, note: "TV Control 未进入：没有前台应用")
        }
        guard allowedBundles.contains(bundle) else {
            return notify(active: false, note: "TV Control 未进入：当前 App 未在场景配置中开启")
        }
        guard AXIsProcessTrusted() else {
            return notify(active: false, note: "TV Control 未进入：需要辅助功能权限")
        }
        // Electron/Chromium 的 AX 树默认关闭；先各写一次开启开关（对其他 app 无害）。
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        guard let nav = Navigator(app: app, axApp: axApp), nav.activate() else {
            return notify(active: false, note: "TV Control 未进入：当前窗口没有可操作的 AX 控件")
        }
        session = nav
        activeFlag.withLock { $0 = true }
        notify(active: true, note: "TV Control · \(app.localizedName ?? bundle)")
    }

    /// 仅在 q 上调用。
    private func deactivateLocked(reason: String) {
        session = nil
        activeFlag.withLock { $0 = false }
        notify(active: false, note: reason)
    }

    private func notify(active: Bool, note: String?) {
        NSLog("[TVControl] \(note ?? "")")
        if let hook = Self.onStateChange {
            DispatchQueue.main.async { hook(active, note) }
        }
    }

    // MARK: - 按键消费（MappingEngine._handle 调用，任意线程）

    /// true=事件已被本模式消费（普通映射不再处理）；false=与模式无关，照常映射。
    func handle(key: RemoteKey, isDown: Bool) -> Bool {
        q.sync { () -> Bool in
            guard let nav = session else { return false }
            // 前台 App 已变：AX element 只属于旧 App 的旧树，退出且本事件放行。
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != nav.pid {
                deactivateLocked(reason: "前台应用已切换")
                return false
            }
            switch key {
            case .up, .down, .left, .right:
                guard isDown else { return true }   // 吞 keyUp，避免状态机收到孤儿事件
                nav.move(key)
                return true
            case .ok:
                guard isDown else { return true }
                if !nav.press() { deactivateLocked(reason: "TV Control 已退出：控件激活失败") }
                return true   // 失败的当前事件也不重放
            case .back:
                if isDown { deactivateLocked(reason: "TV Control 已退出（返回键）") }
                return true
            default:
                return false   // 音量/语音/电源/TV 等保持普通绑定
            }
        }
    }

    // MARK: - AX 导航会话（全部在 q 上调用）

    private final class Navigator {
        let pid: pid_t
        let bundleID: String
        private let axApp: AXUIElement
        private var snapshot: Snapshot
        /// 最后一次锚定的控件 frame：新快照找不到焦点控件时按 frame 对齐找回
        ///（部分控件如系统设置侧栏行不接受 AXFocused，靠它维持导航锚点）。
        private var anchorFrame: CGRect?

        init?(app: NSRunningApplication, axApp: AXUIElement) {
            pid = app.processIdentifier
            bundleID = app.bundleIdentifier ?? ""
            self.axApp = axApp
            guard let snap = Self.capture(axApp: axApp) else { return nil }
            snapshot = snap
        }

        /// 进入模式：已有 AX 焦点直接沿用；没有则聚焦第一个候选（尽力而为，
        /// 失败不阻断进入——首次方向键会以 frame 对齐继续导航）。
        func activate() -> Bool {
            guard !snapshot.nodes.isEmpty else { return false }
            if snapshot.focusedIndex == nil,
               let first = snapshot.nodes.first(where: { $0.enabled }),
               AXUIElementSetAttributeValue(first.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                anchorFrame = first.frame
                usleep(150_000)
                refresh()
            }
            return true
        }

        /// 方向移动：重抓快照 → 定锚点 → 几何选候选 → 设 AXFocused。
        /// 无候选/设焦点失败只记日志并保持模式，绝不借机退出。
        func move(_ key: RemoteKey) {
            refresh()
            guard let current = anchorNode() else { return }
            let candidates = snapshot.nodes.map {
                TVControl.Candidate(frame: $0.frame, enabled: $0.enabled, focusable: $0.focusable)
            }
            guard let idx = TVControl.nearestCandidate(from: current.frame, direction: key, in: candidates) else {
                NSLog("[TVControl] \(key.rawValue) 方向没有更多候选控件")
                return
            }
            let target = snapshot.nodes[idx]
            if setFocused(target) {
                refresh()
            } else {
                // WebKit 网页节点（AXLink 等）实测不接受 AXFocused 写入（回读 false、
                // 树内焦点不变）。仍把目标记为“虚拟锚点”：后续方向以它的 frame 继续
                // 导航，OK 走它暴露的 AXPress——网页内链接/按钮可到达可激活，
                // 代价是这类节点没有视觉焦点高亮（AX 语义层面已闭环）。
                anchorFrame = target.frame
            }
        }

        /// OK 激活。失败返回 false → 模式退出（激活失败说明树已不可靠）。
        func press() -> Bool {
            refresh()
            guard let node = anchorNode(), let action = Self.activationAction(of: node) else { return false }
            guard AXUIElementPerformAction(node.element, action as CFString) == .success else { return false }
            usleep(150_000)
            refresh()
            return true
        }

        /// OK 的 action 选择：AXPress 优先；其次控件实际暴露的确认类次级 action
        ///（系统设置 AXRow 实测只有 AXShowDefaultUI/AXShowMenu，OK 走前者）。
        /// AXShowMenu 是右键菜单语义，绝不当 OK 用。
        private static func activationAction(of node: Node) -> String? {
            if node.actions.contains("AXPress") { return "AXPress" }
            for name in ["AXConfirm", "AXPick", "AXOpen", "AXShowDefaultUI"]
            where node.actions.contains(name) { return name }
            return nil
        }

        private func anchorNode() -> Node? {
            if let f = snapshot.focusedIndex {
                anchorFrame = snapshot.nodes[f].frame
                return snapshot.nodes[f]
            }
            guard let af = anchorFrame else { return nil }
            return snapshot.nodes.first {
                abs($0.frame.minX - af.minX) < 1 && abs($0.frame.minY - af.minY) < 1
            }
        }

        private func setFocused(_ node: Node) -> Bool {
            guard AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString,
                                                kCFBooleanTrue) == .success else { return false }
            usleep(150_000)   // 目标 App 刷新焦点需要一小会，立即回读不稳定（实测）
            return Self.boolAttr(node.element, kAXFocusedAttribute as CFString, default: false)
        }

        /// 每次操作都重抓快照：树 revision 会在操作后漂移，旧 element 引用可能失效。
        /// 抓取失败保留旧快照，失效 element 的后续 AX 调用走各自错误分支，不会崩溃。
        private func refresh() {
            if let snap = Self.capture(axApp: axApp) { snapshot = snap }
        }

        // MARK: 快照

        struct Node {
            let element: AXUIElement
            let role: String
            let label: String
            let frame: CGRect
            let enabled: Bool
            let focused: Bool
            let actions: [String]
            let focusable: Bool
        }

        struct Snapshot {
            let nodes: [Node]
            var focusedIndex: Int? { nodes.firstIndex { $0.focused } }
        }

        /// 真正的控件角色。容器类（窗口/分组/滚动区/列表外壳）即使带 action 也排除：
        /// 它们的 frame 罩住全部子控件，参与几何竞争会抢走候选；可导航的是其中的
        /// 行/按钮/文本框等叶子。AXRow/AXCell 保留——系统设置侧栏行的实测目标。
        private static let excludedContainerRoles: Set<String> = [
            "AXWindow", "AXApplication", "AXSplitGroup", "AXScrollArea", "AXGroup",
            "AXToolbar", "AXMenu", "AXMenuBar", "AXList", "AXTable", "AXOutline", "AXTabGroup",
        ]
        private static let actionableRoles: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
            "AXMenuItem", "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
            "AXRow", "AXCell", "AXLink", "AXSlider", "AXTab", "AXDisclosureTriangle",
            "AXIncrementor", "AXColorWell",
        ]
        /// BFS 上限与 FocusInput 一致：防巨型树卡住按键线程。
        private static let maxNodes = 2500
        private static let maxDepth = 14

        private static func capture(axApp: AXUIElement) -> Snapshot? {
            // 根锚定 focused window 并校验 role：锁屏/全屏过渡时 AX 会退回 Application 根
            //（axprobe 实测 rootRole=AXApplication 时菜单树占满 2500 上限，不可用）。
            var windowRef: CFTypeRef?
            var rootWindow: AXUIElement?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
               let windowRef {
                let candidate = windowRef as! AXUIElement
                if stringAttr(candidate, kAXRoleAttribute as CFString) == "AXWindow" { rootWindow = candidate }
            }
            if rootWindow == nil,
               let windows = arrayAttr(axApp, kAXWindowsAttribute as CFString) as? [AXUIElement] {
                rootWindow = windows.first { stringAttr($0, kAXRoleAttribute as CFString) == "AXWindow" }
            }
            guard let root = rootWindow else { return nil }
            let rootFrame = frameAttr(root)
            var nodes: [Node] = []
            var visited = 0

            func visit(_ el: AXUIElement, depth: Int) {
                guard depth <= maxDepth, visited < maxNodes else { return }
                visited += 1
                let role = stringAttr(el, kAXRoleAttribute as CFString)
                let actions = actionNames(el)
                let focusable = boolAttr(el, "AXFocusable" as CFString, default: false)
                if let frame = frameAttr(el), frame.width >= 2, frame.height >= 2 {
                    let inWindow = rootFrame.map { $0.intersects(frame) } ?? true
                    let actionable = !excludedContainerRoles.contains(role)
                        && (actionableRoles.contains(role) || focusable || !actions.isEmpty)
                    if inWindow, actionable {
                        nodes.append(Node(element: el,
                                          role: role,
                                          label: label(of: el),
                                          frame: frame,
                                          enabled: boolAttr(el, kAXEnabledAttribute as CFString, default: true),
                                          focused: boolAttr(el, kAXFocusedAttribute as CFString, default: false),
                                          actions: actions,
                                          focusable: focusable))
                    }
                }
                if let children = arrayAttr(el, kAXChildrenAttribute as CFString) as? [AXUIElement] {
                    for child in children { visit(child, depth: depth + 1) }
                }
            }
            visit(root, depth: 0)
            return Snapshot(nodes: nodes)
        }

        // MARK: AX 属性读取（失败一律回默认值，不让单个坏节点中断遍历）

        private static func stringAttr(_ el: AXUIElement, _ attr: CFString) -> String {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return "" }
            return ref as? String ?? ""
        }

        private static func boolAttr(_ el: AXUIElement, _ attr: CFString, default fallback: Bool) -> Bool {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success,
                  let number = ref as? NSNumber else { return fallback }
            return number.boolValue
        }

        private static func arrayAttr(_ el: AXUIElement, _ attr: CFString) -> [Any]? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return nil }
            return ref as? [Any]
        }

        /// 控件实际暴露的 action 列表。macOS 头文件没有 kAXActionsAttribute 常量，
        /// 走专门的 CopyActionNames API（与 axprobe 实测一致）。
        private static func actionNames(_ el: AXUIElement) -> [String] {
            var raw: CFArray?
            guard AXUIElementCopyActionNames(el, &raw) == .success,
                  let names = raw as? [String] else { return [] }
            return names
        }

        private static func frameAttr(_ el: AXUIElement) -> CGRect? {
            var posRef: CFTypeRef?, sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let pos = posRef, let size = sizeRef,
                  CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero, extent = CGSize.zero
            guard AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
            return CGRect(origin: origin, size: extent)
        }

        private static func label(of el: AXUIElement) -> String {
            [kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString,
             kAXHelpAttribute as CFString, kAXPlaceholderValueAttribute as CFString]
                .compactMap { name -> String? in
                    let s = stringAttr(el, name)
                    return s.isEmpty ? nil : s
                }
                .joined(separator: " ")
        }
    }
}
