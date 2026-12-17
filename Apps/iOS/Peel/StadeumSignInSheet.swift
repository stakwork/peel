import PeelCore
import PeelUI
import SwiftUI

/// Confirmation and result sheet for `peel://stadeum/signin` on iOS.
struct StadeumSignInSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let controller = model.stadeumSignIn
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            if let offer = controller.asking {
                Text("Sign in to \(offer.host)?")
                    .font(Theme.font(20, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Approve signing in to \(offer.host) with your Peel account.")
                    .font(Theme.font(15))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.sm)
                VStack(spacing: Theme.Space.sm) {
                    Button {
                        controller.accept()
                    } label: {
                        Text("Sign in").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.peel(.primary, size: .touch))
                    Button {
                        controller.decline()
                    } label: {
                        Text("Cancel").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.peel(.outline, size: .touch))
                }
            } else if let offer = controller.signing {
                HStack(spacing: Theme.Space.md) {
                    ProgressView()
                    Text("Signing in to \(offer.host)…")
                        .font(Theme.font(16, .medium))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if let result = controller.result {
                switch result {
                case .signedIn(let host):
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.green)
                        Text("Signed in to \(host)")
                            .font(Theme.font(20, .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("You can return to your browser.")
                        .font(Theme.font(15))
                        .foregroundStyle(.secondary)
                case .failed(_, let message):
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.attention)
                        Text("Sign-in failed")
                            .font(Theme.font(20, .semibold))
                    }
                    Text(message)
                        .font(Theme.font(15))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.sm)
                Button {
                    controller.dismissResult()
                } label: {
                    Text("Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.primary, size: .touch))
            }
        }
        .padding(24)
        .interactiveDismissDisabled(controller.signing != nil)
    }
}
