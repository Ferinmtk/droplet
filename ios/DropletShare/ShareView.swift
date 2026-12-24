import SwiftUI

/// The sheet: what's being sent, your devices to tick and Send.
struct ShareView: View {
    @EnvironmentObject var model: ShareModel

    var body: some View {
        NavigationStack {
            ZStack {
                Backdrop()
                content.padding(20)
            }
            .navigationTitle("Send with droplet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .done = model.phase {
                        EmptyView()
                    } else {
                        Button("Cancel") { model.cancel() }
                    }
                }
            }
        }
        .tint(Palette.primary)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .preparing:
            VStack(spacing: 14) {
                ProgressView()
                Text("Getting it ready…").font(Typeface.body(15)).foregroundStyle(Palette.text2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let why):
            message(why, symbol: "exclamationmark.triangle", button: "Close") { model.cancel() }
        case .done(let what):
            message(what, symbol: "checkmark", button: "Done") { model.finish() }
        case .ready:
            VStack(alignment: .leading, spacing: 16) {
                Text(model.summary).font(Typeface.body(15, .semibold)).foregroundStyle(Palette.text)
                if model.skipped > 0 {
                    Text(model.skipped == 1 ? "One item can't be sent and is left out." : "\(model.skipped) items can't be sent and are left out.")
                        .font(Typeface.body(13)).foregroundStyle(Palette.warn)
                }
                Text("To").font(Typeface.body(13, .semibold)).foregroundStyle(Palette.text2)
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(model.peers) { p in row(p) }
                    }
                }
                Text("droplet opens to send it. It goes when the device is on the same Wi-Fi with droplet open.")
                    .font(Typeface.body(12)).foregroundStyle(Palette.text2)
                Button {
                    model.send()
                } label: {
                    Label(model.chosen.count > 1 ? "Send to \(model.chosen.count) devices" : "Send", systemImage: "paperplane.fill")
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.chosen.isEmpty)
            }
        }
    }

    private func row(_ p: SharedPeer) -> some View {
        let on = model.chosen.contains(p.fp)
        return Button {
            model.toggle(p)
        } label: {
            HStack(spacing: 12) {
                PebbleIcon(symbol: "laptopcomputer.and.iphone", size: 42, off: p.paused)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).font(Typeface.body(16, .bold)).foregroundStyle(Palette.text)
                    if p.paused {
                        Text("Paused: resume it in droplet to send").font(Typeface.body(12)).foregroundStyle(Palette.text2)
                    }
                }
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 24))
                    .foregroundStyle(on ? Palette.primary : Palette.border)
            }
            .card(radius: 22, padding: 12)
        }
        .buttonStyle(.plain)
        .disabled(p.paused)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func message(_ text: String, symbol: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 18) {
            Spacer()
            PebbleIcon(symbol: symbol, size: 64)
            Text(text).font(Typeface.body(16, .semibold)).foregroundStyle(Palette.text).multilineTextAlignment(.center)
            Spacer()
            Button(button, action: action).buttonStyle(PrimaryButtonStyle())
        }
    }
}
