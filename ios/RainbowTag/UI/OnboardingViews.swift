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

/// The group's code and QR, shown after creating and from the home screen.
struct ShareGroupView: View {
    @EnvironmentObject var engine: MeshEngine
    var onContinue: (() -> Void)?

    var body: some View {
        VStack(spacing: 24) {
            if let group = engine.group {
                Text("Your group")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text(spaced(group.code))
                    .font(.system(size: 52, weight: .bold, design: .rounded).monospacedDigit())
                    .textSelection(.enabled)
                QRCodeImage(text: group.joinURL.absoluteString)
                    .frame(maxWidth: 220)
                    .padding(18)
                    .background(.white, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .padding(4)
                    .background(Rainbow.angular, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
                Text(group.registered
                     ? "Friends type the code, or scan the QR."
                     : "Scan the QR to join. The code starts working once you're online.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                ShareLink(item: group.joinURL) {
                    Label("Send invite link", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(SecondaryButtonStyle())
            }
            Spacer()
            if let onContinue {
                Button("Continue", action: onContinue)
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(24)
        .navigationBarBackButtonHidden(onContinue != nil)
    }

    private func spaced(_ code: String) -> String {
        code.map(String.init).joined(separator: " ")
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
