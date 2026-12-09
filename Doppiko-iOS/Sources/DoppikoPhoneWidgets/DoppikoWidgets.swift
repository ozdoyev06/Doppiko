import ActivityKit
import SwiftUI
import WidgetKit

private let accent = Color(red: 163 / 255, green: 178 / 255, blue: 1)
private let canvas = Color(red: 11 / 255, green: 12 / 255, blue: 15 / 255)

private struct CursorMark: View {
    let size: CGFloat
    var done = false
    var body: some View {
        Image("GlassFold").resizable().scaledToFit()
            .frame(width: size, height: size)
            .scaleEffect(done ? 0.86 : 1)
            .opacity(done ? 0.7 : 1)
            .animation(.spring(response: 0.32, dampingFraction: 0.74), value: done)
            .accessibilityHidden(true)
    }
}

private func label(_ english: String, _ russian: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("ru") == true ? russian : english
}

private enum Destination: String, CaseIterable, Identifiable {
    case chat, mac, settings

    var id: String { rawValue }
    var url: URL { URL(string: "doppiko-companion://" + rawValue)! }
    var title: String {
        switch self {
        case .chat: label("Chat", "Чат")
        case .mac: "Mac"
        case .settings: label("Settings", "Настройки")
        }
    }
    var icon: String {
        switch self {
        case .chat: "text.bubble"
        case .mac: "display"
        case .settings: "slider.horizontal.3"
        }
    }
}

private struct ShortcutEntry: TimelineEntry { let date: Date }

private struct ShortcutsTimeline: TimelineProvider {
    func placeholder(in context: Context) -> ShortcutEntry { ShortcutEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (ShortcutEntry) -> Void) { completion(placeholder(in: context)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ShortcutEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

private struct ShortcutFace: View {
    let destination: Destination
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Image(systemName: destination.icon).font(.title3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background { AccessoryWidgetBackground() }
                    .accessibilityLabel(destination.title)
            case .accessoryRectangular:
                Label(destination.title, systemImage: destination.icon)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
            default:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        CursorMark(size: 21)
                        Text("Doppiko").font(.headline).foregroundStyle(.white)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: destination.icon).font(.title2.weight(.light))
                        .foregroundStyle(accent).widgetAccentable()
                    Text(destination.title).font(.subheadline).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .widgetURL(destination.url)
        .containerBackground(for: .widget) { canvas }
    }
}

private struct ChatWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DoppikoChat", provider: ShortcutsTimeline()) { _ in
            ShortcutFace(destination: .chat)
        }
        .configurationDisplayName(label("Doppiko Chat", "Чат Doppiko"))
        .description(label("Open your chat.", "Открывает ваш чат."))
        .supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

private struct MacWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DoppikoMac", provider: ShortcutsTimeline()) { _ in
            ShortcutFace(destination: .mac)
        }
        .configurationDisplayName(label("Doppiko Mac", "Mac в Doppiko"))
        .description(label("Open your Mac screen.", "Открывает экран Mac."))
        .supportedFamilies([.systemSmall, .accessoryRectangular])
    }
}

private struct ShortcutsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DoppikoShortcuts", provider: ShortcutsTimeline()) { _ in
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 7) {
                    CursorMark(size: 22)
                    Text("Doppiko").font(.headline)
                }
                HStack(spacing: 8) {
                    ForEach(Destination.allCases) { destination in
                        Link(destination: destination.url) {
                            VStack(spacing: 7) {
                                Image(systemName: destination.icon).font(.title3.weight(.medium))
                                    .foregroundStyle(accent).widgetAccentable()
                                Text(destination.title).font(.caption).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, minHeight: 62)
                            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
            .foregroundStyle(.white)
            .containerBackground(for: .widget) { canvas }
        }
        .configurationDisplayName(label("Doppiko Shortcuts", "Команды Doppiko"))
        .description(label("Open chat, Mac or settings.", "Быстрый доступ к чату, экрану Mac и настройкам."))
        .supportedFamilies([.systemMedium])
    }
}

private struct MacTaskWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MacTaskActivity.self) { context in
            HStack(spacing: 12) {
                CursorMark(size: 37, done: context.state.complete)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Doppiko · Mac").font(.headline)
                    status(context).font(.caption)
                }
                Spacer(minLength: 0)
                if !context.state.complete { timer(context).font(.subheadline) }
            }
            .padding(14)
            .activityBackgroundTint(canvas)
            .activitySystemActionForegroundColor(.white)
            .widgetURL(Destination.mac.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) { CursorMark(size: 24, done: context.state.complete); Text("Doppiko") }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !context.state.complete { timer(context).font(.subheadline) }
                }
                DynamicIslandExpandedRegion(.bottom) { status(context) }
            } compactLeading: {
                CursorMark(size: 17, done: context.state.complete)
            } compactTrailing: {
                if !context.state.complete { timer(context).font(.caption).frame(width: 46) }
            } minimal: {
                CursorMark(size: 17, done: context.state.complete)
            }
            .widgetURL(Destination.mac.url)
            .keylineTint(accent)
        }
    }

    private func status(_ context: ActivityViewContext<MacTaskActivity>) -> some View {
        Text(context.state.complete ? label("Mac task ended", "Задача на Mac завершилась")
             : label("Working on Mac", "Выполняю на Mac"))
            .contentTransition(.opacity)
    }

    private func timer(_ context: ActivityViewContext<MacTaskActivity>) -> some View {
        Text(context.attributes.startedAt, style: .timer)
            .monospacedDigit()
    }
}

@main
struct DoppikoWidgets: WidgetBundle {
    var body: some Widget {
        ChatWidget()
        MacWidget()
        ShortcutsWidget()
        MacTaskWidget()
    }
}
