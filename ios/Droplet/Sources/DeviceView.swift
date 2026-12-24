import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import DropletKit

/// One device: messages and links, files both ways, the clipboard and its menu.
struct DeviceView: View {
    @EnvironmentObject var model: AppModel
    let fp: String
    @State private var draft = ""
    @State private var menu = false
    @State private var naming = false
    @State private var confirmUnpair = false
    @State private var linkForm = false
    @State private var linkText = ""
    @State private var linkWhy: String?
    @State private var photosOpen = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var filesOpen = false
    @State private var sendingClip = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let peer = model.peer(fp) {
            content(peer)
        } else {
            Backdrop().onAppear { dismiss() }
        }
    }

    private func content(_ peer: Peer) -> some View {
        let chatWhy = model.blocked(peer, "chat")
        let fileWhy = model.blocked(peer, "files")
        let clipWhy = model.blocked(peer, "clipboard")
        return ZStack {
            Backdrop()
            VStack(spacing: 10) {
                header(peer)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            let received = model.received(fp)
                            if !received.isEmpty {
                                Text("Just dropped in").font(Typeface.body(13, .semibold)).foregroundStyle(Palette.text2)
                                ForEach(received) { f in ReceivedRow(file: f) }
                            }
                            let list = model.messages(fp)
                            if !list.isEmpty {
                                Text("Messages").font(Typeface.body(13)).foregroundStyle(Palette.text2)
                                    .frame(maxWidth: .infinity).padding(.top, 6)
                            }
                            ForEach(list) { m in Bubble(message: m) }
                            ForEach(model.transfers[fp] ?? []) { t in TransferRow(fp: fp, transfer: t) }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .padding(.horizontal, 22)
                    }
                    .onChange(of: model.revision) { _ in proxy.scrollTo("end", anchor: .bottom) }
                    .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                }
                VStack(spacing: 8) {
                    if let why = model.blocked(peer, nil) ?? [clipWhy, chatWhy, fileWhy].compactMap({ $0 }).first {
                        HStack {
                            Text(peer.paused ? "\(why) Nothing goes to it or comes from it until you resume." : why)
                                .font(Typeface.body(13, .semibold))
                                .foregroundStyle(Palette.pausedText)
                            Spacer()
                            if peer.paused {
                                Button("Resume") { model.setPaused(peer, false) }.buttonStyle(ChipButtonStyle(height: 36))
                            }
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 18).fill(Palette.pausedBg))
                    }
                    if let c = model.clips.first(where: { $0.fp == fp }) { ClipCard(clip: c, compact: true) }
                    HStack(spacing: 8) {
                        Button {
                            linkWhy = nil
                            linkForm = true
                        } label: { Label("Send a link", systemImage: "link") }
                            .buttonStyle(ChipButtonStyle(wide: true))
                            .disabled(chatWhy != nil)
                        Button {
                            sendingClip = true
                            Task { await model.sendClipboard(peer); sendingClip = false }
                        } label: { Label(sendingClip ? "Sending…" : "Send clipboard", systemImage: "doc.on.clipboard") }
                            .buttonStyle(ChipButtonStyle(wide: true))
                            .disabled(clipWhy != nil || sendingClip || model.state(fp) != .connected)
                    }
                    HStack(spacing: 8) {
                        Menu {
                            Button { photosOpen = true } label: { Label("Photos and videos", systemImage: "photo.on.rectangle") }
                            Button { filesOpen = true } label: { Label("Files", systemImage: "folder") }
                        } label: {
                            ZStack {
                                Pebble().fill(Palette.pebble)
                                Image(systemName: "plus").font(.system(size: 20, weight: .bold)).foregroundStyle(Palette.pebbleIcon)
                            }
                            .frame(width: 48, height: 48)
                        }
                        .disabled(fileWhy != nil)
                        .accessibilityLabel("Send files")
                        TextField(chatWhy == nil ? "Message" : "Paused", text: $draft, axis: .vertical)
                            .font(Typeface.body(15))
                            .lineLimit(1...4)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 13)
                            .background(RoundedRectangle(cornerRadius: 24).fill(Palette.card))
                            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(Palette.border))
                            .disabled(chatWhy != nil)
                        Button("Drop") {
                            let text = draft
                            draft = ""
                            Task { await model.sendText(peer, text) }
                        }
                        .buttonStyle(PrimaryButtonStyle(height: 48, size: 15))
                        .disabled(chatWhy != nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 10)
            }
        }
        .navigationBarHidden(true)
        .onAppear {
            model.markClipsSeen(fp)
            model.connect(peer)
        }
        .confirmationDialog(peer.shown, isPresented: $menu, titleVisibility: .visible) {
            Button("Nickname") { naming = true }
            Button(peer.paused ? "Resume sharing with \(peer.shown)" : "Pause sharing with \(peer.shown)") {
                model.setPaused(peer, !peer.paused)
            }
            Button("Unpair \(peer.shown)", role: .destructive) { confirmUnpair = true }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Unpair \(peer.shown)?", isPresented: $confirmUnpair) {
            Button("Unpair", role: .destructive) { model.unpair(peer) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can pair again any time with its QR code.")
        }
        .sheet(isPresented: $naming) {
            NameSheet(title: "What do you call \(peer.name)?",
                      help: "Shown here instead of “\(peer.name)”. Only on this iPhone: it's never sent. Leave it empty for its own name.",
                      initial: peer.nickname ?? "", placeholder: peer.name) { text in
                try model.setNickname(peer, text)
            }
        }
        .sheet(isPresented: $linkForm) { linkSheet(peer) }
        .photosPicker(isPresented: $photosOpen, selection: $photoItems, maxSelectionCount: 20, matching: nil, preferredItemEncoding: .current)
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { await sendPhotos(items, to: peer) }
        }
        .fileImporter(isPresented: $filesOpen, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let files = urls.map { url -> (url: URL, name: String, mime: String, cleanup: () -> Void) in
                let scoped = url.startAccessingSecurityScopedResource()
                return (url, url.lastPathComponent, Self.mime(url), { if scoped { url.stopAccessingSecurityScopedResource() } })
            }
            model.sendFiles(peer, files)
        }
    }

    private func header(_ peer: Peer) -> some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                    .frame(width: 36, height: 44)
            }
            .accessibilityLabel("Back")
            PebbleIcon(symbol: "laptopcomputer.and.iphone", size: 40, off: model.state(fp) != .connected)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.shown).font(Typeface.body(17, .bold)).foregroundStyle(Palette.text)
                if peer.nickname != nil {
                    Text("its own name: \(peer.name)").font(Typeface.body(12)).foregroundStyle(Palette.text2)
                }
                StateLine(peer: peer)
            }
            Spacer()
            Button { menu = true } label: {
                Image(systemName: "ellipsis").font(.system(size: 20, weight: .bold)).foregroundStyle(Palette.icon)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 22)
        .padding(.top, 6)
    }

    private func linkSheet(_ peer: Peer) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send a link").font(Typeface.heading(26)).foregroundStyle(Palette.text)
            Text("It opens on \(peer.shown) if it's yours. Otherwise it waits there with an Open button.")
                .font(Typeface.body(14)).foregroundStyle(Palette.text2)
            HStack(spacing: 8) {
                TextField("https://", text: $linkText)
                    .font(Typeface.body(15))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 16)
                    .frame(height: 48)
                    .background(Capsule().fill(Palette.card))
                    .overlay(Capsule().strokeBorder(Palette.border))
                Button("Paste") { linkText = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? linkText }
                    .buttonStyle(ChipButtonStyle(height: 48))
            }
            if let linkWhy { Text(linkWhy).font(Typeface.body(13, .semibold)).foregroundStyle(Palette.warn) }
            Spacer()
            Button("Send") {
                let text = linkText
                Task {
                    if let why = await model.sendLink(peer, text) { linkWhy = why } else {
                        linkText = ""
                        linkForm = false
                    }
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            Button("Cancel") { linkForm = false }.buttonStyle(ChipButtonStyle(height: 50, wide: true))
        }
        .padding(22)
        .background(Backdrop())
        .presentationDetents([.medium])
    }

    /// Photos as they are (the original file, HEIC or not): copied out of the library into a
    /// temporary file, sent, then deleted.
    private func sendPhotos(_ items: [PhotosPickerItem], to peer: Peer) async {
        var files: [(url: URL, name: String, mime: String, cleanup: () -> Void)] = []
        for item in items {
            do {
                guard let picked = try await item.loadTransferable(type: PickedFile.self) else { continue }
                files.append((picked.url, picked.url.lastPathComponent, Self.mime(picked.url), {
                    try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent())
                }))
            } catch {
                model.showToast("Couldn't read one of them: \(error.localizedDescription)")
            }
        }
        model.sendFiles(peer, files)
    }

    static func mime(_ url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}

/// A photo or video from the library, as its original file.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try copy($0.file) }
        FileRepresentation(importedContentType: .image) { try copy($0.file) }
        FileRepresentation(importedContentType: .item) { try copy($0.file) }
    }

    static func copy(_ from: URL) throws -> PickedFile {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let to = dir.appendingPathComponent(from.lastPathComponent)
        try FileManager.default.copyItem(at: from, to: to)
        return PickedFile(url: to)
    }
}

struct Bubble: View {
    let message: ChatMessage

    var body: some View {
        let out = message.dir == "out"
        let failed = message.state == "failed"
        let url = Check.webUrl(message.body)
        let isLink = url != nil && message.body.trimmingCharacters(in: .whitespaces) == url
        VStack(alignment: out ? .trailing : .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 8) {
                Text(message.body)
                    .font(Typeface.body(15))
                    .foregroundStyle(out ? .white : Palette.text)
                    .textSelection(.enabled)
                if isLink, let url, let u = URL(string: url) {
                    Link(destination: u) {
                        Text("Open").font(Typeface.body(13, .bold))
                            .foregroundStyle(out ? Palette.sent : .white)
                            .padding(.horizontal, 14).frame(height: 32)
                            .background(Capsule().fill(out ? Color.white : Palette.primary))
                    }
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
            .background(
                UnevenRounded(out: out)
                    .fill(out ? (failed ? Palette.sent.opacity(0.5) : Palette.sent) : Palette.card)
            )
            .shadow(color: out ? .clear : Palette.border, radius: 0, y: 1)
            Text(failed ? "Not sent: \(message.error ?? "not connected")" : out ? "\(Format.time(message.ts)) · Dropped in ✓" : Format.time(message.ts))
                .font(Typeface.body(12))
                .foregroundStyle(failed ? Palette.warn : Palette.text2)
        }
        .frame(maxWidth: .infinity, alignment: out ? .trailing : .leading)
        .padding(out ? .leading : .trailing, 60)
    }
}

/// 22 on every corner but the one next to the sender: 8.
struct UnevenRounded: Shape {
    let out: Bool

    func path(in r: CGRect) -> Path {
        let big: CGFloat = 22, small: CGFloat = 8
        let tl = big, tr = big, br = out ? small : big, bl = out ? big : small
        var p = Path()
        p.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        p.addArc(center: CGPoint(x: r.maxX - tr, y: r.minY + tr), radius: tr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        p.addArc(center: CGPoint(x: r.maxX - br, y: r.maxY - br), radius: br, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX + bl, y: r.maxY))
        p.addArc(center: CGPoint(x: r.minX + bl, y: r.maxY - bl), radius: bl, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        p.addArc(center: CGPoint(x: r.minX + tl, y: r.minY + tl), radius: tl, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

/// A received file: Save (to Photos for a photo or video; else to Files) or Share.
struct ReceivedRow: View {
    @EnvironmentObject var model: AppModel
    let file: ReceivedFile
    @State private var exporting = false

    var body: some View {
        let url = model.store.url(of: file)
        HStack(spacing: 12) {
            PebbleIcon(symbol: "doc", size: 44, fill: Palette.filePebble)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(Typeface.body(14, .bold)).foregroundStyle(Palette.text).lineLimit(1)
                Text("\(Format.size(file.size)) · \(Format.time(file.ts))").font(Typeface.body(13)).foregroundStyle(Palette.text2)
            }
            Spacer(minLength: 4)
            if PhotoSaver.kind(name: file.name, mime: file.mime) != nil {
                Menu {
                    Button { Task { await model.saveToPhotos(file) } } label: { Label("Save to Photos", systemImage: "photo.on.rectangle") }
                    Button { exporting = true } label: { Label("Save to Files", systemImage: "folder") }
                } label: {
                    Text("Save")
                        .font(Typeface.body(13, .bold))
                        .foregroundStyle(Palette.chipText)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .background(Capsule().fill(Palette.card))
                        .overlay(Capsule().strokeBorder(Palette.border, lineWidth: 1))
                }
            } else {
                Button("Save") { exporting = true }.buttonStyle(ChipButtonStyle(height: 36))
            }
            ShareLink(item: url) {
                Image(systemName: "square.and.arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(Palette.icon)
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("Share")
        }
        .card(radius: 22, padding: 12)
        .contextMenu {
            Button(role: .destructive) { model.deleteReceived(file) } label: { Label("Delete from droplet", systemImage: "trash") }
        }
        .sheet(isPresented: $exporting) { ExportPicker(url: url) }
    }
}

/// The Files app's "Save to" sheet, for a copy of the file.
struct ExportPicker: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

/// One file on its way: the pebble fills with water to the real percentage, with speed,
/// time left and Cancel while it goes.
struct TransferRow: View {
    @EnvironmentObject var model: AppModel
    let fp: String
    let transfer: Transfer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let t = transfer
        let level = t.ended != nil ? (t.succeeded ? 1 : 0) : (t.total > 0 ? Double(t.done) / Double(t.total) : 0)
        HStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                Pebble().fill(Palette.filePebble)
                Rectangle().fill(Palette.primary.opacity(0.35))
                    .frame(height: 44 * level)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: level)
                Image(systemName: "doc").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.pebbleIcon)
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 44, height: 44)
            .clipShape(Pebble())
            VStack(alignment: .leading, spacing: 4) {
                Text("\(t.incoming ? "↓" : "↑") \(t.name)").font(Typeface.body(14, .bold)).foregroundStyle(Palette.text).lineLimit(1)
                Text(line(t)).font(Typeface.body(13)).foregroundStyle(t.ended != nil && !t.succeeded ? Palette.warn : Palette.text2)
                if t.ended == nil {
                    ProgressView(value: Double(t.done), total: Double(max(t.total, 1))).tint(Palette.primary)
                }
            }
            Spacer(minLength: 4)
            if t.ended == nil, t.fileId != nil, t.done < t.total || t.total == 0 {
                Button("Cancel") { model.cancel(fp, t) }.buttonStyle(ChipButtonStyle(tint: Palette.warn, height: 36))
            } else if t.ended != nil {
                Button { model.clearEnded(fp) } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.text2).frame(width: 36, height: 36)
                }
                .accessibilityLabel("Clear")
            }
        }
        .card(radius: 22, padding: 12)
    }

    private func line(_ t: Transfer) -> String {
        if let e = t.ended { return e }
        let pct = t.total > 0 ? Int(Double(t.done) * 100 / Double(t.total)) : 0
        var bits = ["\(pct)% of \(Format.size(t.total))"]
        if t.rate > 0, t.done < t.total {
            bits.append("\(Format.size(Int64(t.rate)))/s")
            bits.append(Format.eta(Double(t.total - t.done) / t.rate))
        }
        return bits.joined(separator: " · ")
    }
}
