import ActivityKit
import Combine
import Foundation

/// Runs the Live Activity for the friend you're finding: starts it when the
/// finder opens, keeps the distance and arrow current while the phone is
/// locked or in another app, and ends it when you stop finding them.
@MainActor
final class FinderActivityController: ObservableObject {
    typealias State = FinderActivityAttributes.ContentState

    private weak var engine: MeshEngine?
    private var activity: Activity<FinderActivityAttributes>?
    private var member: Data?
    private var cancellables = Set<AnyCancellable>()
    private var loop: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var lastSent: State?
    private var lastSentAt = Date.distantPast

    enum Status: Equatable {
        case idle
        case live
        case stopped          // closed with Stop or swiped away
        case disabled         // turned off in Settings
        case failed(String)
    }
    /// Shown on the finder screen, so it's clear whether it's running.
    @Published private(set) var status: Status = .idle

    func attach(_ engine: MeshEngine) {
        guard self.engine == nil else { return }
        self.engine = engine

        // Left over from a previous run of the app.
        for old in Activity<FinderActivityAttributes>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }

        engine.$focus
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] focus in self?.focusChanged(focus) }
            .store(in: &cancellables)

        engine.$group
            .map { $0?.id }
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.end() }
            .store(in: &cancellables)
    }

    private func focusChanged(_ focus: Data?) {
        guard focus != member else { return }
        end()
        if let focus { start(focus) }
    }

    private func start(_ id: Data) {
        guard let engine, let peer = engine.peer(id) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            status = .disabled
            return
        }

        let attributes = FinderActivityAttributes(
            memberHex: id.hex,
            name: peer.record.name,
            emoji: Avatars.emoji(peer.record.avatar)
        )
        let state = makeState(id) ?? State(meters: nil, approximate: false, arrow: nil, compass: nil,
                                           source: "Searching", sourceSymbol: "dot.radiowaves.left.and.right",
                                           seenAt: peer.record.date, battery: nil)
        do {
            let new = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: staleDate(state)),
                pushType: nil
            )
            activity = new
            member = id
            lastSent = state
            lastSentAt = Date()
            watchEnd(of: new)
            runLoop()
            status = .live
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func end() {
        loop?.cancel()
        watch?.cancel()
        loop = nil
        watch = nil
        if let activity {
            let final = lastSent
            Task { await activity.end(final.map { ActivityContent(state: $0, staleDate: nil) }, dismissalPolicy: .immediate) }
        }
        activity = nil
        member = nil
        lastSent = nil
        status = .idle
    }

    /// Notices when the activity goes away from outside the app (Stop button,
    /// swiped off the lock screen) and stops updating it. `member` stays set,
    /// so it only comes back when you open a finder again.
    private func watchEnd(of activity: Activity<FinderActivityAttributes>) {
        watch = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                guard state == .ended || state == .dismissed else { continue }
                await MainActor.run {
                    guard let self, self.activity?.id == activity.id else { return }
                    self.loop?.cancel()
                    self.loop = nil
                    self.activity = nil
                    self.lastSent = nil
                    self.status = .stopped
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
                await self?.tick()
            }
        }
    }

    private func tick() async {
        guard let activity, let member, let state = makeState(member) else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSentAt) >= 1,
              changed(from: lastSent, to: state) || now.timeIntervalSince(lastSentAt) >= 30 else { return }
        lastSent = state
        lastSentAt = now
        await activity.update(ActivityContent(state: state, staleDate: staleDate(state)))
    }

    /// Skips updates nobody would notice, to save battery.
    private func changed(from old: State?, to new: State) -> Bool {
        guard let old else { return true }
        if old.source != new.source || old.isHere != new.isHere || old.compass != new.compass
            || old.vertical != new.vertical { return true }
        if (old.meters == nil) != (new.meters == nil) || (old.arrow == nil) != (new.arrow == nil) { return true }
        if let a = old.meters, let b = new.meters, abs(a - b) >= max(1, a * 0.05) { return true }
        if let a = old.arrow, let b = new.arrow {
            let turn = abs((a - b + 540).truncatingRemainder(dividingBy: 360) - 180)
            if turn >= 12 { return true }
        }
        return old.battery != new.battery && new.battery.map { $0 % 10 == 0 } == true
    }

    /// Greys the card out if we hear nothing for two minutes.
    private func staleDate(_ state: State) -> Date {
        max(state.seenAt, Date()).addingTimeInterval(120)
    }

    private func makeState(_ id: Data) -> State? {
        guard let engine, let peer = engine.peer(id) else { return nil }
        let p = engine.proximity(to: peer)

        var arrow: Double?
        if let p {
            if let angle = p.relativeAngle {
                arrow = angle * 180 / .pi
            } else if let bearing = p.bearing, let heading = engine.heading {
                arrow = bearing - heading
            }
        }
        if let a = arrow {
            // -180...180, in 5° steps so tiny wobbles don't cause updates.
            arrow = (((a + 540).truncatingRemainder(dividingBy: 360) - 180) / 5).rounded() * 5
        }

        let tech = p?.source ?? fallbackTech(peer)
        return State(
            meters: p.map { rounded($0.meters) },
            approximate: p?.source == .bluetooth,
            arrow: arrow,
            compass: p?.source == .gps ? p?.bearing.map(Geo.compassName) : nil,
            source: sourceName(tech),
            sourceSymbol: tech.symbol,
            seenAt: peer.record.date,
            battery: peer.record.battery,
            vertical: engine.heightDifference(to: peer).flatMap(Height.short)
        )
    }

    private func rounded(_ m: Double) -> Double {
        switch m {
        case ..<100: m.rounded()
        case ..<1000: (m / 5).rounded() * 5
        default: (m / 50).rounded() * 50
        }
    }

    private func fallbackTech(_ peer: Peer) -> Tech {
        switch peer.via {
        case .bluetooth: .bluetooth
        case .mesh: .mesh
        case .internet: .internet
        }
    }

    private func sourceName(_ tech: Tech) -> String {
        switch tech {
        case .uwb: "Ultra Wideband"
        case .bluetooth: "Bluetooth estimate"
        case .gps: "GPS"
        case .mesh: "Via mesh"
        case .internet: "Via internet"
        }
    }
}
