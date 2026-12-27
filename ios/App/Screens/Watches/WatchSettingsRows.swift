import SwiftUI

// What Settings shows once there are two watches. With one, none of this is drawn.

/// The two watches at the top of the first card. Each opens its own page.
struct WatchSettingsRows: View {
    let watches: WatchesInUse
    let source: any WatchesSource
    let capture: CaptureStatus

    var body: some View {
        NavigationLink {
            WatchPageScreen(id: watches.lead.id, source: source)
        } label: {
            WatchSubjectRow(watch: watches.lead, instead: WatchStateWords(capture))
        }
        .buttonStyle(.plain)
        ForEach(watches.others) { watch in
            NavigationLink {
                WatchPageScreen(id: watch.id, source: source)
            } label: {
                WatchQuietRow(watch: watch)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Quiet Time belongs to the phone and covers both watches, so it leaves the watch's page.
struct QuietTimeSettingsRow: View {
    var body: some View {
        SettingsPushRow(
            title: Copy.Focus.title,
            value: Copy.Focus.status(FocusQuietTimeController.shared.status)
        ) {
            SettingsScroll { QuietTimeSection(showsHeader: false) }
                .navigationTitle(Copy.Focus.title)
        }
    }
}

/// The Pebble App Plugin, for the same reason.
struct PluginSettingsRow: View {
    @State private var plugin = PluginInstallModel(source: SettingsDataSources.current.plugin)

    var body: some View {
        SettingsPushRow(title: Copy.PluginInstall.header, value: value) {
            SettingsScroll { WatchPluginSection(model: plugin, showsHeader: false) }
                .navigationTitle(Copy.PluginInstall.header)
        }
        // One look each time Settings comes up, for the value. The page keeps itself current.
        .task { await plugin.refreshConnection() }
    }

    private var value: String? {
        switch plugin.phase {
        case .checking, .unreachable: return nil
        case .needsServer: return Copy.PluginInstall.notSetUp
        case .notConnected: return Copy.PluginInstall.notConnected
        case .connected: return Copy.PluginInstall.connected
        }
    }
}
