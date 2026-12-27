import AppKit
import DBAgent
import DBCore
import DBDesign
import SwiftUI
import UniformTypeIdentifiers

/// The CLI mode tab of the settings window (SET-3).
public struct AgentSettingsView: View {
    private let model: AgentSettingsModel
    private let showActivity: () -> Void
    @State private var isChoosingFolder = false
    @State private var hasCopiedPath = false

    /// - Parameter showActivity: opens the window with `AgentActivityView`.
    public init(_ model: AgentSettingsModel, showActivity: @escaping () -> Void) {
        self.model = model
        self.showActivity = showActivity
    }

    public var body: some View {
        Form {
            access
            if !model.standing.isEmpty { standing }
            approval
            tool
            SkillSection(model: model)
            sandbox
        }
        .formStyle(.grouped)
        .task { await model.load() }
        .task {
            repeat { model.lookAtStanding(); model.lookAtTouchID() } while (try? await Task.sleep(for: .seconds(2))) != nil
        }
        // The files may have changed meanwhile, for example to make place for the skill.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.lookAtFiles() }
        .fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let folder) = result { model.install(in: folder) }
        }
    }

    // MARK: Access

    private var access: some View {
        Section {
            Toggle(isOn: Binding(get: { model.policy.isPaused }, set: { isPaused in change(.pause) { $0.isPaused = isPaused } })) {
                Text("Pause CLI mode")
                Text("Refuses every request, including the ones that wait.")
            }
            .disabled(model.store.loadProblem != nil)
            if let alarm = model.store.alarm { ProblemLabel(alarm.explanation) }
            problem(of: .pause)
            LabeledContent {
                Button("Show activity", action: showActivity)
            } label: {
                Text("Activity")
                Text("Every request, also the ones that run without asking you, and how it ended.")
            }
            if let problem = model.store.loadProblem { ProblemLabel("The settings of the CLI mode could not be read, so it is paused. \(problem)") }
        }
    }

    // MARK: Approved for a while

    private var standing: some View {
        Section {
            ForEach(model.standing) { approval in
                LabeledContent {
                    Button("End") { model.endStanding(approval.id) }.accessibilityLabel("End the approval of \(approval.who) in \(approval.connectionName)")
                } label: {
                    Text(approval.who).lineLimit(1).truncationMode(.middle)
                    Text("\(approval.what) · \(approval.place) · \(approval.end)").lineLimit(2)
                }
            }
        } header: {
            Text("Approved for a while")
        } footer: {
            SettingsFootnote("These do not ask you again. They also end if you pause the CLI mode, change the connection, or quit \(AppIdentity.appName).")
        }
    }

    // MARK: Approval

    private var approval: some View {
        Section {
            Picker(selection: Binding(get: { model.policy.suggestedDuration }, set: { duration in change(.approval) { $0.suggestedDuration = duration } })) {
                ForEach(ApprovalDuration.groups, id: \.self) { group in Section { ForEach(group, id: \.self) { Text($0.displayName).tag($0) } } }
            } label: {
                Text("Default duration")
                Text("What the approval window suggests. A connection can have its own.")
            }
            Picker("Requests expire after", selection: Binding(get: { model.policy.approvalTimeout }, set: { limit in change(.approval) { $0.approvalTimeout = limit } })) {
                ForEach(options(AgentSettingsModel.timeouts, model.policy.approvalTimeout), id: \.self) {
                    Text(Duration.seconds($0), format: .units(allowed: [.minutes, .seconds], width: .wide)).tag($0)
                }
            }
            Picker(selection: Binding(get: { model.policy.maximumRows }, set: { limit in change(.approval) { $0.maximumRows = limit } })) {
                ForEach(options(AgentSettingsModel.rowLimits, model.policy.maximumRows), id: \.self) { Text($0.formatted()).tag($0) }
            } label: {
                Text("Most rows per request")
                Text("Agents can ask for fewer. Extra rows are left out.")
            }
            Toggle(isOn: Binding(get: { model.approvesWithTouchID }, set: { isOn in Task { await model.setApprovesWithTouchID(isOn) } })) {
                Text("Approve with Touch ID")
                if let problem = model.touchIDProblem {
                    Text("\(problem.explanation) Until it is, an Allow button approves.")
                } else {
                    Text("If it’s off, an Allow button approves. A program that can control your Mac can click it too.")
                }
            }
            .disabled(model.touchIDProblem != nil)
            problem(of: .approval)
        } header: {
            Text("Approval")
        } footer: {
            SettingsFootnote("You approve each request, one by one, unless the CLI mode of its connection allows it or you approved it for a while. Changes that give agents more freedom need Touch ID, or your macOS password without it.")
        }
        .disabled(model.isChangingPolicy || model.store.loadProblem != nil)
    }

    private func change(_ part: AgentSettingsModel.PolicyPart, _ change: @escaping (inout AgentPolicy) -> Void) { Task { await model.change(part, change) } }

    @ViewBuilder private func problem(of part: AgentSettingsModel.PolicyPart) -> some View {
        if let problem = model.policyProblem, problem.part == part { ProblemLabel(problem.text) }
    }

    /// A value that is not in the list, for example from another version, is still shown.
    private func options<Value: Hashable & Comparable>(_ values: [Value], _ current: Value) -> [Value] {
        values.contains(current) ? values : (values + [current]).sorted()
    }

    // MARK: Command line tool

    private var tool: some View {
        Section {
            LabeledContent {
                HStack(spacing: Spacing.small) {
                    if let installation = model.installation {
                        if installation.isOutdated { Button("Update link") { model.install(in: installation.folder) } }
                        Button("Remove", action: model.uninstall)
                    } else {
                        Button("Choose folder…") { isChoosingFolder = true }
                        Button("Install in \(model.shown(model.suggestedFolder))") { model.install(in: model.suggestedFolder) }
                    }
                }
            } label: {
                Text(verbatim: model.tool.name).font(.system(size: 13, design: .monospaced))
                Text(toolStatus)
            }
            if let problem = model.toolProblem { ProblemLabel(problem) }
        } header: {
            Text("Command line tool")
        } footer: {
            SettingsFootnote("Installs a link, without an administrator. The folder has to be in your PATH.")
        }
    }

    private var toolStatus: String {
        guard let installation = model.installation else { return "Not installed" }
        let folder = model.shown(installation.folder)
        return installation.isOutdated ? "The link in \(folder) points to another copy of \(AppIdentity.appName)." : "Installed in \(folder)"
    }

    // MARK: Sandbox

    private var sandbox: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                Text(verbatim: model.socketPath)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Palette.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Path of the socket")
                    .accessibilityValue(model.socketPath)
                Button(hasCopiedPath ? "Copied" : "Copy path", action: copyPath)
            }
        } header: {
            Text("Agents in a sandbox")
        } footer: {
            SettingsFootnote("\(model.tool.name) talks to \(AppIdentity.appName) through this Unix socket. If your agent runs in a sandbox, add the path to the sockets that it allows. Opening it doesn’t give agents more permissions.")
        }
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        hasCopiedPath = NSPasteboard.general.setString(model.socketPath, forType: .string)
        Task {
            try? await Task.sleep(for: .seconds(2))
            hasCopiedPath = false
        }
    }
}
