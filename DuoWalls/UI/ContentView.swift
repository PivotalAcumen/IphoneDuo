import Photos
import SwiftUI

/// Native pixel sizes of the iPhone Duo's two displays.
enum DuoDisplay: String, CaseIterable, Identifiable {
    case inner, cover, current
    var id: String { rawValue }
    var label: String {
        switch self {
        case .inner: "Inner display · 2007 × 2853"
        case .cover: "Cover display · 1398 × 2034"
        case .current: "This screen"
        }
    }
    func pixelSize(current: CGSize) -> CGSize {
        switch self {
        case .inner: CGSize(width: 2007, height: 2853)
        case .cover: CGSize(width: 1398, height: 2034)
        case .current: current
        }
    }
}

@MainActor
final class ExportModel: ObservableObject {
    @Published var progress: Double?
    @Published var message: String?

    func export(config: WallpaperConfig, size: CGSize) {
        guard progress == nil else { return }
        progress = 0
        message = nil
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                progress = nil
                message = "Allow Photos access in Settings to save Live Photos."
                return
            }
            do {
                let exporter = LivePhotoExporter(config: config, pixelSize: size)
                try await Task.detached(priority: .userInitiated) {
                    try await exporter.export { p in
                        Task { @MainActor in self.progress = p }
                    }
                }.value
                message = "Saved to Photos. Set it in Settings › Wallpaper › Add New › Photos, then tap Live."
            } catch {
                message = error.localizedDescription
            }
            progress = nil
        }
    }
}

struct ContentView: View {
    @AppStorage("kind") private var kind: WallpaperKind = .drift
    @AppStorage("driftPalette") private var paletteIndex = 0
    @AppStorage("arabesquePreset") private var presetIndex = -1
    @AppStorage("parallax") private var parallax = true
    @State private var showPanel = false
    @StateObject private var exporter = ExportModel()
    @Environment(\.displayScale) private var displayScale

    private var config: WallpaperConfig {
        WallpaperConfig(kind: kind, paletteIndex: paletteIndex, presetIndex: presetIndex, parallax: parallax)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                WallpaperView(config: config)
                    .ignoresSafeArea()

                VStack(spacing: 12) {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.snappy) { showPanel.toggle() }
                        } label: {
                            Image(systemName: showPanel ? "xmark" : "slider.horizontal.3")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .foregroundStyle(.white)
                        .accessibilityLabel(showPanel ? "Hide controls" : "Show controls")
                    }
                    Spacer()
                    if let message = exporter.message {
                        Text(message)
                            .font(.footnote)
                            .padding(12)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                            .onTapGesture { exporter.message = nil }
                            .transition(.opacity)
                    }
                    if showPanel {
                        ControlPanel(kind: $kind, paletteIndex: $paletteIndex, presetIndex: $presetIndex,
                                     parallax: $parallax, exporting: exporter.progress != nil) { display in
                            let current = CGSize(width: geo.size.width * displayScale,
                                                 height: geo.size.height * displayScale)
                            exporter.export(config: config, size: display.pixelSize(current: current))
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding()

                if let p = exporter.progress {
                    VStack(spacing: 10) {
                        ProgressView(value: p)
                            .frame(width: 200)
                        Text("Rendering Live Photo…").font(.footnote)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
            }
        }
        #if DEBUG
        .task {
            // UI-test hook: `-exportOnLaunch inner|cover` renders a Live Photo immediately.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-exportOnLaunch"), i + 1 < args.count,
               let display = DuoDisplay(rawValue: args[i + 1]) {
                exporter.export(config: config, size: display.pixelSize(current: .zero))
            }
        }
        #endif
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }
}

struct ControlPanel: View {
    @Binding var kind: WallpaperKind
    @Binding var paletteIndex: Int
    @Binding var presetIndex: Int
    @Binding var parallax: Bool
    var exporting: Bool
    var onExport: (DuoDisplay) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Wallpaper", selection: $kind) {
                ForEach(WallpaperKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)

            if kind == .drift {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(DriftPalette.all) { pal in
                            PaletteSwatch(palette: pal, selected: pal.id == paletteIndex)
                                .onTapGesture { paletteIndex = pal.id }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Picker("Pattern", selection: $presetIndex) {
                    Text("Auto-cycle").tag(-1)
                    ForEach(ArabesquePreset.all) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.menu)
                .tint(.white)
            }

            Toggle("Tilt parallax", isOn: $parallax)

            HStack {
                Text("Touch to stir · tilt to shift")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    ForEach(DuoDisplay.allCases) { d in
                        Button(d.label) { onExport(d) }
                    }
                } label: {
                    Label("Live Photo", systemImage: "livephoto")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .disabled(exporting)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .foregroundStyle(.white)
    }
}

struct PaletteSwatch: View {
    let palette: DriftPalette
    let selected: Bool

    var body: some View {
        VStack(spacing: 6) {
            Circle()
                .fill(AngularGradient(colors: palette.colors.map {
                    Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z))
                }, center: .center))
                .frame(width: 40, height: 40)
                .overlay(Circle().stroke(.white, lineWidth: selected ? 2.5 : 0).padding(-4))
            Text(palette.name)
                .font(.caption2)
                .lineLimit(1)
        }
        .frame(width: 66)
        .accessibilityElement()
        .accessibilityLabel(palette.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
