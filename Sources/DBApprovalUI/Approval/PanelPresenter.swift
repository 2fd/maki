import AppKit
import SwiftUI

/// Shows each request in a `PromptPanel`.
@MainActor
final class PanelPresenter: ApprovalPresenter {
    private var panel: PromptPanel?
    private let focus = FocusKeeper.shared

    func present(_ model: ApprovalModel) {
        if panel?.isVisible != true { focus.remember() }
        panel?.close()
        let height = NSScreen.main?.visibleFrame.height ?? 800
        let panel = PromptPanel(title: "Agent request", content: ApprovalView(model, availableHeight: height), focus: focus,
                                onCancel: { [weak model] in model?.deny() }, onVisibilityChange: { [weak model] in model?.visibilityChanged($0) },
                                onFrontChange: { [weak model] in model?.flow.frontChanged($0) })
        self.panel = panel
        model.flow.comeToFront = { [focus] in focus.activate() }
        panel.stayUnderDialogs { [weak model] in model?.flow.hasDialog == true }
        panel.present()
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: model.announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func dismiss() {
        panel?.close()
        panel = nil
        focus.restore()
    }
}
