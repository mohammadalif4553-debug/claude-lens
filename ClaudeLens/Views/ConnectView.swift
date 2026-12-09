import SwiftUI

struct ConnectView: View {
  var viewModel: WearablesViewModel

  var body: some View {
    VStack(spacing: 24) {
      Spacer()
      Image(systemName: "eyeglasses")
        .font(.system(size: 72))
        .foregroundStyle(.tint)
      Text("Claude Lens")
        .font(.largeTitle.bold())
      VStack(alignment: .leading, spacing: 14) {
        Label("Spread all five fingers in front of the glasses to ask Claude what you're looking at.", systemImage: "hand.raised")
        Label("Tap your thumb and index finger together twice to start or stop a live voice session.", systemImage: "hand.tap")
        Label("Point at a question with your index finger for a second and Claude answers it, or checks your answer.", systemImage: "hand.point.up.left")
        Label("Turn on Developer Mode for your glasses in the Meta AI app first.", systemImage: "wrench.and.screwdriver")
      }
      .font(.callout)
      Spacer()
      Text("You'll be sent to the Meta AI app to approve the connection.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button {
        viewModel.connectGlasses()
      } label: {
        Text(viewModel.registrationState == .registering ? "Connecting…" : "Connect my glasses")
          .frame(maxWidth: .infinity)
          .padding(.vertical, 6)
      }
      .buttonStyle(.borderedProminent)
      .disabled(viewModel.registrationState == .registering)
    }
    .padding(24)
  }
}
