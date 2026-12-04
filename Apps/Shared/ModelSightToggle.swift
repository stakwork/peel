import PeelUI
import SwiftUI

/// Compact per-picture privacy toggle under a pending image in the agent
/// chat's composer, on the Mac and the phone alike: on (`Send image`) until
/// tapped off (`Text only`), with a tiny info button opening a popover that
/// explains the privacy tradeoff (`ModelSight`). Nothing for any other file
/// or chat; the state is dropped with the file.
struct ModelSightToggle: View {
    @Environment(AppModel.self) private var model
    let file: URL
    let composer: ComposerID

    @State private var showingInfo = false

    var body: some View {
        if model.offersModelSight(file, in: composer) {
            let on = model.modelMaySee(file, in: composer)
            HStack(spacing: 3) {
                Button {
                    model.setModelMaySee(!on, for: file, in: composer)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: on ? "eye" : "eye.slash")
                            .font(.system(size: 10, weight: .medium))
                        Text(on ? ModelSight.title : ModelSight.offTitle)
                            .font(Theme.font(11, .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(on ? Theme.mentionText : Theme.secondaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(on ? Theme.mentionFill : Theme.quote, in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(ModelSight.help)
                .accessibilityLabel(ModelSight.infoLabel)
                .accessibilityValue(on ? ModelSight.title : ModelSight.offTitle)
                .accessibilityHint(ModelSight.help)

                Button {
                    showingInfo.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiaryText)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(ModelSight.infoLabel)
                .accessibilityLabel(ModelSight.infoLabel)
                .popover(isPresented: $showingInfo) {
                    ModelSightInfo(isOn: on)
                        .presentationCompactAdaptation(.popover)
                }
            }
        }
    }
}

private struct ModelSightInfo: View {
    let isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ModelSight.infoLabel)
                .font(Theme.font(12, .semibold))
                .foregroundStyle(Theme.text)
            row(icon: "eye", title: ModelSight.title, detail: ModelSight.onHelp, active: isOn)
            row(icon: "eye.slash", title: ModelSight.offTitle, detail: ModelSight.offHelp, active: !isOn)
        }
        .padding(12)
        .frame(width: 240, alignment: .leading)
    }

    private func row(icon: String, title: String, detail: String, active: Bool) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(active ? Theme.mentionText : Theme.secondaryText)
                .frame(width: 14, alignment: .center)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.font(11, .semibold))
                    .foregroundStyle(active ? Theme.text : Theme.secondaryText)
                Text(detail)
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
