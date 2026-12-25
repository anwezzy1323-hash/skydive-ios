import AssistantCore
import AVFoundation
import SwiftUI

#if ASSISTANT_PREVIEW
@main
struct AssistantPreviewApp: App {
    var body: some Scene {
        WindowGroup { AssistantView() }
    }
}
#endif

/// This surface has no reference to GlideAccount, WebRTC, pairing records or phone frames.
struct AssistantView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var session = AssistantSession()
    @State private var voice = AssistantVoice()
    @State private var pairing = ""
    @State private var prompt = ""
    @State private var shareCounter = false
    @State private var approveConnection = false
    @State private var approveVoice = false
    @State private var readAloud = true
    @FocusState private var editing: Bool

    private var chatGPT: Bool { session.selected.id == "chatgpt" }
    private var active: Bool { session.connected && session.phase != .paused }
    private var state: String {
        if voice.requesting { return "Requesting microphone access" }
        if voice.speaking { return "Speaking" }
        if voice.listening && session.phase == .ready { return "Listening" }
        return session.phase.rawValue.capitalized
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    provider
                    if let reason = session.selected.unavailableReason {
                        Text(reason).foregroundStyle(.secondary)
                    } else if !session.connected {
                        connection
                    } else {
                        counter
                        if active { request }
                        if chatGPT {
                            Button("Sign out on Mac", role: .destructive) {
                                clearInput()
                                session.disconnect()
                            }
                            Text("This requests revocation on your Mac. You can also revoke access in ChatGPT settings.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Voice assistant")
            .navigationBarTitleDisplayMode(.inline)
            #if !ASSISTANT_PREVIEW
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { stop(); dismiss() }
                }
            }
            #endif
            .safeAreaInset(edge: .bottom) {
                if session.connected || session.phase == .connecting { controls }
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .onDisappear { stop() }
        .onChange(of: scene) { _, phase in
            if phase == .background { stop() }
            else if phase == .inactive && (voice.listening || voice.speaking) { pause() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               raw == AVAudioSession.InterruptionType.began.rawValue, active { pause() }
        }
        .onChange(of: session.connected) { _, connected in
            if !connected { clearInput() }
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .confirming && readAloud && scene == .active {
                voice.speak("Tap Reset to confirm resetting the counter.")
            }
        }
        .onChange(of: session.result) { _, text in
            if readAloud && active && scene == .active { voice.speak(text) }
        }
        .alert("Use your ChatGPT plan?", isPresented: $approveConnection) {
            Button("Connect and test") {
                session.connect(pairing: pairing)
                pairing = ""
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sign in on your Mac. The connection test and every request use your plan and may consume available credits. No purchases or API keys. Only request text and approved counter data go through your Mac to OpenAI.")
        }
        .alert("Send voice transcripts?", isPresented: $approveVoice) {
            Button("Start listening") { listen() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Until you turn the mic off, each spoken request is automatically sent as text via your Mac to OpenAI using your plan. Nearby voices can trigger requests. Audio stays on this iPhone.")
        }
    }

    private var provider: some View {
        VStack(spacing: 10) {
            Picker("Provider", selection: Binding(get: { session.selected.id }, set: { id in
                guard id != session.selected.id else { return }
                clearInput()
                session.select(id)
            })) {
                ForEach(session.providers) { info in Text(info.name).tag(info.id) }
            }
            .pickerStyle(.menu)
            .font(.headline)
            SkydiveBloom(size: 76, listening: voice.listening, visible: true)
            Text(state).font(.title2.bold())
            Text(verbatim: session.status).privacySensitive()
            Label("No screen capture or phone control", systemImage: "lock.shield")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private var connection: some View {
        if session.phase == .connecting {
            ProgressView()
        } else if chatGPT {
            Text("Start the companion on a trusted Mac and enter its one-time pairing string. Complete ChatGPT sign-in on that Mac.")
            SecureField("IP:port:secret", text: $pairing)
                .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.oneTimeCode)
                .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
            Button("Connect to Mac") { editing = false; approveConnection = true }
                .buttonStyle(.borderedProminent).disabled(pairing.isEmpty)
        } else {
            Text("Practice with a simulated counter. Requests stay on this device. No sign-in or phone pairing needed.")
            Button("Start offline") { session.connect() }
                .buttonStyle(.borderedProminent)
        }
    }

    private var counter: some View {
        VStack(spacing: 12) {
            Text("Simulated counter").font(.headline)
            Text(session.count, format: .number)
                .font(.system(size: 48, weight: .medium, design: .rounded))
                .contentTransition(.numericText())
            if active {
                Toggle("Allow reading and changing the counter for the next request", isOn: $shareCounter)
                    .font(.subheadline)
            }
            if !session.response.isEmpty {
                Text(verbatim: session.response).privacySensitive()
            }
            if !session.result.isEmpty && session.result != session.response {
                Text(verbatim: session.result).privacySensitive().font(.callout)
            }
            if session.phase == .confirming {
                Text("Reset the counter to zero?").bold()
                HStack {
                    Button("Cancel") { interrupt() }
                    Button("Reset", role: .destructive) { session.confirm() }
                }.buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 20))
    }

    private var request: some View {
        VStack(spacing: 12) {
            Text("Try “increment three times” or “reset”. Speak again or tap Interrupt to cancel remaining actions. Say “pause” or “stop” for local controls.")
                .font(.subheadline).foregroundStyle(.secondary)
            if !voice.partial.isEmpty { Text(verbatim: voice.partial).italic().privacySensitive() }
            if !voice.issue.isEmpty { Text(voice.issue).font(.footnote).foregroundStyle(.secondary) }
            HStack {
                TextField("Type a request", text: $prompt)
                    .privacySensitive().focused($editing).textFieldStyle(.roundedBorder)
                    .onSubmit { sendTyped() }
                Button("Send") { sendTyped() }
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Toggle("Speak replies", isOn: $readAloud)
                .onChange(of: readAloud) { _, enabled in if !enabled { voice.stopSpeaking() } }
            Text(chatGPT ? "Only text and approved counter data go to OpenAI through your Mac. English speech recognition runs locally." : "Offline • English speech recognition and playback run locally.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if active {
                Button {
                    if voice.listening || voice.requesting { voice.stop() }
                    else if chatGPT { approveVoice = true }
                    else { listen() }
                } label: {
                    Label(voice.listening ? "Listening · Mic off" : voice.requesting ? "Cancel microphone" : "Start listening",
                          systemImage: voice.listening ? "mic.slash.fill" : "mic.fill")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
            }
            HStack {
                if session.connected {
                    if active {
                        Button("Interrupt") { interrupt() }
                        Button("Pause") { pause() }
                    } else {
                        Button("Resume") { session.resume() }
                    }
                }
                Spacer()
                Button(role: .destructive) { stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }.buttonStyle(.borderedProminent)
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .background(.regularMaterial)
    }

    private func listen() {
        editing = false
        voice.listen(interrupt: { session.interrupt() }, submit: { phrase in
            let command = phrase.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            switch command {
            case "stop", "stop session": stop()
            case "pause", "pause session": pause()
            case "cancel", "interrupt", "cancel request": interrupt()
            default: submit(phrase)
            }
        })
    }

    private func interrupt() {
        if !voice.partial.isEmpty { voice.stop() }
        else { voice.stopSpeaking() }
        shareCounter = false
        session.interrupt()
    }

    private func sendTyped() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        voice.stop()
        editing = false
        prompt = ""
        submit(text)
    }

    private func submit(_ text: String) {
        guard active, scene == .active else { return }
        session.submit(text, shareCounter: shareCounter)
        shareCounter = false
    }

    private func clearInput() {
        voice.stop()
        editing = false
        shareCounter = false
        prompt = ""
        pairing = ""
    }

    private func pause() {
        clearInput()
        session.pause()
    }

    private func stop() {
        clearInput()
        session.stop()
    }
}
