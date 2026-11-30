import SwiftUI

struct WelcomeView: View {
    var onCreate: () -> Void
    var onJoin: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            RainbowRings()
                .frame(width: 84, height: 84)
                .padding(.bottom, 28)
            Text("Rainbow Tag")
                .font(.system(size: 52, weight: .bold, design: .rounded))
            Text("Find your friends in a crowd.\nWorks without signal.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
            Spacer()
            VStack(spacing: 12) {
                Button("Create a group", action: onCreate)
                    .buttonStyle(PrimaryButtonStyle())
                Button("Join a group", action: onJoin)
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(24)
    }
}

struct JoinView: View {
    @EnvironmentObject var engine: MeshEngine
    var onJoined: () -> Void

    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    @State private var scanning = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("Enter the code")
                .font(.largeTitle.bold())

            TextField("", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focused)
                .foregroundStyle(.clear)
                .tint(.clear)
                .frame(height: 72)
                .overlay { digitBoxes }
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
                .onChange(of: code) { _, new in
                    code = String(new.filter(\.isNumber).prefix(5))
                    error = nil
                    if code.count == 5 { submit() }
                }
                .disabled(busy)

            if busy {
                ProgressView()
            } else if let error {
                Text(error).foregroundStyle(.red).font(.callout)
            }

            Spacer()

            Button {
                scanning = true
            } label: {
                Label("Scan QR code", systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(SecondaryButtonStyle())

            Text("The QR code works offline. The 5-digit code needs internet.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .onAppear { focused = true }
        .sheet(isPresented: $scanning) {
            QRScanner { value in
                scanning = false
                if let url = URL(string: value), engine.join(url: url) {
                    onJoined()
                } else {
                    error = "That QR code isn't a Rainbow Tag group."
                }
            }
            .ignoresSafeArea()
        }
    }

    /// Five boxes; the one being typed in gets the rainbow.
    private var digitBoxes: some View {
        HStack(spacing: 10) {
            ForEach(0..<5, id: \.self) { i in
                let chars = Array(code)
                let active = i == chars.count && focused
                Text(i < chars.count ? String(chars[i]) : "")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .frame(maxWidth: .infinity)
                    .frame(height: 68)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Rainbow.angular, lineWidth: active ? 2.5 : 0)
                    }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func submit() {
        busy = true
        Task {
            do {
                try await engine.join(code: code)
                onJoined()
            } catch {
                self.error = error.localizedDescription
                code = ""
            }
            busy = false
        }
    }
}

/// The group's code and QR: after creating a group, while waiting for
/// friends, and from the code button on the map.
struct ShareGroupView: View {
    @EnvironmentObject var engine: MeshEngine
    var onContinue: (() -> Void)?
    @State private var copied = false

    var body: some View {
        VStack(spacing: 26) {
            if let group = engine.group {
                VStack(spacing: 8) {
                    Text("Invite friends")
                        .font(.system(.largeTitle, design: .rounded).weight(.bold))
                    Text("Scan the code, or type the number in Rainbow Tag.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button(action: copy) {
                    HStack(spacing: 8) {
                        ForEach(Array(group.code.enumerated()), id: \.offset) { _, digit in
                            Text(String(digit))
                                .font(.system(size: 30, weight: .bold, design: .rounded))
                                .frame(width: 50, height: 60)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Code \(group.code.map(String.init).joined(separator: " ")). Tap to copy")

                QRCodeImage(text: group.joinURL.absoluteString)
                    .frame(width: 190, height: 190)
                    .padding(16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .padding(4)
                    .background(Rainbow.angular, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                    .shadow(color: Rainbow.colors[4].opacity(0.25), radius: 24, y: 8)

                status(registered: group.registered)

                VStack(spacing: 10) {
                    ShareLink(item: group.joinURL, message: Text("Join my Rainbow Tag group: \(group.code)")) {
                        Label("Share invite", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(PrimaryButtonStyle())

                    Button(action: copy) {
                        Label(copied ? "Copied" : "Copy code", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
            }
            if let onContinue {
                Button("Continue", action: onContinue)
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(24)
        .navigationBarBackButtonHidden(onContinue != nil)
    }

    /// Whether typing the code works yet. The QR always does.
    private func status(registered: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(registered ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(registered ? "Code ready" : "Offline · the QR still works, the code once you're online")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private func copy() {
        guard let code = engine.group?.code else { return }
        UIPasteboard.general.string = code
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.snappy) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.snappy) { copied = false }
        }
    }
}

struct NicknameView: View {
    @Binding var name: String
    var onNext: () -> Void
    @FocusState private var focused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("What should friends call you?")
                .font(.largeTitle.bold())
            TextField("Nickname", text: $name)
                .font(.title)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .focused($focused)
                .onSubmit { if !trimmed.isEmpty { onNext() } }
                .onChange(of: name) { _, new in
                    if MemberRecord.truncatedName(new).count < new.utf8.count {
                        name = String(decoding: MemberRecord.truncatedName(new), as: UTF8.self)
                    }
                }
            Spacer()
            Button("Next", action: onNext)
                .buttonStyle(PrimaryButtonStyle())
                .disabled(trimmed.isEmpty)
                .opacity(trimmed.isEmpty ? 0.3 : 1)
        }
        .padding(24)
        .onAppear { focused = true }
    }
}

struct AvatarPickerView: View {
    var name: String
    var initial: Int? = nil
    var onDone: (Int) -> Void

    @State private var selected: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("Pick your avatar")
                .font(.largeTitle.bold())
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                ForEach(Avatars.all.indices, id: \.self) { i in
                    Button {
                        selected = i
                    } label: {
                        AvatarBubble(avatar: i, size: 68, ring: selected == i)
                            .scaleEffect(selected == i ? 1.08 : 1)
                            .animation(.snappy, value: selected)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Avatar \(Avatars.all[i])")
                }
            }
            Spacer()
            Button("Done") { if let selected { onDone(selected) } }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(selected == nil)
                .opacity(selected == nil ? 0.3 : 1)
        }
        .padding(24)
        .onAppear { if selected == nil { selected = initial } }
    }
}
