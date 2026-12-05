import AriaKit
import SwiftUI
import WidgetKit

struct GlanceEntry: TimelineEntry {
    let date: Date
    let glance: WatchGlance
}

/// Reads the glance the watch app stored in the App Group. No network, no
/// Keychain: the watch app refreshes the numbers and reloads this timeline.
struct GlanceProvider: TimelineProvider {
    static let refreshInterval: TimeInterval = 30 * 60

    private static func stored() -> WatchGlance {
        let defaults = UserDefaults(suiteName: WatchGlance.appGroup)
        return WatchGlance.decode(defaults?.data(forKey: WatchGlance.defaultsKey))
    }

    func placeholder(in context: Context) -> GlanceEntry {
        GlanceEntry(date: Date(), glance: WatchGlance(unreadVoicemail: 2, missedCalls: 1, updatedAt: nil))
    }

    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : GlanceEntry(date: Date(), glance: Self.stored()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let now = Date()
        let entry = GlanceEntry(date: now, glance: Self.stored())
        completion(Timeline(entries: [entry], policy: .after(now.addingTimeInterval(Self.refreshInterval))))
    }
}

struct GlanceWidget: Widget {
    static let kind = "aria.glance"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: GlanceProvider()) { entry in
            GlanceWidgetView(glance: entry.glance)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(GlanceWidgetView.spokenSummary(entry.glance))
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Aria")
        .description("Unread voicemail and missed calls.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct GlanceWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let glance: WatchGlance

    var body: some View {
        // A tap on a complication opens the app; nothing to wire up.
        switch family {
        case .accessoryCorner:
            Text(GlanceText.short(glance))
                .widgetCurvesContent()
                .widgetLabel { summary }
        case .accessoryRectangular:
            HStack {
                Image(systemName: "phone.fill")
                    .accessibilityHidden(true)
                if glance.unreadVoicemail == 0 && glance.missedCalls == 0 {
                    Text("No new calls")
                } else {
                    summary
                }
            }
        case .accessoryInline:
            summary
        default:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: "phone.fill")
                        .font(.caption2)
                        .accessibilityHidden(true)
                    Text(GlanceText.short(glance))
                        .font(.headline)
                        .minimumScaleFactor(0.6)
                }
            }
        }
    }

    /// "2 unread voicemails, 1 missed call" for VoiceOver, in the user's language.
    static func spokenSummary(_ glance: WatchGlance) -> String {
        GlanceText.accessibilitySummary(
            glance,
            voicemail: { String(localized: "\($0) unread voicemails") },
            missed: { String(localized: "\($0) missed calls") },
            none: String(localized: "No new voicemail or missed calls"))
    }

    /// "2 voicemail · 1 missed", leaving out a zero part; "No new calls" when
    /// there is nothing.
    @ViewBuilder
    private var summary: some View {
        if glance.unreadVoicemail > 0 && glance.missedCalls > 0 {
            HStack(spacing: 4) {
                Text("\(glance.unreadVoicemail) voicemail")
                Text("·").accessibilityHidden(true)
                Text("\(glance.missedCalls) missed")
            }
        } else if glance.unreadVoicemail > 0 {
            Text("\(glance.unreadVoicemail) voicemail")
        } else if glance.missedCalls > 0 {
            Text("\(glance.missedCalls) missed")
        } else {
            Text("No new calls")
        }
    }
}
