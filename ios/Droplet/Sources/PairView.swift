import SwiftUI
import DropletKit

/// Pair a device: scan its QR code (or paste its pairing link), then Check the code.
struct PairView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var flow = PairingFlow()
    let link: String?
    @State private var pasted = ""
    @State private var cameraProblem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Backdrop()
            switch flow.phase {
            case .scanning, .failed:
                scan
            case .connecting(let name):
                CodeStep(flow: flow, name: name, code: nil, detail: "Connecting to \(name)…")
            case .code(let code, let name):
                CodeStep(flow: flow, name: name, code: code, detail: nil)
            case .waiting(let name):
                CodeStep(flow: flow, name: name, code: nil, detail: "Waiting for \(name) to accept…")
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    flow.cancel()
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                }
                .accessibilityLabel("Back")
            }
        }
        .onAppear { if let link { flow.start(link, model: model) } }
        .onDisappear { if flow.busy { flow.cancel() } }
    }

    private var scan: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Pair a device").font(Typeface.heading(32)).foregroundStyle(Palette.text)
                ZStack {
                    RadialGradient(colors: [Palette.cameraTop, Palette.cameraBottom], center: UnitPoint(x: 0.5, y: 0.4), startRadius: 0, endRadius: 260)
                    if cameraProblem == nil {
                        QRScanner(onCode: { flow.start($0, model: model) }, onError: { cameraProblem = $0 })
                    }
                    Ripples(color: Color(.sRGB, red: 77 / 255, green: 232 / 255, blue: 212 / 255).opacity(0.45))
                        .frame(width: 300, height: 300)
                        .allowsHitTesting(false)
                    RoundedRectangle(cornerRadius: 26)
                        .strokeBorder(Color(hex: 0xB9A4FF), lineWidth: 3)
                        .frame(width: 160, height: 160)
                        .shadow(color: Color(hex: 0xB9A4FF).opacity(0.35), radius: 15)
                        .offset(y: -15)
                    VStack {
                        Spacer()
                        Text(cameraProblem.map { "\($0) Paste the pairing link instead." } ?? "Point at the QR code on the other device")
                            .font(Typeface.body(13))
                            .foregroundStyle(Color(hex: 0xEDE5FF))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 18)
                    }
                }
                .frame(height: 330)
                .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))

                if let e = flow.error {
                    Text(e).font(Typeface.body(14, .semibold)).foregroundStyle(Palette.warn)
                }

                (Text("On the other device, open droplet and choose ") + Text("Pair an iPhone").bold() + Text(". A QR code appears."))
                    .font(Typeface.body(15))
                    .foregroundStyle(Palette.text3)

                Text("Or paste a pairing link").font(Typeface.body(13, .semibold)).foregroundStyle(Palette.text2)
                HStack(spacing: 8) {
                    TextField("https://droplet.noxeratech.com/app/#pair=…", text: $pasted)
                        .font(Typeface.body(14))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 16)
                        .frame(height: 46)
                        .background(Capsule().fill(Palette.card))
                        .overlay(Capsule().strokeBorder(Palette.border))
                        .submitLabel(.go)
                        .onSubmit { flow.start(pasted, model: model) }
                    Button("Go") { flow.start(pasted, model: model) }
                        .buttonStyle(PrimaryButtonStyle(height: 46, size: 14))
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 24)
        }
    }
}

/// Check the code: one pebble per digit, popping in one after another.
struct CodeStep: View {
    @ObservedObject var flow: PairingFlow
    let name: String
    let code: String?
    let detail: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        VStack(spacing: 16) {
            Text("Check the code")
                .font(Typeface.heading(32))
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 6) {
                PebbleIcon(symbol: "laptopcomputer.and.iphone", size: 64)
                Text(name).font(Typeface.body(19, .bold)).foregroundStyle(Palette.text).padding(.top, 6)
                Text("wants to pair with this iPhone").font(Typeface.body(13)).foregroundStyle(Palette.text2)
            }
            .padding(.top, 28)

            if let code {
                HStack(spacing: 12) {
                    ForEach(Array(code.enumerated()), id: \.offset) { i, d in
                        Text(String(d))
                            .font(Typeface.heading(38))
                            .foregroundStyle(Palette.chipText)
                            .frame(width: 64, height: 78)
                            .background(Pebble(top: 0.58).fill(Palette.card))
                            .shadow(color: Palette.border, radius: 0, y: 1)
                            .shadow(color: Color(.sRGB, red: 60 / 255, green: 40 / 255, blue: 140 / 255).opacity(0.1), radius: 10, y: 8)
                            .scaleEffect(shown || reduceMotion ? 1 : 0.6)
                            .opacity(shown || reduceMotion ? 1 : 0)
                            .animation(reduceMotion ? nil : .timingCurve(0.2, 0, 0, 1, duration: 0.5).delay(Double(i) * 0.08), value: shown)
                    }
                }
                .padding(.top, 22)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
                .onAppear { shown = true }
                Text("Pair only if the other device shows the same four digits.")
                    .font(Typeface.body(15))
                    .foregroundStyle(Palette.text3)
                    .multilineTextAlignment(.center)
            } else {
                Ripples(color: Palette.teal.opacity(0.45)).frame(width: 120, height: 120).padding(.top, 20)
                if let detail {
                    Text(detail).font(Typeface.body(15)).foregroundStyle(Palette.text3).multilineTextAlignment(.center)
                }
            }
            Spacer()
            if code != nil {
                Button {
                    flow.match()
                } label: {
                    Label("They match", systemImage: "checkmark")
                }
                .buttonStyle(PrimaryButtonStyle())
            }
            Button("Cancel") { flow.cancel() }
                .buttonStyle(ChipButtonStyle(height: 50, wide: true))
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 24)
    }
}
