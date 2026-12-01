import PeelCore
import PeelUI
import SwiftUI

/// Talk to Jamie on `home` (docs/talk.md): the Talk window opens, calling.
/// On a Hive workspace's row and a linked box's (docs/box-talk.md) in
/// Account › Connections.
struct TalkButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let home: TalkHome

    var body: some View {
        Button("Talk to Jamie") {
            model.talk.talk(to: home)
            openWindow(id: TalkWindow.id)
        }
        .buttonStyle(.peel(.outline))
    }
}
