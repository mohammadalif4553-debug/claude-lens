import MWDATCamera
import MWDATCore
import SwiftUI

struct ControlView: View {
  var glasses: GlassesController
  var assistant: Assistant
  var wearablesVM: WearablesViewModel
  @State private var showSettings = false
  @State private var settings = AppSettings.shared
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text(!settings.apiKey.isEmpty
            ? "Answers come from Claude."
            : !settings.geminiKey.isEmpty
              ? "Free mode: answers come from Google Gemini, with Apple's on-device AI as backup."
              : "Free offline mode: answers come from Apple's on-device AI. Add a free Gemini key in Settings for smarter answers.")
            .font(.footnote)
            .foregroundStyle(.secondary)

          preview

          statusCard

          HStack(spacing: 12) {
            Button {
              if glasses.isWatching {
                glasses.stopWatching()
                KeepAlive.shared.stop()
              } else {
                KeepAlive.shared.start()
                Task { await glasses.startWatching() }
              }
            } label: {
              Label(glasses.isWatching ? "Stop watching" : "Start watching", systemImage: glasses.isWatching ? "stop.circle" : "hand.raised")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!glasses.hasActiveDevice && !glasses.isWatching)
          }

          HStack(spacing: 12) {
            Button {
              assistant.handle(.gesture(.spread))
            } label: {
              Label("Quick look", systemImage: "eye").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!glasses.isWatching)

            Button {
              assistant.handle(.gesture(.pointHold))
            } label: {
              Label("Solve", systemImage: "function").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!glasses.isWatching)

            Button {
              assistant.toggleLive()
            } label: {
              Label(assistant.isLive ? "End live" : "Go live", systemImage: assistant.isLive ? "phone.down" : "waveform")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(assistant.isLive ? .red : .accentColor)
          }

          Button {
            if assistant.translator.isOn { assistant.stopTranslate() } else { assistant.startTranslate() }
          } label: {
            Label(assistant.translator.isOn ? "Stop translating" : "Translate (any language → English)",
                  systemImage: "character.bubble")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.bordered)
          .tint(assistant.translator.isOn ? .red : .accentColor)

          if assistant.translator.status != .off {
            TranslatorPanel(translator: assistant.translator)
          }

          if !assistant.lastHeard.isEmpty {
            labeled("You said", assistant.lastHeard)
          }
          if !assistant.lastAnswer.isEmpty {
            labeled("Claude", assistant.lastAnswer)
          }
          if let error = assistant.lastError ?? glasses.lastError {
            Text(error).font(.footnote).foregroundStyle(.red)
          }

          if !assistant.log.isEmpty {
            Text("Activity").font(.headline)
            ForEach(assistant.log, id: \.self) { line in
              Text(line).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
          }
        }
        .padding()
      }
      .navigationTitle("Claude Lens")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button { showSettings = true } label: { Image(systemName: "gearshape") }
        }
      }
      .sheet(isPresented: $showSettings) {
        SettingsView(settings: settings, glasses: glasses, wearablesVM: wearablesVM)
      }
      .alert("Allow camera access", isPresented: Binding(
        get: { glasses.needsCameraPermission },
        set: { if !$0 { glasses.needsCameraPermission = false } }
      )) {
        Button("Continue") { Task { await glasses.requestCameraPermission() } }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("You'll be sent to the Meta AI app to let Claude Lens use your glasses camera.")
      }
      .onChange(of: settings.liveFrameInterval, initial: true) { _, value in
        glasses.setLiveFrameInterval(value)
      }
    }
  }

  @ViewBuilder private var preview: some View {
    ZStack(alignment: .bottomLeading) {
      RoundedRectangle(cornerRadius: 16).fill(.black)
      if let image = glasses.previewImage {
        Image(uiImage: image)
          .resizable()
          .scaledToFit()
          .clipShape(RoundedRectangle(cornerRadius: 16))
      } else {
        Text(glasses.isWatching ? "Waiting for the camera…" : "Camera off")
          .foregroundStyle(.white.opacity(0.7))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      if settings.showGestureDebug, glasses.isWatching {
        VStack(alignment: .leading, spacing: 2) {
          Text("hand: \(glasses.debug.phase)")
          Text(String(format: "spread %.2f  pinch %.2f", glasses.debug.tipSpread, glasses.debug.pinchDistance))
          Text(String(format: "thumb→index %.2f  along %.2f", glasses.debug.thumbToIndex, glasses.debug.thumbAlongIndex))
        }
        .font(.caption.monospaced())
        .padding(6)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(.white)
        .padding(8)
      }
    }
    .frame(height: 360)
  }

  @ViewBuilder private var statusCard: some View {
    VStack(alignment: .leading, spacing: 4) {
      row("Glasses", glasses.hasActiveDevice ? "connected" : "not found (wear them and open the Meta AI app)")
      row("Session", glasses.sessionState.description)
      row("Camera", streamText)
      row("Claude", modeText)
      if settings.useGlassesButtons {
        row("Glasses buttons", glasses.inputsStatus)
      }
    }
    .font(.callout)
    .padding()
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
  }

  private var streamText: String {
    switch glasses.streamState {
    case .streaming: return "watching for gestures"
    case .paused: return "paused (tap the glasses touchpad to resume)"
    case .starting, .waitingForDevice: return "starting"
    case .stopping: return "stopping"
    case .stopped: return "off"
    }
  }

  private var modeText: String {
    switch assistant.mode {
    case .idle: return "ready"
    case .lookingQuick: return "looking…"
    case .solving: return "solving…"
    case .live(.listening): return "live: listening"
    case .live(.thinking): return "live: thinking"
    case .live(.speaking): return "live: speaking"
    }
  }

  private func row(_ title: String, _ value: String) -> some View {
    HStack(alignment: .top) {
      Text(title).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
      Text(value)
    }
  }

  private func labeled(_ title: String, _ text: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(text)
    }
  }
}


struct TranslatorPanel: View {
  var translator: LiveTranslator

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      switch translator.status {
      case .loadingModel(let note):
        HStack { ProgressView(); Text(note).font(.footnote) }
      case .failed(let message):
        Text(message).font(.footnote).foregroundStyle(.red)
      case .listening:
        Text(translator.heardText.isEmpty ? "Listening…" : translator.heardText)
          .font(.callout).foregroundStyle(.secondary)
      case .off:
        EmptyView()
      }
      ForEach(translator.lines) { line in
        VStack(alignment: .leading, spacing: 2) {
          Text(line.english).font(.body.weight(.medium))
          Text("\(line.language): \(line.original)").font(.caption).foregroundStyle(.secondary)
          Text(String(format: "%@ · %.1f s", line.engine, line.latency)).font(.caption2).foregroundStyle(.tertiary)
        }
      }
    }
    .padding()
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
  }
}
