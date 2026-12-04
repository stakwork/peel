import PeelUI
import SwiftUI

/// Compact per-picture privacy switch under a pending image in the agent
/// chat's composer, on the Mac and the phone alike: `Send image` switch
/// (on by default) beside a tiny info button opening a popover that explains
/// the privacy tradeoff (`ModelSight`). Nothing for any other file or chat;
/// the state is dropped with the file.
struct ModelSightToggle: View {
    @Environment(AppModel.self) private var model
    let file: URL
    let composer: ComposerID

    @State private var showingInfo = false

    #if os(iOS)
    /// A finger's size on the phone: the symbol bigger, and room around it to tap.
    private static let infoSize: CGFloat = 17
    private static let infoTarget: CGFloat = 32
    #else
    private static let infoSize: CGFloat = 11
    private static let infoTarget: CGFloat = 16
    #endif

    var body: some View {
        if model.offersModelSight(file, in: composer) {
            let on = Binding(
                get: { model.modelMaySee(file, in: composer) },
                set: { model.setModelMaySee($0, for: file, in: composer) }
            )
            HStack(spacing: 4) {
                Toggle(isOn: on) {
                    Text(ModelSight.title)
                        .font(Theme.font(11, .medium))
                        .foregroundStyle(on.wrappedValue ? Theme.text : Theme.secondaryText)
                        .lineLimit(1)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
                .help(ModelSight.help)
                .accessibilityLabel(ModelSight.title)
                .accessibilityHint(ModelSight.help)

                Button {
                    showingInfo.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: Self.infoSize))
                        .foregroundStyle(Theme.tertiaryText)
                        .frame(width: Self.infoTarget, height: Self.infoTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ModelSight.infoLabel)
                .accessibilityLabel(ModelSight.infoLabel)
                .popover(isPresented: $showingInfo) {
                    ModelSightInfo(isOn: on.wrappedValue)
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
