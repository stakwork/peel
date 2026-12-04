import PeelUI
import SwiftUI

/// Compact per-picture vision toggle under a pending image in the agent
/// chat's composer, on the Mac and the phone alike: on (`Vision`) until
/// tapped off (`Text only`), with the fuller explanation on hover and in
/// VoiceOver (`ModelSight`). Nothing for any other file or chat; the state
/// is dropped with the file.
struct ModelSightToggle: View {
    @Environment(AppModel.self) private var model
    let file: URL
    let composer: ComposerID

    var body: some View {
        if model.offersModelSight(file, in: composer) {
            let on = model.modelMaySee(file, in: composer)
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
            .accessibilityLabel(ModelSight.title)
            .accessibilityValue(on ? ModelSight.title : ModelSight.offTitle)
            .accessibilityHint(ModelSight.help)
        }
    }
}
