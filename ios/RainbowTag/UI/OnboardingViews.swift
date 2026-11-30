import SwiftUI

struct WelcomeView: View {
    var onCreate: () -> Void
    var onJoin: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            Text("Rainbow Tag")
                .font(.system(size: 56, weight: .bold))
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

            TextField("00000", text: $code)
                .font(.system(size: 48, weight: .semibold, design: .monospaced))
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focused)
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
                    .font(.system(size: 52, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
                QRCodeImage(text: group.joinURL.absoluteString)
                    .frame(maxWidth: 240)
                    .padding(16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 20))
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
                        AvatarBubble(avatar: i, size: 68)
                            .overlay(Circle().stroke(Color.primary, lineWidth: selected == i ? 3 : 0))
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
