import CommandBook
import SwiftUI

/// Project editor sheet (spec §8.4): project name, ordered entry list (move up / down is the keyboard substitute for dragging), removal,
/// and adding from existing entries (with search). Buttons: Cancel (Esc), Save (↩, default button). With unsaved changes, Esc asks for confirmation first.
struct ProjectEditorView: View {
    @Bindable var model: ProjectEditorModel
    let coordinator: CommandBookCoordinator
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.heading).font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("Name", comment: "Rename field placeholder")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                TextField("", text: $model.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(L10n.tr("Project name", comment: "Accessibility"))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("Start in Order", comment: "Project editor section")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                itemList
            }
            Divider()
            picker
            HStack {
                Spacer()
                Button(L10n.tr("Cancel", comment: "Sheet button"), role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                    .imuxHandCursor()
                Button(L10n.tr("Save", comment: "Sheet button")) { coordinator.commitProjectEditor() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
                    .imuxHandCursor(model.canSave)
            }
        }
        .padding(20)
        .frame(width: 560)
        .confirmationDialog(L10n.tr("Discard unsaved changes?", comment: "Editor discard dialog"), isPresented: $confirmingDiscard) {
            Button(L10n.tr("Discard Changes", comment: "Editor discard dialog"), role: .destructive) { coordinator.projectEditor = nil }
            Button(L10n.tr("Keep Editing", comment: "Editor discard dialog"), role: .cancel) {}
        }
    }

    @ViewBuilder
    private var itemList: some View {
        if model.items.isEmpty {
            Text(L10n.tr("No commands yet. Add some below.", comment: "Project editor empty"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(model.items.enumerated()), id: \.element.entryID) { index, item in
                        itemRow(index, item)
                    }
                }
            }
            .frame(maxHeight: 200)
        }
    }

    private func itemRow(_ index: Int, _ item: ProjectItem) -> some View {
        let command = model.command(for: item)
        return HStack(spacing: 8) {
            Text(verbatim: "\(index + 1).")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: command)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(model.destination(for: item)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(command)
            IMuxIconButton(IMuxIcon.up, label: L10n.tr("Move \(command) Up", comment: "Project editor row button"), size: 11) { model.move(at: index, by: -1) }
                .disabled(index == 0)
            IMuxIconButton(IMuxIcon.down, label: L10n.tr("Move \(command) Down", comment: "Project editor row button"), size: 11) { model.move(at: index, by: 1) }
                .disabled(index == model.items.count - 1)
            IMuxIconButton(IMuxIcon.remove, label: L10n.tr("Remove \(command)", comment: "Project editor row button"), size: 11) { model.remove(at: index) }
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.tr("Add Command", comment: "Command editor title")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            TextField("", text: $model.pickerQuery, prompt: Text(L10n.tr("Filter commands", comment: "Accessibility")))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(L10n.tr("Filter commands to add", comment: "Accessibility"))
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.candidates) { entry in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: entry.command)
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(entry.cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help("\(entry.command)\n\(entry.cwd)")
                            Button(L10n.tr("Add", comment: "Command panel add menu")) { model.add(entry.id) }
                                .imuxHandCursor()
                        }
                    }
                    if model.candidates.isEmpty {
                        Text(L10n.tr("No commands to add", comment: "Project editor picker empty")).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
    }

    private func cancel() {
        if model.isDirty { confirmingDiscard = true } else { coordinator.projectEditor = nil }
    }
}
