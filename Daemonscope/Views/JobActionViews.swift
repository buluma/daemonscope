import SwiftUI

/// An action the user picked and hasn't confirmed yet.
struct JobActionRequest: Identifiable {
    let action: JobAction
    let entry: InventoryEntry
    let target: JobTarget

    var id: String { "\(action.rawValue) \(entry.id)" }

    var title: String { "\(action.displayName) \(target.label)?" }

    /// Names exactly what will be acted on, so a lookalike label can't pass for another job.
    var message: String {
        var lines = [action.consequence(for: target), "", "Label: \(target.label)", "Plist: \(target.disk.path)"]
        if target.loaded != nil, target.program != target.disk.executablePath {
            lines.append("Loaded program: \(target.program ?? "Unknown")")
            lines.append("Program on disk: \(target.disk.executablePath ?? "Unknown")")
        } else if let program = target.program {
            lines.append("Program: \(program)")
        }
        return lines.joined(separator: "\n")
    }
}

/// The actions for a job in the detail pane, or why it's read-only.
struct JobActionsSection: View {
    let entry: InventoryEntry
    let store: InventoryStore
    let request: (JobActionRequest) -> Void

    var body: some View {
        Section("Manage") {
            switch JobControl.eligibility(for: entry, uid: store.uid) {
            case .manageable(let target, let actions):
                HStack {
                    ForEach(actions, id: \.self) { action in
                        Button(action.displayName + "…") { request(JobActionRequest(action: action, entry: entry, target: target)) }
                    }
                    if store.actionInProgress == entry.id, store.isActionUnderWay { ProgressView().controlSize(.small) }
                }
                .disabled(store.actionInProgress != nil)
                if !store.isActionUnderWay, let status = store.actionStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .readOnly(let reason):
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The same actions as context menu items.
struct JobActionMenuItems: View {
    let entry: InventoryEntry
    let store: InventoryStore
    let request: (JobActionRequest) -> Void

    var body: some View {
        switch JobControl.eligibility(for: entry, uid: store.uid) {
        case .manageable(let target, let actions):
            ForEach(actions, id: \.self) { action in
                Button(action.displayName + "…") { request(JobActionRequest(action: action, entry: entry, target: target)) }
            }
            .disabled(store.actionInProgress != nil)
        case .readOnly(let reason):
            Text(reason)
        }
    }
}
