import ActivityKit
import Combine
import UIKit

/// Runs the Live Activity for a Rainbow Tag session.
///
/// While the session is on (the default), it starts as soon as you're in
/// the app with friends in the group, so it's already on the Lock Screen
/// and in the Dynamic Island when you leave. It shows your nearest friends,
/// and switches to one friend with an arrow while their finder is open.
/// Stop on the activity ends the session until you turn it on again.
@MainActor
final class LiveActivityController: ObservableObject {
    typealias State = TagActivityAttributes.ContentState
    typealias Friend = TagActivityAttributes.Friend

    enum Status: Equatable {
        case off          // session turned off
        case waiting      // on, but nothing to show yet
        case live
        case disabled     // Live Activities turned off in Settings
        case failed(String)
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var enabled = LiveSession.enabled

    private weak var engine: MeshEngine?
    private var activity: Activity<TagActivityAttributes>?
    private var cancellables = Set<AnyCancellable>()
    private var loop: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var lastSent: State?
    private var lastSentAt = Date.distantPast
    private var lastFocus: Data?

    func attach(_ engine: MeshEngine) {
        guard self.engine == nil else { return }
        self.engine = engine

        // Pick up an activity left running by a previous launch.
        if let existing = Activity<TagActivityAttributes>.activities.first,
           enabled, existing.attributes.groupCode == engine.group?.code {
            adopt(existing)
        } else {
            for old in Activity<TagActivityAttributes>.activities {
                Task { await old.end(nil, dismissalPolicy: .immediate) }
            }
        }

        // Anything that might start, switch or end it.
        Publishers.Merge4(
            engine.$focus.map { _ in () },
            engine.$peers.map { _ in () },
            engine.$group.map { _ in () },
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).map { _ in () }
        )
        .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
        .sink { [weak self] in self?.reconcile() }
        .store(in: &cancellables)

        reconcile()
    }

    /// The switch on the home screen.
    func setEnabled(_ on: Bool) {
        enabled = on
        LiveSession.enabled = on
        reconcile()
    }

    private func reconcile() {
        guard let engine else { return }
        enabled = LiveSession.enabled // the Stop button may have changed it
        guard enabled, engine.isReady, let group = engine.group else {
            end()
            status = .off
            return
        }
        if let activity, activity.attributes.groupCode != group.code {
            end()
        }
        if activity != nil {
            // Switching between the group and one friend shows at once.
            let switched = engine.focus != lastFocus
            lastFocus = engine.focus
            Task { await push(force: switched) }
            return
        }
        // Activities can only start while the app is on screen, and there's
        // nothing to show until someone else is in the group.
        guard UIApplication.shared.applicationState == .active, !engine.peers.isEmpty || engine.focus != nil else {
            status = .waiting
            return
        }
        start(code: group.code)
    }

    private func start(code: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            status = .disabled
            return
        }
        let state = makeState()
        do {
            let new = try Activity.request(
                attributes: TagActivityAttributes(groupCode: code),
                content: ActivityContent(state: state, staleDate: staleDate()),
                pushType: nil
            )
            adopt(new)
            lastSent = state
            lastSentAt = Date()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func adopt(_ new: Activity<TagActivityAttributes>) {
        activity = new
        status = .live
        watchEnd(of: new)
        runLoop()
    }

    private func end() {
        loop?.cancel()
        watch?.cancel()
        loop = nil
        watch = nil
        if let activity {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        activity = nil
        lastSent = nil
    }

    /// Notices when the activity goes away from outside the app (Stop,
    /// swiped off the Lock Screen) and turns the session off.
    private func watchEnd(of activity: Activity<TagActivityAttributes>) {
        watch?.cancel()
        watch = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                guard state == .ended || state == .dismissed else { continue }
                await MainActor.run {
                    guard let self, self.activity?.id == activity.id else { return }
                    self.loop?.cancel()
                    self.loop = nil
                    self.activity = nil
                    self.lastSent = nil
                    LiveSession.enabled = false
                    self.enabled = false
                    self.status = .off
                }
                return
            }
        }
    }

    private func runLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.push(force: false)
            }
        }
    }

    /// Sends the current state if it changed enough to notice. Faster
    /// while finding someone, since the arrow moves.
    private func push(force: Bool) async {
        guard let activity else { return }
        let state = makeState()
        let now = Date()
        let minGap: TimeInterval = state.finding != nil ? 1 : 3
        let changed = Self.fingerprint(state) != lastSent.map(Self.fingerprint)
        guard force || (now.timeIntervalSince(lastSentAt) >= minGap && changed) || now.timeIntervalSince(lastSentAt) >= 30
        else { return }
        lastSent = state
        lastSentAt = now
        await activity.update(ActivityContent(state: state, staleDate: staleDate()))
    }

    /// The state without "last seen" times, which change on every record
    /// and aren't worth an update by themselves.
    private static func fingerprint(_ s: State) -> State {
        var s = s
        for i in s.nearest.indices { s.nearest[i].seenAt = .distantPast }
        s.finding?.friend.seenAt = .distantPast
        return s
    }

    /// Greys the card out if nothing is heard for two minutes.
    private func staleDate() -> Date { Date().addingTimeInterval(120) }

    // MARK: Building the state

    private func makeState() -> State {
        guard let engine else { return State(nearest: [], total: 0, finding: nil) }
        let now = Date()
        let ranked = engine.peers
            .map { ($0, engine.proximity(to: $0, now: now)) }
            .sorted { ($0.1?.meters ?? .infinity) < ($1.1?.meters ?? .infinity) }

        let nearest = ranked.prefix(3).map { friend($0.0, $0.1) }
        var finding: TagActivityAttributes.Finding?
        if let id = engine.focus, let peer = engine.peer(id) {
            finding = makeFinding(peer)
        }
        return State(nearest: nearest, total: engine.peers.count, finding: finding)
    }

    private func friend(_ peer: Peer, _ p: Proximity?) -> Friend {
        Friend(
            memberHex: peer.id.hex,
            name: peer.record.name,
            emoji: Avatars.emoji(peer.record.avatar),
            meters: p.map { Self.rounded($0.meters) },
            approximate: p?.source == .bluetooth,
            vertical: engine?.heightDifference(to: peer).flatMap(Height.short),
            seenAt: peer.record.date
        )
    }

    private func makeFinding(_ peer: Peer) -> TagActivityAttributes.Finding {
        let p = engine?.proximity(to: peer)
        var arrow: Double?
        if let p {
            if let angle = p.relativeAngle {
                arrow = angle * 180 / .pi
            } else if let bearing = p.bearing, let heading = engine?.heading {
                arrow = bearing - heading
            }
        }
        if let a = arrow {
            // -180...180, in 10° steps so small wobbles don't cause updates.
            arrow = (((a + 540).truncatingRemainder(dividingBy: 360) - 180) / 10).rounded() * 10
        }
        let tech = p?.source ?? {
            switch peer.via {
            case .bluetooth: .bluetooth
            case .mesh: .mesh
            case .internet: .internet
            }
        }()
        return TagActivityAttributes.Finding(
            friend: friend(peer, p),
            arrow: arrow,
            compass: p?.source == .gps ? p?.bearing.map(Geo.compassName) : nil,
            source: Self.sourceName(tech),
            sourceSymbol: tech.symbol,
            battery: peer.record.battery
        )
    }

    /// Coarser the further away, so walking doesn't update every second.
    private static func rounded(_ m: Double) -> Double {
        switch m {
        case ..<50: m.rounded()
        case ..<200: (m / 5).rounded() * 5
        case ..<1000: (m / 10).rounded() * 10
        default: (m / 50).rounded() * 50
        }
    }

    private static func sourceName(_ tech: Tech) -> String {
        switch tech {
        case .uwb: "Ultra Wideband"
        case .bluetooth: "Bluetooth estimate"
        case .gps: "GPS"
        case .mesh: "Via mesh"
        case .internet: "Via internet"
        }
    }
}
