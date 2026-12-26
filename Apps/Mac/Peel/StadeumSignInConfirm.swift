import PeelCore
import PeelUI
import SwiftUI

/// Confirmation and result card for `peel://stadeum/signin` on macOS,
/// centered over the main window like `BoxLinkConfirm`.
struct StadeumSignInConfirm: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let controller = model.stadeumSignIn
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            if let offer = controller.asking {
                HStack(alignment: .top, spacing: Theme.Space.sm) {
                    Text(offer.question)
                        .font(Theme.font(16, .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Theme.Space.xs)
                    IconButton("xmark", help: String(localized: "Close")) { controller.decline() }
                        .padding(.top, -4)
                        .padding(.trailing, -6)
                }
                Text(offer.detail)
                    .font(Theme.font(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: Theme.Space.sm) {
                    Button {
                        controller.accept()
                    } label: {
                        Text(offer.yes).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.peel(.primary))
                    Button {
                        controller.decline()
                    } label: {
                        Text("Cancel").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.peel(.outline))
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.top, Theme.Space.xs)
            } else if let offer = controller.signing {
                HStack(spacing: Theme.Space.sm) {
                    ProgressView().controlSize(.small)
                    Text(offer.progress)
                        .font(Theme.font(14, .medium))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.sm)
            } else if let result = controller.result {
                HStack(alignment: .top, spacing: Theme.Space.sm) {
                    Image(systemName: result.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.succeeded ? .green : Theme.attention)
                    Text(result.title)
                        .font(Theme.font(16, .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Theme.Space.xs)
                    IconButton("xmark", help: String(localized: "Close")) { controller.dismissResult() }
                        .padding(.top, -4)
                        .padding(.trailing, -6)
                }
                Text(result.detail)
                    .font(Theme.font(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    controller.dismissResult()
                } label: {
                    Text("Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.primary))
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 340)
        .background {
            shape
                .fill(Theme.sidebar)
                .shadow(color: Theme.popoverShadow, radius: 10, y: 4)
        }
        .overlay(shape.strokeBorder(Theme.formEdge))
        .accessibilityElement(children: .contain)
    }
}
