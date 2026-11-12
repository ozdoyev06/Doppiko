import AppKit
import SwiftUI

@main
@MainActor
enum KomekEntry {
    static func main() {
        if KomekLifecycle.handleCommandLine() { return }
        KomekHeadApp.main()
    }
}

struct KomekHeadApp: App {
    @StateObject private var engine = HeadEngine()

    var body: some Scene {
        Window("Komek.AI — Head Control", id: "head-control") {
            HeadControlView(engine: engine)
                .frame(minWidth: 600, minHeight: 640)
                .onOpenURL { url in
                    // Opening the add-on never enables its camera or cursor.
                    if url.scheme == "komek-head" { NSApp.activate(ignoringOtherApps: true) }
                }
        }
        .defaultSize(width: 760, height: 860)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        MenuBarExtra("Komek.AI", systemImage: "face.dashed") { KomekMenu(engine: engine) }
    }
}

private struct KomekMenu: View {
    @ObservedObject var engine: HeadEngine
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(engine.isRunning ? (engine.isPaused ? "Пауза" : engine.calibrated ? "Управление активно" : "Калибровка") : "Выключено")
        Button(engine.isStarting ? "Отменить запуск" : engine.isRunning ? "Остановить управление" : "Запустить управление") {
            if engine.isRunning || engine.isStarting { engine.stop() } else { engine.start() }
        }
        Button(engine.isPaused ? "Продолжить — ⌃⇧K" : "Пауза — ⌃⇧K") { engine.togglePause() }
            .disabled(!engine.isRunning)
        Button("Калибровать") { engine.recalibrate() }.disabled(!engine.isRunning || engine.isPaused)
        Divider()
        Button("Открыть окно") {
            openWindow(id: "head-control")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Выход") { engine.stop(); NSApp.terminate(nil) }
    }
}

struct HeadControlView: View {
    @ObservedObject var engine: HeadEngine
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var advanced = false
    private let secondary = Color(white: 0.58)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                preview
                controls
                sensitivity
                advancedSettings
                permissions
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "lock").font(.system(size: 12))
                    Text("Видео и точки лица обрабатываются на этом Mac. Запись и отправка в интернет не выполняются.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12)).foregroundStyle(secondary)
            }
            .padding(.horizontal, 28).padding(.top, 34).padding(.bottom, 28)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(white: 0.035))
        .foregroundStyle(Color(white: 0.94))
        .font(.system(size: 13))
        .tint(.white)
        .preferredColorScheme(.dark)
        .onAppear {
            if KomekDiagnostics.launchIfRequested() { return }
            if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > index + 1 {
                KomekSnapshot.capture(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            } else { engine.refreshPermissions() }
        }
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "face.dashed")
                .font(.system(size: 27, weight: .regular))
                .frame(width: 52, height: 52)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text("Komek.AI").font(.system(size: 25, weight: .medium)).tracking(-0.8)
                Text("Управление головой").foregroundStyle(secondary)
            }
            Spacer()
            Text("На вашем Mac").font(.system(size: 12)).foregroundStyle(secondary)
        }
    }

    private var preview: some View {
        ZStack {
            CameraPreviewView(model: engine.preview)
            if !engine.isRunning {
                VStack(spacing: 11) {
                    Image(systemName: "camera").font(.system(size: 28, weight: .light)).foregroundStyle(Color(white: 0.42))
                    Text(engine.isStarting ? "Подключаем камеру" : "Камера выключена")
                        .font(.system(size: 15, weight: .medium))
                    Text("Нажмите «Начать», чтобы увидеть себя и точки лица.")
                        .font(.system(size: 12)).foregroundStyle(secondary)
                }
                .padding(24)
            }
            if engine.isRunning {
                VStack {
                    HStack(spacing: 7) {
                        Image(systemName: "camera.fill").font(.system(size: 10))
                        Text("Камера включена").font(.system(size: 11, weight: .medium))
                        Spacer()
                        Text(engine.faceVisible ? "Лицо найдено" : "Ищем лицо")
                            .font(.system(size: 11))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(.black.opacity(0.5), in: Capsule())
                    Spacer()
                }
                .padding(16)
                .allowsHitTesting(false)
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 8) {
                Button {
                    if engine.isRunning || engine.isStarting { engine.stop() } else { engine.start() }
                } label: {
                    Label(engine.isStarting ? "Отменить" : engine.isRunning ? "Остановить" : "Начать",
                          systemImage: engine.isRunning || engine.isStarting ? "stop.fill" : "cursorarrow.motionlines")
                }
                .buttonStyle(KomekButtonStyle(primary: true))
                Button { engine.togglePause() } label: {
                    Label(engine.isPaused ? "Продолжить" : "Пауза", systemImage: engine.isPaused ? "play.fill" : "pause.fill")
                }
                .disabled(!engine.isRunning).buttonStyle(KomekButtonStyle())
                Button { engine.recalibrate() } label: { Label("Калибровать", systemImage: "scope") }
                    .disabled(!engine.isRunning || engine.isPaused).buttonStyle(KomekButtonStyle())
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(engine.status)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Состояние управления: \(engine.status)")
                if engine.isRunning && !engine.calibrated && !engine.isPaused {
                    ProgressView(value: engine.progress).tint(Color(white: 0.82)).controlSize(.small)
                }
                Text(engine.isRunning ? "⌃ ⇧ K — мгновенная пауза в любом приложении" : "Смотрите прямо 2 секунды для калибровки. Затем плавно двигайте головой.")
                    .font(.system(size: 12)).foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var sensitivity: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Чувствительность").font(.system(size: 13, weight: .medium))
                Spacer()
                Text(String(format: "%.1f×", engine.sensitivity)).monospacedDigit().foregroundStyle(secondary)
            }
            Slider(value: $engine.sensitivity, in: 0.3...2.5, step: 0.1)
                .accessibilityLabel("Чувствительность движения курсора")
        }
    }

    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            Button {
                withAnimation(reducedMotion ? nil : .easeInOut(duration: 0.22)) { advanced.toggle() }
            } label: {
                HStack {
                    Text("Дополнительные настройки").font(.system(size: 13, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
                        .rotationEffect(.degrees(advanced ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(secondary)
            .accessibilityValue(advanced ? "Развёрнуто" : "Свёрнуто")
            if advanced {
                VStack(alignment: .leading, spacing: 18) {
                    settingSlider("Плавность", value: $engine.smoothing, range: 0...1, step: 0.05,
                                  valueText: String(format: "%.0f%%", engine.smoothing * 100))
                    Text("Больше плавности — меньше дрожания; меньше — быстрее отклик.")
                        .font(.system(size: 12)).foregroundStyle(secondary).padding(.top, -10)
                    settingSlider("Мёртвая зона", value: $engine.deadZone, range: 0.015...0.10, step: 0.005,
                                  valueText: String(format: "%.3f", engine.deadZone))
                    Toggle("Инверсия по горизонтали", isOn: $engine.invertX)
                    Toggle("Инверсия по вертикали", isOn: $engine.invertY)
                    Toggle("Клик при удержании курсора 1,7 с", isOn: $engine.dwellEnabled)
                    Text("Клик удержанием выключен по умолчанию. При потере лица курсор останавливается; для продолжения нужна новая калибровка.")
                        .font(.system(size: 12)).foregroundStyle(secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.switch).controlSize(.small)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Разрешения macOS").font(.system(size: 12, weight: .medium)).foregroundStyle(secondary)
                Spacer()
                Button { engine.refreshPermissions() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 11)) }
                    .buttonStyle(.plain).foregroundStyle(secondary)
                    .accessibilityLabel("Проверить разрешения")
            }
            permissionRow("Камера", symbol: "camera", granted: engine.permissionCamera, action: engine.openCameraSettings)
            permissionRow("Универсальный доступ", symbol: "cursorarrow.motionlines", granted: engine.permissionAccessibility, action: engine.openAccessibilitySettings)
            if !engine.permissionCamera || !engine.permissionAccessibility {
                Text("Если доступ уже включён, перезапустите Komek.AI. В настройках должна быть текущая копия приложения.")
                    .font(.system(size: 12)).foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    Button("Перезапустить") { engine.restartApplication() }
                        .buttonStyle(KomekButtonStyle(compact: true))
                    Button("Показать текущую копию") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }.buttonStyle(.plain).foregroundStyle(secondary)
                }
            }
        }
    }

    private func settingSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, valueText: String) -> some View {
        VStack(spacing: 8) {
            HStack { Text(title); Spacer(); Text(valueText).monospacedDigit().foregroundStyle(secondary) }
            Slider(value: value, in: range, step: step).accessibilityLabel(title)
        }
    }

    private func permissionRow(_ name: String, symbol: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).frame(width: 18).foregroundStyle(secondary)
            Text(name)
            Spacer()
            if granted {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .medium)).foregroundStyle(secondary)
                    .accessibilityLabel("Разрешено")
            } else {
                Button("Разрешить", action: action).buttonStyle(KomekButtonStyle(compact: true))
            }
        }
    }
}

private struct KomekButtonStyle: ButtonStyle {
    var primary = false
    var compact = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 13, weight: .medium))
            .foregroundStyle(primary ? Color.black : Color(white: 0.89))
            .padding(.horizontal, compact ? 11 : 15).padding(.vertical, compact ? 6 : 10)
            .background(primary ? Color(white: 0.95) : Color.white.opacity(configuration.isPressed ? 0.13 : hovered ? 0.09 : 0.055), in: Capsule())
            .opacity(isEnabled ? 1 : 0.32)
            .scaleEffect(reducedMotion || !configuration.isPressed ? 1 : 0.975)
            .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

/// Native view rendering only; it never reads the screen or starts head control.
@MainActor
private enum KomekSnapshot {
    private static var started = false

    static func capture(to directory: URL) {
        guard !started else { return }
        started = true
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await Task.sleep(for: .milliseconds(400))
                guard let window = NSApp.windows.first(where: { $0.title.hasPrefix("Komek.AI") && $0.contentView != nil }) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                for (name, size) in [("komek", NSSize(width: 760, height: 1060)),
                                     ("komek-compact", NSSize(width: 600, height: 600))] {
                    window.setContentSize(size)
                    try await Task.sleep(for: .milliseconds(200))
                    guard let view = window.contentView else { throw CocoaError(.fileReadUnknown) }
                    view.layoutSubtreeIfNeeded()
                    view.displayIfNeeded()
                    guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    view.cacheDisplay(in: view.bounds, to: image)
                    guard let data = image.representation(using: .png, properties: [:]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    try data.write(to: directory.appendingPathComponent(name + ".png"))
                }
                try "Native Komek snapshots completed. No camera, cursor events, permissions or global hotkeys were started.\n"
                    .write(to: directory.appendingPathComponent("render-result.txt"), atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            } catch {
                FileHandle.standardError.write(Data("Komek snapshot failed: \(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
    }
}
