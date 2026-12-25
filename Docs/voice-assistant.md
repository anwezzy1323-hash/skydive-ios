# Voice assistant preview

Choose **Voice assistant** in the iOS app or build the standalone simulator target. The only controllable surface in this milestone is a simulated counter. The new mode works without phone pairing, Skydive access, API keys or a purchase. The existing live session remains separate.

## Provider support

| Selection | What runs | Subscription policy |
| --- | --- | --- |
| Offline demo | Local deterministic English commands, streamed text and simulated actions | No network or account. This is a fixture, not a local LLM. |
| ChatGPT | Experimental Mac companion with OAuth, model discovery and public Responses streaming | [Eligible Plus and Pro accounts](https://developers.openai.com/cookbook/articles/sign-in-with-chatgpt) can grant plan use. Availability depends on the account, workspace, region and preview. Live inference remains unverified. |
| Claude | Disabled | [Anthropic](https://code.claude.com/docs/en/legal-and-compliance) prohibits third-party Claude.ai login and routing user requests through subscription credentials. |
| Gemini | Disabled | [Google](https://geminicli.com/docs/resources/tos-privacy/) prohibits third-party access to the services behind Gemini CLI using its OAuth. |
| Other local models | No model bundled | Add an adapter only after checking model licensing, resource needs and capabilities. |

The ChatGPT connection test and subsequent requests may use **available plan credits**. Review the in-app prompt first. There is no API billing fallback, automatic purchase, cookie import, shared Codex login or private inference endpoint in this mode.

## Run without signing in

On a Mac with Xcode 27, an iOS 27 simulator and XcodeGen, start in the repository root.

```sh
xcodegen generate --spec assistant-preview.yml
xcodebuild -project AssistantPreview.xcodeproj -scheme AssistantPreview \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Open AssistantPreview.xcodeproj in Xcode, choose an iPhone **simulator** and run. This target uses the existing SwiftUI and Metal artwork without DeviceHub, the VPN extension, WebRTC or a developer team. For the full unsigned app see [the existing build](../README.md#build-for-iphone) and `bash Scripts/build-macos.sh`. Neither build step installs on a phone.

1. Select **Offline demo** and **Start offline**. Approve the counter for the next request.
2. Choose **Start listening**, allow microphone and speech recognition and say “increment three times”. The recognizer requires on-device US English support and local assets. If the simulator lacks voice processing or recognition, type the phrase and select **Send**. A typed turn turns off the microphone.
3. Watch the streamed reply. At 1, press **Interrupt** or speak again. A first recognition partial cancels speech and queued work. Completed effects stay visible. No approval carries into the next turn. Pause cancels work and releases the mic. Resume allows a new request.
4. Approve again and say “what is the count”. With **Speak replies** enabled, local speech reads the result. For a reset, approve the next request, say “reset” and tap **Reset**. To exercise stale rejection, wait at least 30 seconds before tapping. The count must stay unchanged.
5. **Stop** closes the connection and clears the transcript. Switching providers cancels the old turn. The counter stays on the simulated screen. A new provider cannot receive its value without another approval.

## ChatGPT setup after explicit authorization

OpenAI documents [native iOS OAuth](https://developers.openai.com/siwc/native-mobile) for reviewed apps with registered HTTPS callbacks. This repository has no approved client ID and associated domain for that flow. The [open-source dynamic registration flow](https://developers.openai.com/siwc/token-sharing-open-source/sign-in) specifies a system browser and a callback on `http://127.0.0.1:<port>/auth/callback`. The companion is the local agent host. OAuth and API calls stay on the Mac.

1. In a private, interactive Mac terminal run `swift run --package-path Assistant SkydiveCompanion`. Default binding is loopback for the simulator. For a separately authorized physical-device trial on a trusted LAN, supply `--host` with the Mac's private IPv4 address. Never port-forward it.
2. Enter the displayed one-use string in **ChatGPT → Connect to Mac**. Treat it as a secret. Keep it out of logs, recordings and shared clipboards. It expires after two minutes or the first connection. Clear terminal scrollback after pairing. If pairing fails or you stop, restart the companion for a new code.
3. **Connect and test** permits one plan verification request. Complete browser sign-in and grant plan access when prompted on the Mac. On reconnect, a usable saved grant can skip the browser. The UI shows the selected profile number, verified plan access and model slug only after successful streaming. It does not infer a Plus or Pro tier from identity.
4. Try the same counter exercise. With the mic on, each finished transcript is sent automatically after the voice disclosure. Nearby speech can trigger requests. Audio and screenshots never enter the adapter. Use Stop to end the session without deleting the Keychain grant.

Mac options apply on the next pairing. Use `--reauthorize` for a fresh browser flow, `--add-account` for another registration or `--account 2` to reauthorize profile two. The first visible model in server order is the default. Use `--model SLUG` to select a visible model instead. A missing model fails closed. Only one companion can hold the grant store at once.

Use **Sign out on Mac** while connected or stop the companion and run `swift run --package-path Assistant SkydiveCompanion --sign-out` for the selected profile. This requests refresh-token revocation and clears local credentials. Registration IDs and subject bindings persist for reauthorization. If revocation is unconfirmed, remove access in ChatGPT settings. After a quota error, check ChatGPT Settings → Usage before reconnecting. There is no automatic retry or paid fallback.

## Architecture and boundaries

- **Baseline audit.** GlideLive owns the legacy WebRTC offer, audio session, microphone, rendered screen track, data channel, cancellation and Live Activity. GlideCommands decodes legacy coordinates, contacts and navigation feedback. CellUseRuntime and PhoneActionRunner bind physical inputs to transport context and fresh frames. The new mode never passes model text into those decoders or reads legacy credentials. The existing pairing and Live Activity stay with the legacy mode.
- **Session.** AssistantView owns consent and the voice controls. AssistantVoice uses AVAudioEngine, on-device Speech partials, an 800 ms silence window and AVSpeechSynthesizer. UI text streams during inference. Speech starts after a completed reply or validated local effect. AssistantSession invalidates a generation on cancel, switch or pause and ignores late callbacks. Backgrounding stops the session.
- **Providers.** Add a Registration with capabilities, availability and a factory in Providers.swift. Implement AssistantProvider for connect, streamed deltas, typed proposals, cancel, close and revoke. Turn contains only request text and an optional counter value. The adapter never gets the executor or the approval token.
- **Transport.** Pairing.swift frames Codable packets over Network.framework. Each listener uses a new 256-bit key, HKDF-derived directional keys and ChaChaPoly authenticated records with sequence numbers. A single accepted connection consumes the listener. Request IDs correlate cancellation and replies. Anyone with the code can race pairing. Protect the code and use a trusted Mac. Stop cancels local work immediately and remote work on a best-effort basis.
- **Authentication.** ChatGPTAuth creates a host ID, binds state, nonce, PKCE S256 and the issued client ID, validates the signed identity and verifies both resource.invoke and chatgpt.tokens.use.direct. Keychain storage is device-only. Refresh rotates credentials. See [token reference](https://developers.openai.com/siwc/token-sharing-open-source/token-reference) and [recovery](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery).
- **Inference.** Inference uses [GET /v1/models and POST /v1/responses](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference) at api.openai.com with store disabled and streaming enabled. Each turn is independent. A text delta and response.completed are required for the tool-free probe. Failed or incomplete streams cannot execute proposals. The [preview limits](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations) exclude native computer use and audio. A namespaced function can propose a counter change only on approved turns.
- **Action boundary.** ActionExecutor checks the active turn, observation ID and value, cancellation and monotonic age at every effect. Only a fixed local counter is eligible. Unknown, security and credential screens are rejected. No OCR text, raw pixels, screen instructions, arbitrary shell, coordinates or provider-supplied confirmation enter execution. At most three increments are allowed per observation. A reset requires fresh local confirmation. No physical security-screen classifier is claimed.

## Verification and next milestones

Run from the root with Swift 6. On macOS bootstrap the pinned DeviceHub checkout first for Runtime. The Assistant package and standalone simulator target are independent of that checkout.

```sh
swift test
swift test --package-path Runtime
python3 Scripts/test-bootstrap.py
swift test --package-path Assistant
swift test --package-path Assistant --filter IntegrationTests
```

The integration fixtures replace the browser, secure storage, socket and HTTP service. They exercise the actual scope checks, catalog selection, probe, stream parser, session and simulated executor. SessionTests interrupts a three-step queue after one effect. ActionTests advances a test clock through expiry. The Apple-only record test requires CryptoKit.

Next steps are an Xcode build and simulator voice check, an authorized live Plus or Pro probe and tool call, pairing review and device audio testing. Before any physical control, design explicit per-frame selection and redaction, local sensitive-screen detection, mandatory confirmation for consequential effects and a fresh CellUse frame for each action. Keep device delivery disabled until those protections can be validated. Later work includes new-mode Live Activity controls, a local model adapter and a reviewed native OAuth client if approved.
