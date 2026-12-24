import SwiftUI
import DropletKit

@main
struct DropletApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onAppear { model.setActive(true) }
                // not on .inactive (Control Centre, a call banner): only when it really leaves
                .onChange(of: phase) { p in
                    if p == .active { model.setActive(true) } else if p == .background { model.setActive(false) }
                }
                // the Share extension opens droplet://send once it has left a job
                .onOpenURL { url in if url.scheme == "droplet" { model.sendShared() } }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack(path: $model.path) {
            Group {
                if let e = model.startError {
                    Text(e).font(Typeface.body()).padding()
                } else if model.peers.isEmpty {
                    FirstRunView()
                } else {
                    HomeView()
                }
            }
            .navigationDestination(for: AppModel.Route.self) { r in
                switch r {
                case .pair(let link): PairView(link: link)
                case .device(let fp): DeviceView(fp: fp)
                }
            }
        }
        .tint(Palette.primary)
        .overlay(alignment: .bottom) { ToastView() }
    }
}

struct ToastView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let t = model.toast {
                Text(t)
                    .font(Typeface.body(14, .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Color(hex: 0x1D1832).opacity(0.94)))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 90)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { model.toast = nil }
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.05, 0.7, 0.1, 1, duration: 0.35), value: model.toast)
    }
}

/// The logo and "droplet" at the top of the main screens.
struct Brand: View {
    var body: some View {
        HStack(spacing: 10) {
            // branding/droplet.svg, drawn at 32 points
            Image(decorative: "Logo")
                .resizable()
                .frame(width: 32, height: 32)
            Text("droplet").font(Typeface.heading(24)).foregroundStyle(Palette.text)
            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("brand")
    }
}

/// First open, with nothing paired yet.
struct FirstRunView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 16) {
                Brand()
                Spacer()
                ZStack {
                    Circle().strokeBorder(Palette.teal.opacity(0.5), lineWidth: 1.5).frame(width: 110)
                    Circle().strokeBorder(Palette.teal.opacity(0.3), lineWidth: 1.5).frame(width: 190)
                    Circle().strokeBorder(Palette.teal.opacity(0.18), lineWidth: 1.5).frame(width: 280)
                    Ripples(color: Palette.teal.opacity(0.45), period: 3.6).frame(width: 280, height: 280)
                    PebbleIcon(symbol: "drop.fill", size: 76, fill: Palette.primary)
                        .overlay(Image(systemName: "drop.fill").font(.system(size: 32, weight: .bold)).foregroundStyle(.white))
                }
                .frame(width: 300, height: 300)
                VStack(spacing: 10) {
                    Text("Drop things between\nall your devices")
                        .font(Typeface.heading(30))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Palette.text)
                    Text("Photos, files, links and text, straight over your own Wi-Fi. No account, no cloud.")
                        .font(Typeface.body(15))
                        .foregroundStyle(Palette.text2)
                        .multilineTextAlignment(.center)
                }
                Spacer()
                Button {
                    model.path.append(.pair(nil))
                } label: {
                    Label("Pair your first device", systemImage: "plus")
                }
                .buttonStyle(PrimaryButtonStyle())
            }
            .padding(22)
        }
        .navigationBarHidden(true)
    }
}
