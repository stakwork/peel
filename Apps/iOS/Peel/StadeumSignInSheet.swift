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
                Text(offer.question)
                    .font(Theme.font(20, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(offer.detail)
                    .font(Theme.font(15))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.sm)
                VStack(spacing: Theme.Space.sm) {
                    Button {
                        controller.accept()
                    } label: {
                        Text(offer.yes).frame(maxWidth: .infinity)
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
                    Text(offer.progress)
                        .font(Theme.font(16, .medium))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if let result = controller.result {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: result.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(result.succeeded ? .green : Theme.attention)
                    Text(result.title)
                        .font(Theme.font(20, .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(result.detail)
                    .font(Theme.font(15))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
