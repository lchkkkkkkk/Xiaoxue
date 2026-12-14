import AppKit
import ApplicationServices

@MainActor
enum VoiceChat {
    enum Outcome {
        case started, needsAccessibility, needsMicrophoneClick, failed
    }

    private static let appIdentifier = "com.openai.codex"
    private static let newChatURL = URL(string: "codex://threads/new?mode=codex")!
    nonisolated private static let newChatHeadings: Set<String> = [
        "What should we build?", "我们要构建什么？", "我們要建置什麼？", "你想建立什麼？",
    ]
    nonisolated private static let emptyComposerLabels: Set<String> = [
        "Ask anything", "Message Codex", "随心输入", "想問什麼都可以",
    ]
    nonisolated private static let dictateLabels: Set<String> = ["Dictate", "听写", "聽寫"]

    static func open() async -> Outcome {
        let workspace = NSWorkspace.shared
        guard let appURL = workspace.urlForApplication(withBundleIdentifier: appIdentifier),
              let app = try? await workspace.open(
                [newChatURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()
              ) else { return .failed }

        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let pid = app.processIdentifier
        let started = await Task.detached { await startDictation(in: pid) }.value
        return started ? .started : .needsMicrophoneClick
    }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    nonisolated private static func startDictation(in pid: pid_t) async -> Bool {
        // Launch Services returns before Codex finishes navigating to the new draft.
        try? await Task.sleep(for: .milliseconds(350))
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.25)

        for _ in 0..<25 {
            if let window = elementAttribute(application, kAXFocusedWindowAttribute),
               let mic = newChatMicrophone(in: window) {
                return AXUIElementPerformAction(mic, kAXPressAction as CFString) == .success
            }
            try? await Task.sleep(for: .milliseconds(160))
        }
        return false
    }

    nonisolated private static func newChatMicrophone(in window: AXUIElement) -> AXUIElement? {
        var pending = [window]
        var remaining = 800
        var isNewChat = false
        var microphone: AXUIElement?
        while remaining > 0, let element = pending.popLast() {
            remaining -= 1
            let role = attribute(element, kAXRoleAttribute) as? String
            if role == kAXHeadingRole || role == kAXStaticTextRole {
                isNewChat = isNewChat || [kAXTitleAttribute, kAXValueAttribute].contains {
                    guard let text = attribute(element, $0) as? String else { return false }
                    return newChatHeadings.contains(text)
                }
            } else if role == kAXTextAreaRole,
                      let label = attribute(element, kAXDescriptionAttribute) as? String,
                      emptyComposerLabels.contains(label),
                      (attribute(element, kAXValueAttribute) as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isNewChat = true
            } else if role == kAXButtonRole, microphone == nil {
                if [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: {
                    guard let label = attribute(element, $0) as? String else { return false }
                    return dictateLabels.contains(label)
                }) {
                    microphone = element
                }
            }
            if isNewChat, let microphone { return microphone }
            let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            pending.append(contentsOf: children)
        }
        return nil
    }

    nonisolated private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    nonisolated private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
