import AppKit
import CommandBook
import SwiftUI

/// The edit / add sheet (spec §8.4). Buttons: Cancel (Esc), Save and Run (⌘↩), Save (↩, the default button).
/// Pressing Esc with unsaved changes asks for confirmation before closing.
///
/// Fields from top to bottom: name, command, working directory, note (owner decision, 2026-10-22). Name comes first because it is what each row in the Runbook goes by;
/// when editing it is filled with the name currently shown (also when automatically inferred), and left empty it keeps being generated from the command.
struct EntryEditorView: View {
    @Bindable var model: EntryEditorModel
    let coordinator: CommandBookCoordinator
    @State private var confirmingDiscard = false
    @FocusState private var focus: Field?

    private enum Field { case name, command }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.heading).font(.title3.weight(.semibold))
            field(L10n.tr("Name", comment: "Rename field placeholder")) {
                TextField("", text: $model.title, prompt: Text(verbatim: model.autoName))
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .name)
                    .accessibilityLabel(L10n.tr("Name", comment: "Rename field placeholder"))
                Text(L10n.tr("Shown in the Runbook and used as the window name. Leave it empty to name it after the command.", comment: "Command editor field help"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            field(L10n.tr("Command", comment: "Command editor field")) {
                TextField("", text: $model.command, prompt: Text(verbatim: "pnpm dev"))
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .command)
                    .accessibilityLabel(L10n.tr("Command", comment: "Command editor field"))
                if let reason = model.runBlockedReason {
                    Label(reason, systemImage: IMuxIcon.warning)
                        .font(.caption)
                        .foregroundStyle(IMuxColor.warn)
                }
            }
            field(L10n.tr("Working Folder", comment: "Command editor field")) {
                HStack {
                    TextField("", text: $model.cwd, prompt: Text(verbatim: "~"))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(L10n.tr("Working Folder", comment: "Command editor field"))
                    Button(L10n.tr("Choose…", comment: "Folder picker button"), action: chooseDirectory)
                        .imuxHandCursor()
                }
                if let warning = model.directoryWarning {
                    Label(warning, systemImage: IMuxIcon.warning)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            field(L10n.tr("Notes", comment: "Command editor field")) {
                noteEditor
            }
            HStack {
                Spacer()
                Button(L10n.tr("Cancel", comment: "Sheet button"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .imuxHandCursor()
                Button(L10n.tr("Save and Run", comment: "Command editor button")) { Task { await coordinator.commitEditor(andRun: true) } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canSaveAndRun)
                    .imuxHandCursor(model.canSaveAndRun)
                Button(L10n.tr("Save", comment: "Sheet button")) { Task { await coordinator.commitEditor(andRun: false) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
                    .imuxHandCursor(model.canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
        // When adding, fill the command first; when editing, the user mostly came to name it.
        .onAppear { focus = model.mode == .add ? .command : .name }
        .confirmationDialog(L10n.tr("Discard unsaved changes?", comment: "Editor discard dialog"), isPresented: $confirmingDiscard) {
            Button(L10n.tr("Discard Changes", comment: "Editor discard dialog"), role: .destructive) { coordinator.editor = nil }
            Button(L10n.tr("Keep Editing", comment: "Editor discard dialog"), role: .cancel) {}
        }
    }

    /// Multi-line note: the look of a system text field (rounded outline, text background), showing a line of gray hint text when empty. Return inserts a newline and does not trigger "Save".
    private var noteEditor: some View {
        TextEditor(text: $model.note)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 3)
            .padding(.vertical, 4)
            .frame(height: 76)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
            .overlay(alignment: .topLeading) {
                if model.note.isEmpty {
                    Text(L10n.tr("What it's for, what to check before running it…", comment: "Command editor notes placeholder"))
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(L10n.tr("Notes", comment: "Command editor field"))
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func cancel() {
        if model.isDirty { confirmingDiscard = true } else { coordinator.editor = nil }
    }

    private func chooseDirectory() {
        Task {
            if let path = await DirectoryPicker.choose(startingAt: model.normalizedCwd) { model.cwd = path }
        }
    }
}
