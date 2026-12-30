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
    /// The job an action is running on; only one action runs at a time.
    enum ActionState: Equatable {
        case idle
        case running(InventoryEntry.ID)
        case timedOut(InventoryEntry.ID)
        case awaitingRefresh(InventoryEntry.ID)
    }

    private(set) var actionState: ActionState = .idle
    var actionInProgress: InventoryEntry.ID? {
        switch actionState {
        case .idle: nil
        case .running(let id), .timedOut(let id), .awaitingRefresh(let id): id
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
        if case .awaitingRefresh = actionState { actionState = .idle }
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
        actionState = .running(entry.id)
        let completion = DispatchGroup()

        let controller = controller
        let result = await Task.detached(priority: .userInitiated) {
            Result { try controller.perform(action, on: entry, completion: completion) }
        }.value
        if case .failure(let error) = result, error as? JobControlError == .timedOut {
            actionState = .timedOut(entry.id)
            completion.notify(queue: .main) { [weak self] in
                Task { await self?.reconcile(entry.id) }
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

    private func reconcile(_ id: InventoryEntry.ID) async {
        actionState = .awaitingRefresh(id)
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
