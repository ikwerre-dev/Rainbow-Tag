import SwiftUI

/// The group chat first, then a direct chat with each friend.
struct ChatListView: View {
    @EnvironmentObject var engine: MeshEngine

    var body: some View {
        List {
            NavigationLink(value: Route.chat(ChatMessage.everyone)) {
                row(id: ChatMessage.everyone, title: "Everyone", avatar: AnyView(EveryoneBubble(size: 48)))
            }
            .listRowSeparator(.hidden)

            if !engine.peers.isEmpty {
                Section {
                    ForEach(engine.peers) { peer in
                        NavigationLink(value: Route.chat(peer.id)) {
                            row(id: peer.id, title: peer.record.name,
                                avatar: AnyView(AvatarBubble(avatar: peer.record.avatar, size: 48)))
                        }
                        .listRowSeparator(.hidden)
                    }
                } header: {
                    Text("Just one person").font(.footnote.weight(.semibold)).textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Chat")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if !engine.internetOn {
                VStack {
                    Spacer()
                    Label(engine.bluetoothOn ? "No internet. Messages go phone to phone over Bluetooth." : "Offline. Turn on Bluetooth to reach friends nearby.", systemImage: engine.bluetoothOn ? "dot.radiowaves.left.and.right" : "wifi.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
        }
    }

    private func row(id: Data, title: String, avatar: AnyView) -> some View {
        let last = engine.conversation(id).last
        let unread = engine.unreadCount(id)
        return HStack(spacing: 14) {
            avatar
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    if let last {
                        Text(last.date, format: .dateTime.hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text(preview(last, group: id == ChatMessage.everyone))
                        .font(.subheadline)
                        .foregroundStyle(unread > 0 ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer()
                    UnreadBadge(count: unread)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func preview(_ m: ChatMessage?, group: Bool) -> String {
        guard let m else { return group ? "Say hi to the whole group" : "No messages yet" }
        if m.from == engine.me { return "You: \(m.text)" }
        if group, let name = engine.peer(m.from)?.record.name { return "\(name): \(m.text)" }
        return m.text
    }
}

/// One conversation: the group, or a direct chat with one member.
struct ConversationView: View {
    @EnvironmentObject var engine: MeshEngine
    let conversation: Data

    @State private var draft = ""

    private var isGroup: Bool { conversation == ChatMessage.everyone }
    private var peer: Peer? { engine.peer(conversation) }

    var body: some View {
        let messages = engine.conversation(conversation)

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    if messages.isEmpty {
                        emptyState
                    }
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        let previous = index > 0 ? messages[index - 1] : nil
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        MessageBubble(
                            message: message,
                            mine: message.from == engine.me,
                            sender: isGroup && previous?.from != message.from ? engine.peer(message.from) : nil,
                            showTime: next == nil || next!.from != message.from || next!.timestamp - message.timestamp > 300,
                            isGroup: isGroup
                        )
                        .id(message.id)
                        .padding(.top, previous?.from != message.from ? 8 : 0)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.count) { _, _ in
                if let last = messages.last {
                    withAnimation(.smooth) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                engine.markRead(conversation)
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(isGroup ? "Everyone" : (peer?.record.name ?? "Chat"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let peer {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: Route.finder(peer.id)) {
                        AvatarBubble(avatar: peer.record.avatar, size: 30)
                    }
                    .accessibilityLabel("Find \(peer.record.name)")
                }
            }
        }
        .onAppear {
            engine.openConversation = conversation
            engine.markRead(conversation)
        }
        .onDisappear {
            if engine.openConversation == conversation { engine.openConversation = nil }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            if isGroup {
                EveryoneBubble(size: 64)
            } else if let peer {
                AvatarBubble(avatar: peer.record.avatar, size: 64)
            }
            Text(isGroup ? "Message the whole group" : "Only you two can read this")
                .font(.headline)
            Text(isGroup
                 ? "Everyone in the group sees these."
                 : "Encrypted between your phones. Not even the group can read it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 60)
        .padding(.horizontal, 30)
    }

    private var composer: some View {
        Composer(draft: $draft, enabled: engine.canMessage(conversation),
                 note: engine.canMessage(conversation) ? nil : "Waiting for their phone before you can message them privately.") {
            engine.send(draft, to: isGroup ? nil : conversation)
            draft = ""
        }
    }

}

struct MessageBubble: View {
    let message: ChatMessage
    let mine: Bool
    /// Shown above the first message of a run in the group chat.
    let sender: Peer?
    let showTime: Bool
    let isGroup: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if mine { Spacer(minLength: 50) }
            if isGroup && !mine {
                Group {
                    if let sender {
                        AvatarBubble(avatar: sender.record.avatar, size: 28, ring: false)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 28, height: 28)
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if let sender, !mine {
                    Text(sender.record.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
                Text(message.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .foregroundStyle(mine ? Color(.systemBackground) : .primary)
                    .background(
                        mine ? Color.primary : Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .opacity(message.pending ? 0.6 : 1)
                if showTime || message.pending {
                    HStack(spacing: 4) {
                        if message.pending && message.sentNearby {
                            Image(systemName: "dot.radiowaves.left.and.right")
                            Text("Sent nearby")
                        } else if message.pending {
                            Image(systemName: "clock")
                            Text("Sending")
                        } else {
                            Text(message.date, format: .dateTime.hour().minute())
                            if mine { Image(systemName: "checkmark") }
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                }
            }
            if !mine { Spacer(minLength: 50) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The message box: a glass field and a rainbow send button.
struct Composer: View {
    @Binding var draft: String
    var enabled: Bool
    var note: String?
    var onSend: () -> Void

    private var canSend: Bool {
        enabled && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 6) {
            if let note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            GlassEffectContainer(spacing: 10) {
                HStack(alignment: .bottom, spacing: 10) {
                    TextField("Message", text: $draft, axis: .vertical)
                        .lineLimit(1...5)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .onSubmit { if canSend { onSend() } }

                    Button {
                        if canSend { onSend() }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(canSend ? .white : .secondary)
                            .frame(width: 44, height: 44)
                            .background {
                                if canSend { Circle().fill(Rainbow.diagonal) }
                            }
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
