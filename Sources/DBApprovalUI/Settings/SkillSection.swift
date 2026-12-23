import DBAgent
import DBCore
import DBDesign
import SwiftUI

/// The skill that teaches agents to use the tool (CLI-8).
struct SkillSection: View {
    /// What would be lost with the edits of somebody.
    private enum Question: Identifiable {
        case replace, remove
        var id: Self { self }
    }

    let model: AgentSettingsModel
    @State private var question: Question?

    var body: some View {
        Section {
            LabeledContent {
                HStack(spacing: Spacing.small) { buttons }
            } label: {
                Text(verbatim: model.tool.name).font(.system(size: 13, design: .monospaced))
                Text(status)
            }
            if let problem = model.skillProblem { ProblemLabel(problem) }
        } header: {
            Text("Skill for agents")
        } footer: {
            SettingsFootnote("Teaches agents when to use \(model.tool.name) and how. It goes in \(folder)\(link). Agents without skills can run “\(model.tool.name) guide”.")
        }
        .confirmationDialog(question == .replace ? "Replace the edited skill?" : "Remove the edited skill?", isPresented: isAsking, presenting: question) { question in
            switch question {
            case .replace: Button("Replace", role: .destructive) { model.installSkill(replacingEdits: true) }
            case .remove: Button("Remove", role: .destructive) { model.removeSkill(discardingEdits: true) }
            }
        } message: { _ in
            Text("The changes in \(model.shown(model.skill.file)) will be lost.")
        }
    }

    private var isAsking: Binding<Bool> { Binding { question != nil } set: { if !$0 { question = nil } } }

    @ViewBuilder private var buttons: some View {
        switch model.skillState {
        case .notInstalled: Button("Install") { model.installSkill() }
        case .installed: Button("Remove") { model.removeSkill() }
        case .outdated:
            Button("Update") { model.installSkill() }
            Button("Remove") { model.removeSkill() }
        case .edited:
            Button("Replace…") { question = .replace }
            Button("Remove…") { question = .remove }
        case .blocked: EmptyView()
        }
    }

    private var status: String {
        switch model.skillState {
        case .notInstalled: "Not installed"
        case .installed: "Installed"
        case .outdated: "Installed, but incomplete or from another version of \(AppIdentity.appName)."
        case .edited: "Edited after it was installed, so it isn’t updated."
        case .blocked(let path): "\(model.shown(URL(filePath: path))) isn’t from \(AppIdentity.appName), or can’t be read. Move it away to install the skill."
        }
    }

    private var folder: String { model.shown(model.skill.file.deletingLastPathComponent()) }
    private var link: String { model.skill.link.map { ", with a link in \(model.shown($0))" } ?? "" }
}

struct SettingsFootnote: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
