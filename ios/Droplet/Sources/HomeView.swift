import SwiftUI
import DropletKit

/// Your devices: each with its status, Send clipboard and Pause; this iPhone's name; Pair a device.
struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var renaming = false

    var body: some View {
        ZStack {
            Backdrop()
            VStack(alignment: .leading, spacing: 16) {
                Brand().padding(.horizontal, 22).padding(.top, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Your devices").font(Typeface.heading(34)).foregroundStyle(Palette.text)
                        ForEach(model.peers) { p in DeviceCard(peer: p) }
                        if !model.clips.isEmpty {
                            Text("Clipboard").font(Typeface.body(13, .semibold)).foregroundStyle(Palette.text2).padding(.top, 6)
                            ForEach(model.clips) { c in ClipCard(clip: c) }
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 12)
                }
                VStack(spacing: 14) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("This iPhone").font(Typeface.body(13)).foregroundStyle(Palette.text2)
                            Text(model.myName).font(Typeface.body(15, .bold)).foregroundStyle(Palette.text)
                        }
                        Spacer()
                        Button("Rename") { renaming = true }.buttonStyle(ChipButtonStyle(height: 38))
                    }
                    Toggle(isOn: Binding(get: { model.autoSave }, set: { on in Task { await model.setAutoSave(on) } })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Save photos and videos to Photos").font(Typeface.body(14, .semibold)).foregroundStyle(Palette.text)
                            Text("As they arrive. They stay in Files too.").font(Typeface.body(12)).foregroundStyle(Palette.text2)
                        }
                    }
                    .tint(Palette.primary)
                    Button {
                        model.path.append(.pair(nil))
                    } label: {
                        Label("Pair a device", systemImage: "plus")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 12)
            }
        }
        .navigationBarHidden(true)
        .sheet(isPresented: $renaming) {
            NameSheet(title: "Rename this iPhone", help: "Your devices show this name. Those connected now see it at once.",
                      initial: model.myName, placeholder: "iPhone") { text in
                try model.rename(to: text)
            }
        }
    }
}

struct DeviceCard: View {
    @EnvironmentObject var model: AppModel
    let peer: Peer
    @State private var sending = false

    var body: some View {
        let state = model.state(peer.fp)
        let on = state == .connected
        let fresh = model.clips.filter { $0.fp == peer.fp && $0.fresh }.count
        VStack(alignment: .leading, spacing: 14) {
            Button {
                model.path.append(.device(peer.fp))
            } label: {
                HStack(spacing: 12) {
                    PebbleIcon(symbol: "laptopcomputer.and.iphone", size: 48, off: !on)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(peer.shown).font(Typeface.body(18, .bold)).foregroundStyle(Palette.text)
                        StateLine(peer: peer)
                    }
                    Spacer(minLength: 4)
                    if peer.paused {
                        Badge(text: "Paused", warn: true)
                    } else if fresh > 0 {
                        Badge(text: "New clipboard")
                    } else if let n = model.waiting[peer.fp], n > 0 {
                        Badge(text: "\(n) to send")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if on {
                HStack(spacing: 8) {
                    if model.blocked(peer, "clipboard") == nil {
                        Button {
                            sending = true
                            Task { await model.sendClipboard(peer); sending = false }
                        } label: {
                            Label(sending ? "Sending…" : "Send clipboard", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(ChipButtonStyle(wide: true))
                        .disabled(sending)
                    }
                    Button {
                        model.setPaused(peer, !peer.paused)
                    } label: {
                        Label(peer.paused ? "Resume" : "Pause", systemImage: peer.paused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(ChipButtonStyle(tint: peer.paused ? Palette.chipText : Palette.warn))
                }
            }
        }
        .card()
    }
}

struct StateLine: View {
    @EnvironmentObject var model: AppModel
    let peer: Peer

    var body: some View {
        let state = model.state(peer.fp)
        let paused = peer.paused || (state == .connected && model.remotes[peer.fp]?.paused == true)
        HStack(spacing: 6) {
            if state == .connected || paused {
                StatusDot(color: paused ? Palette.warn : Palette.primary, breathing: !paused)
            }
            Text(model.stateText(peer))
                .font(Typeface.body(13, state == .connected ? .semibold : .regular))
                .foregroundStyle(paused ? Palette.pausedText : state == .connected ? Palette.purpleText : Palette.text2)
                .lineLimit(2)
        }
    }
}

struct Badge: View {
    let text: String
    var warn = false

    var body: some View {
        Text(text)
            .font(Typeface.body(12, .bold))
            .foregroundStyle(warn ? Palette.pausedText : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(warn ? Palette.pausedBg : Palette.primary))
    }
}

/// Clipboard text a device sent: Copy on a tap or dismiss.
struct ClipCard: View {
    @EnvironmentObject var model: AppModel
    let clip: Clip
    var compact = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("From \(clip.name)").font(Typeface.body(13, .bold)).foregroundStyle(Palette.text)
                if clip.fresh { Badge(text: "New") }
                Text(Format.time(clip.ts)).font(Typeface.body(12)).foregroundStyle(Palette.text2)
                Spacer()
                Button {
                    model.dismiss(clip)
                } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Palette.text2)
                        .frame(width: 44, height: 32)
                }
                .accessibilityLabel("Dismiss")
            }
            HStack(alignment: .center, spacing: 10) {
                Text(clip.text).font(Typeface.body(14)).foregroundStyle(Palette.text3).lineLimit(compact ? 2 : 4)
                Spacer(minLength: 4)
                Button(copied ? "Copied" : "Copy") {
                    model.copy(clip)
                    copied = true
                }
                .buttonStyle(PrimaryButtonStyle(height: 40, size: 14))
            }
        }
        .card(radius: 22, padding: 14)
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(clip.fresh ? Palette.primary.opacity(0.5) : .clear, lineWidth: 1.5))
    }
}

/// Rename this iPhone or give a device a nickname.
struct NameSheet: View {
    let title: String
    let help: String
    let initial: String
    let placeholder: String
    let save: (String) throws -> Void
    @State private var text = ""
    @State private var why: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(Typeface.heading(26)).foregroundStyle(Palette.text)
            Text(help).font(Typeface.body(14)).foregroundStyle(Palette.text2)
            TextField(placeholder, text: $text)
                .font(Typeface.body(16))
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(Capsule().fill(Palette.card))
                .overlay(Capsule().strokeBorder(Palette.border))
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(commit)
            if let why { Text(why).font(Typeface.body(13, .semibold)).foregroundStyle(Palette.warn) }
            Spacer()
            Button("Save", action: commit).buttonStyle(PrimaryButtonStyle())
            Button("Cancel") { dismiss() }.buttonStyle(ChipButtonStyle(height: 50, wide: true))
        }
        .padding(22)
        .background(Backdrop())
        .presentationDetents([.medium])
        .onAppear {
            text = initial
            focused = true
        }
    }

    private func commit() {
        do {
            try save(text)
            dismiss()
        } catch {
            why = error.localizedDescription
        }
    }
}
