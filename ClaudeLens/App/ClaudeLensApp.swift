import MWDATCore
import SwiftUI

@main
struct ClaudeLensApp: App {
  @State private var wearablesViewModel: WearablesViewModel
  @State private var glasses: GlassesController
  @State private var assistant: Assistant

  init() {
    do {
      try Wearables.configure()
    } catch {
      NSLog("[ClaudeLens] Failed to configure Wearables SDK: \(error)")
    }
    let wearables = Wearables.shared
    let glasses = GlassesController(wearables: wearables)
    _wearablesViewModel = State(wrappedValue: WearablesViewModel(wearables: wearables))
    _glasses = State(wrappedValue: glasses)
    _assistant = State(wrappedValue: Assistant(glasses: glasses))
  }

  var body: some Scene {
    WindowGroup {
      Group {
        if wearablesViewModel.registrationState == .registered {
          ControlView(glasses: glasses, assistant: assistant, wearablesVM: wearablesViewModel)
        } else {
          ConnectView(viewModel: wearablesViewModel)
        }
      }
      .alert("Something went wrong", isPresented: $wearablesViewModel.showError) {
        Button("OK") { wearablesViewModel.dismissError() }
      } message: {
        Text(wearablesViewModel.errorMessage)
      }
      .background(RegistrationView(viewModel: wearablesViewModel))
    }
  }
}
