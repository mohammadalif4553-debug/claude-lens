import SwiftUI

struct SettingsView: View {
  @Bindable var settings: AppSettings
  var glasses: GlassesController
  var wearablesVM: WearablesViewModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          SecureField("Gemini API key", text: $settings.geminiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } header: {
          Text("Google Gemini key (free)")
        } footer: {
          Text("Free from aistudio.google.com. Used for quick look, solve and live when no Claude key is set. Google may use free-tier requests to improve its products, so don't point it at anything private.")
        }

        Section {
          SecureField("sk-ant-…", text: $settings.apiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } header: {
          Text("Anthropic API key (optional)")
        } footer: {
          Text("Optional and paid. If set, Claude answers instead of Gemini. Keys are stored in your Keychain.")
        }

        Section("Claude") {
          Picker("Model", selection: $settings.model) {
            ForEach(AppSettings.models, id: \.self) { Text($0) }
          }
          Picker("Effort", selection: $settings.effort) {
            ForEach(AppSettings.efforts, id: \.self) { Text($0) }
          }
          Text("Lower effort answers faster. Haiku is the fastest model; Opus is the smartest.")
            .font(.footnote).foregroundStyle(.secondary)
        }

        Section {
          VStack(alignment: .leading) {
            Text("Gesture sensitivity")
            Slider(value: $settings.gestureSensitivity, in: 0...1) {
              Text("Gesture sensitivity")
            } minimumValueLabel: {
              Text("Strict").font(.caption)
            } maximumValueLabel: {
              Text("Loose").font(.caption)
            }
          }
          Toggle("Show hand tracking readout", isOn: $settings.showGestureDebug)
        } header: {
          Text("Gestures")
        } footer: {
          Text("If gestures fire by accident, move toward Strict. If they don't register, move toward Loose. Changes apply next time you tap Start watching.")
        }

        Section {
          Stepper(
            "Live frame every \(settings.liveFrameInterval, specifier: "%.1f") s",
            value: $settings.liveFrameInterval, in: 0.5...5, step: 0.5)
        } header: {
          Text("Live session")
        } footer: {
          Text("Claude sees the two most recent frames each time you speak. Say \"end session\" or double tap again to stop.")
        }

        Section {
          Picker("Claude model", selection: $settings.translationModel) {
            ForEach(AppSettings.models, id: \.self) { Text($0) }
          }
          TextField("Speech model (blank = best for this iPhone)", text: $settings.whisperModel)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } header: {
          Text("Translate mode")
        } footer: {
          Text("For the fastest offline translation, download languages in iPhone Settings → Apps → Translate → Downloaded Languages (iOS 26 or later). Languages without a download go to Claude. Glide your thumb along your index finger twice to start or stop, or say \"translate mode\" in a live session.")
        }

        Section {
          Toggle("Use glasses buttons", isOn: $settings.useGlassesButtons)
            .onChange(of: settings.useGlassesButtons) { _, on in glasses.setUseGlassesButtons(on) }
        } header: {
          Text("Glasses buttons (experimental)")
        } footer: {
          Text("Capture button press: quick look. Press and hold: live session. Needs the Inputs feature enabled for this app in Meta's Wearables Developer Center.")
        }

        Section {
          Button("Disconnect glasses", role: .destructive) {
            glasses.stopWatching()
            wearablesVM.disconnectGlasses()
            dismiss()
          }
        }
      }
      .navigationTitle("Settings")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
  }
}
