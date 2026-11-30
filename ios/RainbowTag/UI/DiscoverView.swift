import SwiftUI

/// Public mode: meet Rainbow Tag users outside your group. Off until you
/// turn it on, and only shows people who turned it on too.
struct DiscoverView: View {
    @EnvironmentObject var publicMode: PublicMode
    @EnvironmentObject var engine: MeshEngine
    /// Inside the You tab's navigation instead of its own.
    var embedded = false

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            Group {
                if publicMode.on {
                    onView
                } else {
                    offView
                }
            }
        }
        .navigationTitle("Discover")
        .navigationDestination(for: PublicRoute.self) { route in
            switch route {
            case .chat(let id): PublicConversationView(person: id)
            }
        }
    }

    // MARK: Off

    private var offView: some View {
        ScrollView {
            VStack(spacing: 24) {
                ZStack {
                    RainbowRings().frame(width: 120, height: 120)
                    Image(systemName: "sparkles")
                        .font(.title.weight(.semibold))
                        .offset(x: 46, y: -46)
                        .foregroundStyle(Rainbow.diagonal)
                }
                .padding(.top, 24)

                VStack(spacing: 8) {
                    Text("Meet people nearby")
                        .font(.title.bold())
                    Text("Turn on public mode to see other Rainbow Tag users around you who've turned it on too, and message them.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(alignment: .leading, spacing: 14) {
                    point("person.crop.circle", "They see your name, avatar and a short bio.")
                    point("mappin.and.ellipse", "And roughly where you are, to about 100 m. Never your exact spot.")
                    point("lock.fill", "Messages are encrypted between your two phones.")
                    point("person.2.slash", "Your group, your friends and your exact location stay private.")
                    point("power", "Turn it off any time and you disappear at once.")
                }
                .padding(20)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))

                Button {
                    withAnimation(.smooth) { publicMode.setOn(true) }
                } label: {
                    Label("Turn on public mode", systemImage: "sparkles")
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .tint(.primary)
            }
            .padding(20)
            .padding(.bottom, 80)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 24)
                .foregroundStyle(.secondary)
            Text(text).font(.subheadline)
        }
    }

    // MARK: On

    private var onView: some View {
        List {
            Section {
                MyPublicCard()
            }

            Section {
                if publicMode.people.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .symbolEffect(.variableColor.iterative)
                        Text("Looking for people nearby…")
                            .font(.subheadline.weight(.semibold))
                        Text(publicMode.serverConnected
                             ? "Anyone within a few kilometres with public mode on shows up here."
                             : "Offline: only people in Bluetooth range will show up.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                } else {
                    ForEach(publicMode.people) { person in
                        NavigationLink(value: PublicRoute.chat(person.id)) {
                            PublicPersonRow(person: person, distance: publicMode.distance(to: person))
                        }
                    }
                }
            } header: {
                Text("Nearby")
            }

            if !publicMode.conversations.isEmpty {
                Section("Messages") {
                    ForEach(publicMode.conversations, id: \.self) { id in
                        NavigationLink(value: PublicRoute.chat(id)) {
                            PublicConversationRow(id: id)
                        }
                    }
                }
            }

            Section {
                Button("Turn off public mode", role: .destructive) {
                    withAnimation(.smooth) { publicMode.setOn(false) }
                }
            } footer: {
                Text("You disappear from Discover straight away. Your messages stay on this phone.")
            }
        }
    }
}

enum PublicRoute: Hashable {
    case chat(Data)
}

/// How others see you, with the bio you can edit.
private struct MyPublicCard: View {
    @EnvironmentObject var publicMode: PublicMode
    @EnvironmentObject var engine: MeshEngine
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 14) {
            AvatarBubble(avatar: engine.profile?.avatar ?? 0, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(engine.profile?.name ?? "").font(.headline)
                    Text("Visible")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule())
                }
                Text(publicMode.bio.isEmpty ? "Add a short bio" : publicMode.bio)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("Edit") {
                draft = publicMode.bio
                editing = true
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }
        .padding(.vertical, 4)
        .alert("Your bio", isPresented: $editing) {
            TextField("Here for the DJ", text: $draft)
            Button("Save") { publicMode.setBio(draft) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("People nearby see this with your name. Up to 60 characters.")
        }
    }
}

private struct PublicPersonRow: View {
    let person: PublicPerson
    let distance: Double?

    var body: some View {
        HStack(spacing: 14) {
            AvatarBubble(avatar: person.card.avatar, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(person.card.name).font(.headline)
                if !person.card.bio.isEmpty {
                    Text(person.card.bio)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(distance.map { "~" + Geo.format(meters: $0) } ?? "Nearby")
                    .font(.system(.subheadline, design: .rounded).weight(.bold).monospacedDigit())
                Image(systemName: person.viaBluetooth ? "dot.radiowaves.left.and.right" : "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(person.viaBluetooth ? "via Bluetooth" : "via internet")
            }
        }
        .padding(.vertical, 4)
    }
}

private struct PublicConversationRow: View {
    @EnvironmentObject var publicMode: PublicMode
    let id: Data

    var body: some View {
        let who = publicMode.display(id)
        let last = publicMode.conversation(id).last
        HStack(spacing: 14) {
            AvatarBubble(avatar: who.avatar, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(who.name).font(.headline)
                Text(last.map { ($0.from == publicMode.myID ? "You: " : "") + $0.text } ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            UnreadBadge(count: publicMode.unreadCount(id))
        }
        .padding(.vertical, 4)
    }
}

/// A conversation with someone in public mode.
struct PublicConversationView: View {
    @EnvironmentObject var publicMode: PublicMode
    let person: Data
    @State private var draft = ""

    var body: some View {
        let messages = publicMode.conversation(person)
        let who = publicMode.display(person)

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    VStack(spacing: 8) {
                        AvatarBubble(avatar: who.avatar, size: 72)
                        Text(who.name).font(.title3.bold())
                        if let bio = publicMode.person(person)?.card.bio, !bio.isEmpty {
                            Text(bio).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Label("Encrypted between your two phones", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 24)

                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        MessageBubble(
                            message: message,
                            mine: message.from == publicMode.myID,
                            sender: nil,
                            showTime: next == nil || next!.from != message.from,
                            isGroup: false
                        )
                        .id(message.id)
                    }
                }
                .padding(.horizontal, 14)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                if let last = messages.last { withAnimation(.smooth) { proxy.scrollTo(last.id, anchor: .bottom) } }
                publicMode.markRead(person)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Composer(draft: $draft, enabled: publicMode.canMessage(person),
                     note: publicMode.on ? nil : "Turn on public mode to message.") {
                publicMode.send(draft, to: person)
                draft = ""
            }
        }
        .navigationTitle(who.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            publicMode.openConversation = person
            publicMode.markRead(person)
        }
        .onDisappear {
            if publicMode.openConversation == person { publicMode.openConversation = nil }
        }
    }
}
