import Foundation
import AppKit
import ApplicationServices

/// 只读/显式动作的 AX 树探针：验证快照、几何方向候选、AXFocused 和 AXPress。
/// 默认只读取；只有传 --press 才会执行控件动作。

private enum Direction: String {
    case up, down, left, right
}

private final class Node {
    let id: Int
    let path: String
    let element: AXUIElement
    let role: String
    let title: String
    let identifier: String
    let label: String
    let frame: CGRect
    let enabled: Bool
    let focused: Bool
    let actions: [String]
    let focusable: Bool

    init(id: Int, path: String, element: AXUIElement, role: String, title: String,
         identifier: String, label: String, frame: CGRect, enabled: Bool,
         focused: Bool, actions: [String], focusable: Bool) {
        self.id = id
        self.path = path
        self.element = element
        self.role = role
        self.title = title
        self.identifier = identifier
        self.label = label
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.actions = actions
        self.focusable = focusable
    }
}

private final class Snapshot {
    let revision: Int
    let app: NSRunningApplication
    let root: AXUIElement
    let rootFrame: CGRect?
    let nodes: [Node]

    init(revision: Int, app: NSRunningApplication, root: AXUIElement,
         rootFrame: CGRect?, nodes: [Node]) {
        self.revision = revision
        self.app = app
        self.root = root
        self.rootFrame = rootFrame
        self.nodes = nodes
    }

    var focused: Node? { nodes.first(where: { $0.focused }) }
}

private let actionableRoles: Set<String> = [
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuItem",
    "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXList",
    "AXTable", "AXRow", "AXOutline", "AXLink", "AXSlider", "AXTabGroup",
    "AXTab", "AXDisclosureTriangle", "AXIncrementor", "AXColorWell"
]

private func value(of element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute, &result) == .success else { return nil }
    return result
}

private func stringValue(_ element: AXUIElement, _ attribute: CFString) -> String {
    (value(of: element, attribute) as? String) ?? ""
}

private func boolValue(_ element: AXUIElement, _ attribute: CFString, default fallback: Bool) -> Bool {
    guard let raw = value(of: element, attribute), CFGetTypeID(raw) == CFBooleanGetTypeID() else {
        return fallback
    }
    return (raw as? NSNumber)?.boolValue ?? fallback
}

private func frameValue(_ element: AXUIElement) -> CGRect? {
    guard let positionRaw = value(of: element, kAXPositionAttribute as CFString),
          let sizeRaw = value(of: element, kAXSizeAttribute as CFString),
          CFGetTypeID(positionRaw) == AXValueGetTypeID(),
          CFGetTypeID(sizeRaw) == AXValueGetTypeID() else { return nil }
    let position = positionRaw as! AXValue
    let size = sizeRaw as! AXValue
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position, .cgPoint, &origin),
          AXValueGetValue(size, .cgSize, &extent),
          extent.width >= 2, extent.height >= 2 else { return nil }
    return CGRect(origin: origin, size: extent)
}

private func actionNames(_ element: AXUIElement) -> [String] {
    var raw: CFArray?
    guard AXUIElementCopyActionNames(element, &raw) == .success,
          let names = raw as? [String] else { return [] }
    return names.sorted()
}

private func compact(_ text: String, maxLength: Int = 72) -> String {
    let value = text.replacingOccurrences(of: "\n", with: " ")
    return value.count > maxLength ? String(value.prefix(maxLength)) + "…" : value
}

private func label(of element: AXUIElement) -> String {
    [kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString,
     kAXHelpAttribute as CFString, kAXPlaceholderValueAttribute as CFString,
     kAXIdentifierAttribute as CFString]
        .compactMap { stringValue(element, $0).isEmpty ? nil : stringValue(element, $0) }
        .joined(separator: " ")
}

private func isVisible(_ frame: CGRect, within rootFrame: CGRect?) -> Bool {
    guard frame.width >= 2, frame.height >= 2 else { return false }
    if let rootFrame { return rootFrame.intersects(frame) }
    return frame.maxX > 0 && frame.maxY > 0
}

private func runningApplication(identifier: String?) -> NSRunningApplication? {
    if let identifier {
        return NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == identifier || $0.localizedName == identifier
        }
    }
    return NSWorkspace.shared.frontmostApplication
}

private func capture(app: NSRunningApplication, revision: Int) -> Snapshot? {
    let appElement = AXUIElementCreateApplication(app.processIdentifier)
    var windowRaw: CFTypeRef?
    var rootWindow: AXUIElement?
    if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRaw) == .success,
       let windowRaw {
        let candidate = windowRaw as! AXUIElement
        if stringValue(candidate, kAXRoleAttribute as CFString) == "AXWindow" {
            rootWindow = candidate
        }
    }
    if rootWindow == nil,
       let windows = value(of: appElement, kAXWindowsAttribute as CFString) as? [AXUIElement] {
        rootWindow = windows.first { stringValue($0, kAXRoleAttribute as CFString) == "AXWindow" }
    }
    let root = rootWindow ?? appElement
    let rootFrame = frameValue(root)
    var nodes: [Node] = []
    var nextID = 0
    var visited = 0
    var roleCounts: [String: Int] = [:]

    func visit(_ element: AXUIElement, path: String, depth: Int) {
        guard depth <= 14, visited < 2500 else { return }
        visited += 1
        let role = stringValue(element, kAXRoleAttribute as CFString)
        roleCounts[role, default: 0] += 1
        let actions = actionNames(element)
        let focusable = boolValue(element, "AXFocusable" as CFString, default: false)
        guard let frame = frameValue(element), isVisible(frame, within: rootFrame) else {
            if let children = value(of: element, kAXChildrenAttribute as CFString) as? [AXUIElement] {
                for (index, child) in children.enumerated() {
                    visit(child, path: "\(path)/\(index)", depth: depth + 1)
                }
            }
            return
        }

        let actionable = actionableRoles.contains(role) || focusable || !actions.isEmpty
        if actionable {
            let title = stringValue(element, kAXTitleAttribute as CFString)
            let identifier = stringValue(element, kAXIdentifierAttribute as CFString)
            nodes.append(Node(
                id: nextID,
                path: path,
                element: element,
                role: role,
                title: title,
                identifier: identifier,
                label: label(of: element),
                frame: frame,
                enabled: boolValue(element, kAXEnabledAttribute as CFString, default: true),
                focused: boolValue(element, kAXFocusedAttribute as CFString, default: false),
                actions: actions,
                focusable: focusable
            ))
            nextID += 1
        }
        guard let children = value(of: element, kAXChildrenAttribute as CFString) as? [AXUIElement] else { return }
        for (index, child) in children.enumerated() {
            visit(child, path: "\(path)/\(index)", depth: depth + 1)
        }
    }

    visit(root, path: "0", depth: 0)
    let snapshot = Snapshot(revision: revision, app: app, root: root, rootFrame: rootFrame, nodes: nodes)
    let roles = roleCounts.sorted { $0.key < $1.key }
        .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    let rootRole = stringValue(root, kAXRoleAttribute as CFString)
    print("SNAPSHOT revision=\(revision) rootRole=\(rootRole) window=\(rootWindow != nil) visited=\(visited) actionable=\(nodes.count) roles=\(roles)")
    return snapshot
}

private func directionCandidate(from current: Node, direction: Direction, nodes: [Node]) -> (node: Node, score: Double)? {
    let center = CGPoint(x: current.frame.midX, y: current.frame.midY)
    let candidates = nodes.filter { node in
        guard node.id != current.id, node.enabled else { return false }
        let other = CGPoint(x: node.frame.midX, y: node.frame.midY)
        switch direction {
        case .up: return other.y < center.y
        case .down: return other.y > center.y
        case .left: return other.x < center.x
        case .right: return other.x > center.x
        }
    }
    guard !candidates.isEmpty else { return nil }

    func score(_ node: Node) -> Double {
        let other = CGPoint(x: node.frame.midX, y: node.frame.midY)
        let primary: CGFloat
        let cross: CGFloat
        switch direction {
        case .up:
            primary = center.y - other.y; cross = abs(center.x - other.x)
        case .down:
            primary = other.y - center.y; cross = abs(center.x - other.x)
        case .left:
            primary = center.x - other.x; cross = abs(center.y - other.y)
        case .right:
            primary = other.x - center.x; cross = abs(center.y - other.y)
        }
        let perpendicularOverlap: CGFloat
        switch direction {
        case .up, .down:
            perpendicularOverlap = max(0, min(current.frame.maxX, node.frame.maxX)
                - max(current.frame.minX, node.frame.minX))
        case .left, .right:
            perpendicularOverlap = max(0, min(current.frame.maxY, node.frame.maxY)
                - max(current.frame.minY, node.frame.minY))
        }
        let overlapBonus = perpendicularOverlap > 0 ? 180.0 : 0.0
        let roleBonus = node.focusable ? 30.0 : 0.0
        return Double(primary) + Double(cross) * 2.0 - overlapBonus - roleBonus
    }
    return candidates.map { ($0, score($0)) }.min { $0.score < $1.score }
}

private func setFocus(_ node: Node) -> Bool {
    let result = AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard result == .success else {
        print("SET_FOCUS id=\(node.id) result=\(result.rawValue)")
        return false
    }
    usleep(150_000)
    let focused = boolValue(node.element, kAXFocusedAttribute as CFString, default: false)
    print("SET_FOCUS id=\(node.id) role=\(node.role) label=\"\(compact(node.label))\" verified=\(focused)")
    return focused
}

private func performPress(_ node: Node) -> Bool {
    guard node.actions.contains(kAXPressAction as String) else {
        print("PRESS id=\(node.id) skipped=no_AXPress_action actions=\(node.actions.joined(separator: ","))")
        return false
    }
    let result = AXUIElementPerformAction(node.element, kAXPressAction as CFString)
    print("PRESS id=\(node.id) role=\(node.role) label=\"\(compact(node.label))\" result=\(result.rawValue)")
    return result == .success
}

private func performSecondaryAction(_ node: Node, action: String) -> Bool {
    guard node.actions.contains(action) else {
        print("ACTION id=\(node.id) skipped=action_not_exposed action=\(action) actions=\(node.actions.joined(separator: ","))")
        return false
    }
    let result = AXUIElementPerformAction(node.element, action as CFString)
    print("ACTION id=\(node.id) role=\(node.role) label=\"\(compact(node.label))\" action=\(action) result=\(result.rawValue)")
    return result == .success
}

func printUsage() -> Never {
    print("Usage: axprobe [bundle-id-or-app-name] [--move up|down|left|right] [--target label] [--target-role role] [--press|--action action]")
    print("Default is read-only. --press requires --target or a current AX-focused node.")
    exit(2)
}

let arguments = Array(CommandLine.arguments.dropFirst())
var appIdentifier: String?
private var moveDirection: Direction?
private var targetText: String?
private var targetRole: String?
private var actionName: String?
private var shouldPress = false
var index = 0
while index < arguments.count {
    let argument = arguments[index]
    switch argument {
    case "--move":
        index += 1
        guard index < arguments.count, let direction = Direction(rawValue: arguments[index]) else { printUsage() }
        moveDirection = direction
    case "--target":
        index += 1
        guard index < arguments.count else { printUsage() }
        targetText = arguments[index]
    case "--target-role":
        index += 1
        guard index < arguments.count else { printUsage() }
        targetRole = arguments[index]
    case "--action":
        index += 1
        guard index < arguments.count else { printUsage() }
        actionName = arguments[index]
    case "--press":
        shouldPress = true
    case "--help", "-h":
        printUsage()
    default:
        guard appIdentifier == nil else { printUsage() }
        appIdentifier = argument
    }
    index += 1
}

guard let app = runningApplication(identifier: appIdentifier) else {
    print("ERROR running app not found: \(appIdentifier ?? "frontmost")")
    exit(1)
}
if appIdentifier != nil {
    _ = app.activate(options: [])
    usleep(200_000)
}

print("APP bundle=\(app.bundleIdentifier ?? "?") name=\(app.localizedName ?? "?") pid=\(app.processIdentifier)")
var revision = 1
guard var snapshot = capture(app: app, revision: revision) else { exit(1) }

private let selected: Node?
if let targetRole {
    selected = snapshot.nodes.first { $0.role == targetRole && $0.enabled }
    if let selected { print("TARGET id=\(selected.id) role=\(selected.role) label=\"\(compact(selected.label))\"") }
    else { print("TARGET role not found: \(targetRole)") }
} else if let targetText {
    let needle = targetText.lowercased()
    selected = snapshot.nodes.first {
        $0.label.lowercased().contains(needle)
            || $0.title.lowercased().contains(needle)
            || $0.identifier.lowercased().contains(needle)
    }
    if let selected { print("TARGET id=\(selected.id) role=\(selected.role) label=\"\(compact(selected.label))\"") }
    else { print("TARGET not found: \(targetText)") }
} else {
    selected = snapshot.focused
}

private var active = selected
if moveDirection == nil, (targetText != nil || targetRole != nil), let selected {
    _ = setFocus(selected)
    revision += 1
    if let refreshed = capture(app: app, revision: revision) {
        snapshot = refreshed
        active = refreshed.nodes.first(where: { $0.id == selected.id }) ?? refreshed.focused
        let focusedText = snapshot.focused.map { String($0.id) } ?? "none"
        print("REFRESH focused=\(focusedText)")
    }
}
if let moveDirection, let current = active {
    if let candidate = directionCandidate(from: current, direction: moveDirection, nodes: snapshot.nodes) {
        let scoreText = String(format: "%.1f", candidate.score)
        print("MOVE direction=\(moveDirection.rawValue) from=\(current.id) to=\(candidate.node.id) score=\(scoreText)")
        _ = setFocus(candidate.node)
        revision += 1
        if let refreshed = capture(app: app, revision: revision) {
            snapshot = refreshed
            active = refreshed.nodes.first(where: { $0.id == candidate.node.id }) ?? refreshed.focused
            let focusedText = snapshot.focused.map { String($0.id) } ?? "none"
            print("REFRESH focused=\(focusedText)")
        }
    } else {
        print("MOVE direction=\(moveDirection.rawValue) no_candidate_from=\(current.id)")
    }
} else if let moveDirection {
    print("MOVE direction=\(moveDirection.rawValue) skipped=no_focused_node")
}

if let actionName {
    guard let active else {
        print("ACTION skipped=no_target")
        exit(1)
    }
    _ = performSecondaryAction(active, action: actionName)
    revision += 1
    _ = capture(app: app, revision: revision)
}

if shouldPress {
    guard let active else {
        print("PRESS skipped=no_target")
        exit(1)
    }
    _ = performPress(active)
    revision += 1
    _ = capture(app: app, revision: revision)
}
