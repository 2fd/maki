import DBAgent
import DBCore
import DBDesign
import SwiftUI

/// The skill that teaches agents to use the tool, for each place where they look for it (CLI-8).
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
            ForEach(model.skills) { skill in
                LabeledContent {
                    HStack(spacing: Spacing.small) { buttons(skill) }
                } label: {
                    Text(skill.agents).fixedSize(horizontal: false, vertical: true)
                    Text(status(skill))
                }
                if let problem = model.skillProblem, problem.place == skill.id { ProblemLabel(problem.text) }
            }
        } header: {
            Text("Skill for agents")
        } footer: {
            SettingsFootnote("Teaches agents when to use \(model.tool.name) and how. It is a single file, and the other folders have a link to it, so updating one updates all. Agents without skills can run “\(model.tool.name) guide”.")
        }
        .confirmationDialog(question == .replace ? "Replace the edited skill?" : "Remove the edited skill?", isPresented: isAsking, presenting: question) { question in
            switch question {
            case .replace: Button("Replace", role: .destructive) { model.installSkill(at: .shared, replacingEdits: true) }
            case .remove: Button("Remove", role: .destructive) { model.removeSkill(from: .shared, discardingEdits: true) }
            }
        } message: { _ in
            Text("The changes in \(model.shown(model.places.file)) will be lost.")
        }
    }

    private var isAsking: Binding<Bool> { Binding { question != nil } set: { if !$0 { question = nil } } }

    @ViewBuilder private func buttons(_ skill: AgentSettingsModel.Skill) -> some View {
        Group {
            switch skill.state {
            case _ where skill.isJoined: EmptyView()
            case .notInstalled: Button("Install") { model.installSkill(at: skill.id) }
            case .installed: remove(skill)
            case .outdated:
                Button("Update") { model.installSkill(at: skill.id) }
                remove(skill)
            // Only the file can lose something.
            case .edited where skill.id == .shared:
                Button("Replace…") { question = .replace }
                Button("Remove…") { question = .remove }
            case .edited: remove(skill)
            case .blocked: EmptyView()
            }
        }
        .accessibilityHint("For \(skill.agents)")
    }

    private func remove(_ skill: AgentSettingsModel.Skill) -> some View {
        Button("Remove") { model.removeSkill(from: skill.id) }.help(skill.id == .shared ? "Removes the file, and the links to it." : "Removes only this link.")
    }

    private func status(_ skill: AgentSettingsModel.Skill) -> String {
        if skill.isJoined { return "\(skill.folder) is the shared folder." }
        return switch skill.state {
        case .notInstalled: "Not installed"
        case .installed: "Installed in \(skill.folder)"
        case .outdated: "Another version of \(AppIdentity.appName) installed it in \(skill.folder)."
        case .edited: "Edited after it was installed, so it isn’t updated."
        case .blocked(let path): "\(model.shown(URL(filePath: path))) isn’t from \(AppIdentity.appName), or can’t be read. Move it away to install the skill."
        }
    }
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
