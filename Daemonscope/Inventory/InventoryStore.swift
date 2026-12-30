import Foundation
import Observation

/// Holds the latest inventory and runs refreshes.
///
/// A failed or partial refresh never wipes the last good results: if launchd can't be queried, the previous
/// launchd snapshot is kept (with its own timestamp) and the error is shown next to it.
@MainActor
@Observable
final class InventoryStore {
    static let defaultRefreshInterval: Duration = .seconds(5 * 60)

    private(set) var scan: DiskScan?
    private(set) var entries: [InventoryEntry] = []
    /// When launchd was last queried successfully.
    private(set) var loadedDate: Date?
    /// Why the most recent launchd query failed; `nil` after a success.
    private(set) var loadedError: String?
    private(set) var isRefreshing = false

    /// The lock spans execution, any wait for a late exit, and the follow-up inventory check.
    enum ActionState: Equatable {
        case idle
        case running(InventoryEntry.ID)
        case timedOut(InventoryEntry.ID)
        case awaitingRefresh(InventoryEntry.ID, afterTimeout: Bool)
    }

    private(set) var actionState: ActionState = .idle
    var lateActionMessage: String?

    var actionStatus: String? {
        switch actionState {
        case .idle, .running: nil
        case .timedOut:
            "Actions paused while launchctl finishes. If it hangs, restarting Daemonscope clears the lock but leaves the command running."
        case .awaitingRefresh:
            isRefreshing
                ? "Actions paused while the inventory refreshes."
                : "Actions paused because the inventory check failed or was incomplete. Click Refresh to retry."
        }
    }

    /// Whether the locked action is making progress, as opposed to waiting for the user to click Refresh.
    var isActionUnderWay: Bool {
        switch actionState {
        case .idle: false
        case .running, .timedOut: true
        case .awaitingRefresh: isRefreshing
        }
    }

    /// The job an action is running on; only one action runs at a time.
    var actionInProgress: InventoryEntry.ID? {
        switch actionState {
        case .idle: nil
        case .running(let id), .timedOut(let id), .awaitingRefresh(let id, _): id
        }
    }

    /// Partial problems in the launchd snapshot in use: a domain that couldn't be listed, missing details, or
    /// conflicting (forged) dump entries.
    var loadedIssues: [String] { loaded?.issues ?? [] }

    private var loaded: LoadedSnapshot?
    private let discovery: PlistDiscovery
    private let collector: LaunchctlCollector
    private let controller: JobController
    let uid: uid_t
    private var timerTask: Task<Void, Never>?
    /// Set when an action timed out or finished during a refresh, whose results may predate the action.
    private var refreshAgain = false
    /// The launchd domain of the last action that timed out, which the follow-up check must cover.
    private var timedOutDomain: String?

    init(
        discovery: PlistDiscovery = .standard(),
        collector: LaunchctlCollector = .live,
        controller: JobController = .live,
        uid: uid_t = getuid(),
        refreshInterval: Duration? = defaultRefreshInterval
    ) {
        self.discovery = discovery
        self.collector = collector
        self.controller = controller
        self.uid = uid
        if let refreshInterval {
            startTimer(every: refreshInterval)
        }
    }

    /// Runs a refresh off the main thread. A call made while one is already running is ignored rather than
    /// queued, so refreshes never overlap. An action that times out or finishes during a refresh makes it run once more, since
    /// that refresh's results may predate the action.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        repeat {
            refreshAgain = false
            await refreshOnce()
        } while refreshAgain
        // A failed collection retains stale entries. After a timeout, wait for a successful retry.
        if case .awaitingRefresh(_, let afterTimeout) = actionState, !afterTimeout || checkedTimedOutDomain {
            actionState = .idle
        }
    }

    /// A collection succeeds if any domain answers, so a success alone doesn't mean the job was checked. Without
    /// `dumpstate`, a loaded job can't be linked to its plist, which would then look like it isn't loaded.
    private var checkedTimedOutDomain: Bool {
        guard loadedError == nil, let loaded, let timedOutDomain else { return false }
        return loaded.failedQueries.isDisjoint(with: [timedOutDomain, "dumpstate"])
    }

    private func refreshOnce() async {
        let discovery = discovery
        let collector = collector
        async let diskScan = Task.detached(priority: .utility) { discovery.scan() }.value
        async let collection = Task.detached(priority: .utility) {
            Result { try collector.collect() }
        }.value

        let (newScan, result) = await (diskScan, collection)
        switch result {
        case .success(let snapshot):
            loaded = snapshot
            loadedDate = Date()
            loadedError = nil
        case .failure(let error):
            loadedError = error.localizedDescription
        }
        scan = newScan
        entries = JobInventory.merge(disk: newScan.jobs, loaded: loaded, uid: uid)
    }

    /// Runs `action` on `entry` off the main thread, then refreshes so the result shows. Throws why it was
    /// refused or failed; a refused action changes nothing.
    func perform(_ action: JobAction, on entry: InventoryEntry) async throws {
        guard actionInProgress == nil else { throw JobControlError.notManageable("Another action is still running.") }
        lateActionMessage = nil
        actionState = .running(entry.id)
        let completion = ActionCompletion()

        let controller = controller
        let result = await Task.detached(priority: .userInitiated) {
            Result { try controller.perform(action, on: entry, completion: completion) }
        }.value
        if case .failure(let error) = result, error as? JobControlError == .timedOut {
            actionState = .timedOut(entry.id)
            // An agent that isn't loaded is only ever managed in the gui domain.
            timedOutDomain = entry.loaded?.domain ?? "gui/\(uid)"
            let id = entry.id
            let description = "\(action.displayName) for \(entry.label ?? id)"
            completion.group.notify(queue: .main) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if let failure = completion.failure {
                        self.lateActionMessage = "\(description) failed after timing out. \(failure.localizedDescription)"
                    } else {
                        self.lateActionMessage = "\(description) completed after timing out."
                    }
                    await self.reconcile(id, afterTimeout: true)
                }
            }
            // Show any partial effect promptly. Only a refresh started after exit can unlock actions.
            if isRefreshing {
                refreshAgain = true
            } else {
                Task { await refresh() }
            }
            throw JobControlError.timedOut
        }
        await reconcile(entry.id)
        try result.get()
    }

    private func reconcile(_ id: InventoryEntry.ID, afterTimeout: Bool = false) async {
        actionState = .awaitingRefresh(id, afterTimeout: afterTimeout)
        // Even a failed action may have changed something.
        if isRefreshing {
            refreshAgain = true
        } else {
            await refresh()
        }
    }

    private func startTimer(every interval: Duration) {
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: interval)
            }
        }
    }
}
