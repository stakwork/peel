import PeelCore
import PeelUI
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The phone's composer (docs/design/iphone.md, decision 7 and screen 10):
/// attach (+) outside a glass capsule; inside it the text, growing to about
/// six lines then scrolling, the send-sats bolt in a direct message, and
/// the mic while it is empty, Send (filled blue) once something is typed.
/// `@` in a tribe lists who to mention above it. A chat's own controls
/// (the agent's voice mode) go in `accessory`, inside the capsule beside
/// the mic, so the bar is one piece and the field keeps its width; like the
/// mic they give way to Send once something is typed. Its draft, what it
/// replies to and its files are the model's (`drafts`, `replyTargets`,
/// `pendingFiles`), per composer, so a thread's draft outlives its sheet.
struct PhoneComposer<Accessory: View>: View {
    @Environment(AppModel.self) private var model
    let composer: ComposerID
    let placeholder: String
    /// In a tribe: who `@` offers (`AppModel.mentionLoader`).
    var loadMentionable: (@MainActor @Sendable () async -> [TribeMember])?
    /// A direct message with someone (not the agent): the bolt shows.
    var paysTo: String?
    /// Shown inside the capsule while the field is empty.
    let accessory: Accessory

    init(
        composer: ComposerID, placeholder: String,
        loadMentionable: (@MainActor @Sendable () async -> [TribeMember])? = nil,
        paysTo: String? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.composer = composer
        self.placeholder = placeholder
        self.loadMentionable = loadMentionable
        self.paysTo = paysTo
        self.accessory = accessory()
    }

    @State private var mention: String?
    @State private var mentionable: [TribeMember] = []
    @State private var insertion: MentionInsertion?
    @State private var recorder = VoiceRecorder()
    @Environment(\.scenePhase) private var scenePhase

    private var files: [URL] { model.pendingFiles[composer] ?? [] }

    private var draft: Binding<String> {
        Binding(get: { model.drafts[composer] ?? "" }, set: { model.drafts[composer] = $0 })
    }

    private var canSend: Bool {
        !(model.drafts[composer] ?? "").trimmed.isEmpty || !files.isEmpty
    }

    private var suggestions: [TribeMember] {
        guard let mention else { return [] }
        return MentionQuery.suggestions(mentionable, typed: mention)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            let shown = suggestions
            if !shown.isEmpty {
                MentionList(members: shown) { member in
                    insertion = MentionInsertion(id: (insertion?.id ?? 0) + 1, alias: member.alias)
                }
                .padding(.leading, Theme.touchTarget + Theme.Space.sm)
                .transition(.opacity)
            }
            HStack(alignment: .bottom, spacing: Theme.Space.sm) {
                if model.takesFiles(composer) {
                    AttachButton(composer: composer)
                }
                capsule
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.bottom, Theme.Space.sm)
        .animation(.easeOut(duration: 0.15), value: mention == nil)
        .task(id: mention != nil) {
            if mention != nil, let loadMentionable { mentionable = await loadMentionable() }
        }
    }

    private var capsule: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let editing = model.signal.editingMessages[composer] {
                HStack(spacing: 8) {
                    Image(systemName: "pencil")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SignalBrand.blue)
                    Text("Editing Signal message")
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                    if let text = editing.content, !text.isEmpty {
                        Text(text)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        model.cancelEditingSignalMessage(in: composer)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel editing")
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }
            if let target = model.replyTargets[composer] {
                ReplyingTo(message: target) { model.cancelReply(in: composer) }
            }
            if !files.isEmpty {
                FilesTray(files: files, composer: composer) { model.removeFile($0, from: composer) }
            }
            HStack(alignment: .bottom, spacing: 0) {
                if let chat = composer.chat, composer.thread == nil,
                   model.isMergedContact(chat) || SignalChatID.isSignal(chat) || NostrChatID.isNostr(chat),
                   !recorder.state.isRecording {
                    SignalTransportPill(chat: chat, composer: composer)
                        .padding(.leading, 10)
                        .padding(.bottom, 9)
                }
                if recorder.state.isRecording {
                    VoiceRecordingIndicator(state: recorder.state)
                } else {
                    ComposerTextField(
                        text: draft, placeholder: placeholder, focusRequest: model.composerFocus[composer] ?? 0,
                        mention: $mention, insertion: insertion
                    )
                    .padding(.leading, 12)
                }
                if let paysTo, composer.chat != nil, composer.thread == nil, model.showsSphinxControls(for: composer) {
                    ComingButton(systemImage: "bolt", label: String(localized: "Send sats"),
                                 note: String(localized: "Sending sats to \(paysTo) from here is coming. Send from the Mac for now."))
                        // Hidden while the mic is held, keeping its space so
                        // the mic does not move under the finger.
                        .opacity(recorder.state.isRecording ? 0 : 1)
                        .allowsHitTesting(!recorder.state.isRecording)
                        .accessibilityHidden(recorder.state.isRecording)
                }
                if canSend {
                    // A restore that settled with no name to recover leaves
                    // this empty until it is set (onboarding asks for one
                    // then; this is the backstop).
                    let active = composer.chat.map { model.activeTransport(for: $0, in: composer) } ?? .sphinx
                    let hasName = model.myAlias?.nilIfEmpty != nil || active != .sphinx
                    SendButton(enabled: hasName) { Task { await model.sendDraft(from: composer) } }
                } else {
                    // Hidden while the mic is held, as the bolt is.
                    accessory
                        .opacity(recorder.state.isRecording ? 0 : 1)
                        .allowsHitTesting(!recorder.state.isRecording)
                        .accessibilityHidden(recorder.state.isRecording)
                    HoldToRecordButton(recorder: recorder) { file in sendVoice(file) }
                }
            }
            if recorder.denied {
                Text("Allow the microphone in Settings to record voice messages.")
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 16)
                    .padding(.bottom, Theme.Space.sm)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { recorder.cancel() }
        }
        // `.circular`, not `.continuous`: a squircle at half the height reads
        // tighter than the round `+` and the round buttons at the other end.
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Theme.touchTarget / 2, style: .circular))
    }
}

extension PhoneComposer where Accessory == EmptyView {
    init(
        composer: ComposerID, placeholder: String,
        loadMentionable: (@MainActor @Sendable () async -> [TribeMember])? = nil,
        paysTo: String? = nil
    ) {
        self.init(composer: composer, placeholder: placeholder, loadMentionable: loadMentionable, paysTo: paysTo) { EmptyView() }
    }
}

extension PhoneComposer {
    /// A recording goes as one voice message (an audio attachment) through
    /// the model's send path, to a contact or a tribe alike.
    fileprivate func sendVoice(_ file: URL) {
        model.addFiles([file], to: composer)
        Task { await model.sendDraft(from: composer) }
    }
}

/// Send: a 32 pt filled circle with an arrow, in a 44 pt target. Dimmed and
/// inert without a name to send under (`enabled`).
private struct SendButton: View {
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Theme.buttonText)
                .frame(width: 32, height: 32)
                .background(Theme.button.opacity(enabled ? 1 : 0.4), in: Circle())
                .frame(width: Theme.touchTarget, height: Theme.touchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("Send")
        .accessibilityHint(enabled ? Text("Set your name first, in You") : Text(verbatim: ""))
    }
}

/// A button for what is not built on the phone yet: its menu says so
/// rather than pretending (the mic, the send-sats bolt).
private struct ComingButton: View {
    let systemImage: String
    let label: String
    let note: String

    var body: some View {
        Menu {
            Text(note)
        } label: {
            GlassSymbol(systemImage: systemImage, label: label, tint: Theme.secondaryText)
                .frame(width: Theme.touchTarget, height: Theme.touchTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityHint(note)
    }
}

/// Attach (+), a round glass button left of the capsule: Photos, the
/// Camera (where there is one) or Files, each into the composer's tray
/// through the model's send path (`addFiles`, then `sendDraft`).
private struct AttachButton: View {
    @Environment(AppModel.self) private var model
    let composer: ComposerID

    @State private var picking: Picker?
    @State private var photos: [PhotosPickerItem] = []

    private enum Picker: Identifiable {
        case photos, camera, files
        var id: Self { self }
    }

    var body: some View {
        Menu {
            Button("Photos", systemImage: "photo.on.rectangle") { picking = .photos }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Camera", systemImage: "camera") { picking = .camera }
            }
            Button("Files", systemImage: "folder") { picking = .files }
        } label: {
            GlassSymbol(systemImage: "plus", label: "Attach", tint: nil)
                .frame(width: Theme.touchTarget, height: Theme.touchTarget)
                .contentShape(Circle())
        }
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel("Attach")
        .photosPicker(isPresented: binding(.photos), selection: $photos, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { add(await PickedFiles.media(items)) }
        }
        .fileImporter(isPresented: binding(.files), allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            let urls = (try? result.get()) ?? []
            Task { add(await Task.detached { PickedFiles.copies(of: urls) }.value) }
        }
        .fullScreenCover(isPresented: binding(.camera)) {
            CameraPicker { shot in
                Task {
                    switch shot {
                    case .photo(let image): add(await Task.detached { PickedFiles.photo(image) }.value)
                    case .video(let url): add(await PickedFiles.cameraVideo(url))
                    }
                }
            }
            .ignoresSafeArea()
        }
    }

    private func binding(_ picker: Picker) -> Binding<Bool> {
        Binding { picking == picker } set: { if !$0, picking == picker { picking = nil } }
    }

    private func add(_ picked: (files: [URL], refused: [String])) {
        model.addFiles(picked.files, to: composer)
        if !picked.refused.isEmpty, let chat = composer.chat {
            // The kind only: the refusals name files.
            Diagnostics.note(errorKind: .refused)
            model.conversationNotices[chat] = PeelError.problem(picked.refused.joined(separator: " "), couldNot: String(localized: "attach"))
        }
    }
}

/// Files picked on the phone, written into Peel's own attachment folder
/// (`IncomingFiles`), which the model releases once they are sent. Photos
/// are drawn again as JPEG (a GIF is kept as it is), so what goes carries
/// no location or other metadata, and HEIC reaches every client. A video
/// from the library is never read into memory: it is received as a file and
/// handled as the camera's (`video(_:)`).
enum PickedFiles {
    static func media(_ items: [PhotosPickerItem]) async -> (files: [URL], refused: [String]) {
        var files: [URL] = [], refused: [String] = []
        for (index, item) in items.enumerated() {
            do {
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    do {
                        guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { continue }
                        let picked = await Task.detached { video(movie.url) }.value
                        files += picked.files
                        refused += picked.refused
                    } catch {
                        refused.append(String(localized: "The video: \(PeelError.readable(error))."))
                    }
                    continue
                }
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let isGIF = item.supportedContentTypes.contains { $0.conforms(to: .gif) }
                // Drawn again off the main thread: a camera photo is tens of megapixels.
                files.append(try await Task.detached { try write(data, isGIF: isGIF, index: index) }.value)
            } catch {
                refused.append(PeelError.readable(error))
            }
        }
        return (files, refused)
    }

    static func photo(_ image: UIImage) -> (files: [URL], refused: [String]) {
        do {
            guard let data = jpeg(image) else { throw PeelError(String(localized: "the photo could not be read")) }
            return ([try IncomingFiles.write(data, type: .jpeg)], [])
        } catch {
            return ([], [PeelError.readable(error)])
        }
    }

    /// A video the camera recorded. One that will be compressed to send goes
    /// to Photos untouched first, since Peel keeps only the compressed copy
    /// (a video from the library is already there). Then as `video(_:)`.
    static func cameraVideo(_ url: URL) async -> (files: [URL], refused: [String]) {
        if IncomingFiles.awaitsCompression(url) { await saveToPhotos(url) }
        return await Task.detached { video(url) }.value
    }

    /// Adds the video file to the photo library as it is. Without the
    /// person's yes it does nothing: the send goes on.
    private static func saveToPhotos(_ url: URL) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
        } catch {
            Diagnostics.note(errorKind: .refused)
        }
    }

    /// A video the camera recorded: copied into its own folder of Peel's,
    /// keeping its extension (.mov or .mp4) so it is sent as a video, then
    /// the camera's temporary file is deleted. One over the attachment
    /// limit is removed and refused (`IncomingFiles.accept`).
    static func video(_ url: URL) -> (files: [URL], refused: [String]) {
        defer { try? FileManager.default.removeItem(at: url) }
        var copy: URL?
        do {
            let folder = try IncomingFiles.newFolder()
            let ext = url.pathExtension.lowercased()
            let target = folder.appendingPathComponent("Video.\(["mov", "mp4"].contains(ext) ? ext : "mov")")
            copy = target
            try FileManager.default.copyItem(at: url, to: target)
            return ([try IncomingFiles.accept(target, in: folder)], [])
        } catch {
            if let copy { IncomingFiles.discard(copy) }
            return ([], [String(localized: "The video: \(PeelError.readable(error)).")])
        }
    }

    /// Copies of files picked in Files, each in its own folder of Peel's;
    /// one over the send limit, or not a plain file, is removed and
    /// refused (`IncomingFiles.accept`).
    static func copies(of urls: [URL]) -> (files: [URL], refused: [String]) {
        var files: [URL] = [], refused: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var copy: URL?
            do {
                let folder = try IncomingFiles.newFolder()
                let target = folder.appendingPathComponent(url.lastPathComponent)
                copy = target
                try FileManager.default.copyItem(at: url, to: target)
                // A plain file within the limit, or removed and refused.
                files.append(try IncomingFiles.accept(target, in: folder))
            } catch {
                // The copy, if any, and its folder.
                if let copy { IncomingFiles.discard(copy) }
                refused.append("\(url.lastPathComponent): \(PeelError.readable(error)).")
            }
        }
        return (files, refused)
    }

    private static func write(_ data: Data, isGIF: Bool, index: Int) throws -> URL {
        if isGIF { return try IncomingFiles.write(data, type: .gif, index: index) }
        guard let image = UIImage(data: data), let jpeg = jpeg(image) else {
            throw PeelError(String(localized: "a photo could not be read"))
        }
        return try IncomingFiles.write(jpeg, type: .jpeg, index: index)
    }

    /// Drawn upright into new pixels: only the picture goes, never its metadata.
    private static func jpeg(_ image: UIImage) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(at: .zero)
        }
        return upright.jpegData(compressionQuality: 0.85)
    }
}

/// A video picked from the library, received as a file in a temporary
/// location of ours (the system's copy goes away after the callback).
private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.lowercased()
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(["mov", "mp4"].contains(ext) ? ext : "mov")")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// What the camera made.
private enum CameraShot {
    case photo(UIImage)
    /// The recording, in the camera's temporary folder.
    case video(URL)
}

/// The system camera, as the Camera app has it (Photo and Video modes),
/// for a photo or video to attach.
private struct CameraPicker: UIViewControllerRepresentable {
    let take: (CameraShot) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        let wanted = [UTType.image.identifier, UTType.movie.identifier]
        let available = (UIImagePickerController.availableMediaTypes(for: .camera) ?? [UTType.image.identifier])
            .filter { wanted.contains($0) }
        picker.mediaTypes = available.isEmpty ? [UTType.image.identifier] : available
        picker.videoQuality = .typeHigh
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if info[.mediaType] as? String == UTType.movie.identifier {
                if let url = info[.mediaURL] as? URL { parent.take(.video(url)) }
            } else if let image = info[.originalImage] as? UIImage {
                parent.take(.photo(image))
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

/// "Replying to Name" and the start of what they said, over the text.
private struct ReplyingTo: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let cancel: () -> Void

    var body: some View {
        let sender = model.sender(of: message)
        HStack(spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(Text(message.fromMe ? "yourself" : sender.name).bold().foregroundColor(sender.hue.name))")
                Text(message.preview)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            .phoneFont(.secondary)
            .foregroundStyle(Theme.text)
            Spacer(minLength: 0)
            Button(action: cancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: Theme.touchTarget, height: Theme.touchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop replying")
        }
        .padding(.leading, 16)
    }
}

/// The files waiting to go, each with its remove button.
private struct FilesTray: View {
    @Environment(AppModel.self) private var model
    let files: [URL]
    let composer: ComposerID
    let remove: (URL) -> Void

    /// In the agent's DM, a file the model does not see itself is read on
    /// the Mac (`AttachmentReader`), which the phone cannot tell is running:
    /// said once under the tray.
    private var readOnTheMac: Bool {
        model.isAgentChat(composer) && files.contains { !model.modelMaySee($0, in: composer) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            tray
            if readOnTheMac {
                Text("The agent reads files on your Mac, so Peel needs to be open there.")
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
            }
        }
    }

    private var tray: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                ForEach(files, id: \.self) { file in
                    VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        if let job = model.compression(of: file) {
                            ProgressView(value: job.progress).progressViewStyle(.circular).controlSize(.small)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: "doc").accessibilityHidden(true)
                        }
                        Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if let job = model.compression(of: file) {
                            // Send may be tapped meanwhile: the upload starts when this is done.
                            Text("Compressing \(Int(job.progress * 100))%").foregroundStyle(Theme.secondaryText).lineLimit(1)
                        }
                        Button { remove(file) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.secondaryText)
                                .frame(width: 32, height: Theme.touchTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(file.lastPathComponent)")
                    }
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.text)
                    .frame(maxWidth: 200)
                    .padding(.leading, 10)
                    .background(Theme.quote, in: Capsule())
                    // The agent's DM only: a picture's switch for the model.
                    ModelSightToggle(file: file, composer: composer)
                        .padding(.leading, 10)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
        }
        .scrollIndicators(.hidden)
    }
}

/// Who an `@` can mention, above the composer: an opaque `menu` panel,
/// radius 14, a 44 pt row per person; tap to put them in.
private struct MentionList: View {
    @Environment(AppModel.self) private var model
    let members: [TribeMember]
    let choose: (TribeMember) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(members) { member in
                    Button { choose(member) } label: {
                        HStack(spacing: Theme.Space.md) {
                            Avatar(name: member.alias, url: member.photoURL, size: Theme.AvatarSize.md, hue: model.hue(of: member))
                            Text(member.alias)
                                .phoneFont(.row)
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                            Text("@\(member.alias)")
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.secondaryText)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .frame(minHeight: Theme.touchTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mention \(member.alias)")
                }
            }
            .padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: Theme.touchTarget * 4.5 + 8)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.menu, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.divider))
        .shadow(color: Theme.popoverShadow, radius: 16, y: 6)
    }
}

/// An alias to put in place of the `@word` being typed; a new `id` each time.
struct MentionInsertion: Equatable {
    let id: Int
    let alias: String
}

// MARK: - The text

/// The composer's text: a `UITextView` (a field cannot grow line by line
/// and keep its cursor), with the placeholder over it, reporting the
/// `@word` before the cursor (`MentionQuery`) and putting in a chosen
/// alias. Return is a new line; Send sends.
private struct ComposerTextField: View {
    @Binding var text: String
    let placeholder: String
    let focusRequest: Int
    @Binding var mention: String?
    let insertion: MentionInsertion?

    var body: some View {
        ComposerTextView(text: $text, focusRequest: focusRequest, mention: $mention, insertion: insertion)
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(placeholder)
                        .phoneFont(.row)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(placeholder)
    }
}

private struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    @Binding var mention: String?
    let insertion: MentionInsertion?

    /// About six lines, then it scrolls.
    static let maxLines: CGFloat = 6
    static let inset: CGFloat = 11

    static var font: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: PhoneFont.row.size))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = Self.font
        view.adjustsFontForContentSizeCategory = true
        view.textColor = UIColor(Theme.text)
        view.tintColor = UIColor(Theme.accent)
        view.textContainerInset = UIEdgeInsets(top: Self.inset, left: 0, bottom: Self.inset, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = true
        view.showsVerticalScrollIndicator = false
        // Messages carry code and addresses; leave what was typed alone.
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.text = text
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Asked for before it was here (opening the chat): the keyboard waits for a tap.
        context.coordinator.focusedRequest = focusRequest
        // A restored draft is taller than one line: measure it now, and again once it has a width.
        view.invalidateIntrinsicContentSize()
        DispatchQueue.main.async { view.invalidateIntrinsicContentSize() }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.markedTextRange == nil, view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
            context.coordinator.styleMentions(view)
            context.coordinator.findMention(view)
        }
        if let insertion, context.coordinator.insertedID != insertion.id {
            context.coordinator.insertedID = insertion.id
            context.coordinator.insert(insertion.alias, in: view)
        }
        if context.coordinator.focusedRequest != focusRequest {
            context.coordinator.focusedRequest = focusRequest
            DispatchQueue.main.async { view.becomeFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        // Measure at the proposed width, not whatever the view last laid out at.
        view.textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        view.layoutManager.ensureLayout(for: view.textContainer)
        let fitted = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let line = (view.font ?? Self.font).lineHeight
        let most = line * Self.maxLines + Self.inset * 2
        return CGSize(width: width, height: max(Theme.touchTarget, min(fitted, most)))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextView
        var focusedRequest: Int?
        var insertedID: Int?
        private var mentionRange: NSRange?

        init(_ parent: ComposerTextView) { self.parent = parent }

        func textViewDidChange(_ view: UITextView) {
            parent.text = view.text
            styleMentions(view)
            findMention(view)
            // Grows (or shrinks) a line as the text wraps.
            view.invalidateIntrinsicContentSize()
        }

        func textViewDidChangeSelection(_ view: UITextView) {
            findMention(view)
        }

        func findMention(_ view: UITextView) {
            let selection = view.selectedRange
            let found = MentionQuery.word(in: view.text, cursor: selection.location, selectionLength: selection.length)
            mentionRange = found?.range
            if parent.mention != found?.query {
                let query = found?.query
                Task { @MainActor in self.parent.mention = query }
            }
        }

        /// Replaces the `@word` with `@alias ` and leaves the cursor after it.
        func insert(_ alias: String, in view: UITextView) {
            guard let range = mentionRange,
                  let start = view.position(from: view.beginningOfDocument, offset: range.location),
                  let end = view.position(from: start, offset: range.length),
                  let textRange = view.textRange(from: start, to: end) else { return }
            view.replace(textRange, withText: "@\(alias) ")
        }

        /// Typed mentions in `link` blue, the rest in `text`; never while
        /// an input method is composing.
        func styleMentions(_ view: UITextView) {
            guard view.markedTextRange == nil else { return }
            let storage = view.textStorage
            let whole = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: UIColor(Theme.text), range: whole)
            // What the sent message will draw as a mention (`MessageMarkup`).
            let text = view.text ?? ""
            for span in MessageMarkup.spans(in: text) where span.kind == .mention {
                storage.addAttribute(.foregroundColor, value: UIColor(Theme.link), range: NSRange(span.range, in: text))
            }
            storage.endEditing()
        }
    }
}
