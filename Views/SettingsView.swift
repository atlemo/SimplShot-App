import SwiftUI

struct SettingsView: View {
    let appSettings: AppSettings

    /// Sized for the tallest tab (Shortcuts). The non-App-Store build is taller
    /// because it has two more shortcut rows.
    ///
    /// Includes headroom for localization: captions wrap to extra lines in
    /// languages whose text runs longer than English (Russian especially).
    private var settingsHeight: CGFloat {
#if APPSTORE
        500
#else
        580
#endif
    }

    var body: some View {
        TabView {
            GeneralSettingsView(appSettings: appSettings)
                .tabItem { Label("General", systemImage: "gear") }
            CaptureEditSettingsView(appSettings: appSettings)
                .tabItem { Label("Capture & Edit", systemImage: "camera.viewfinder") }
#if !APPSTORE
            PresetsSettingsView(appSettings: appSettings)
                .tabItem { Label("Sizes", systemImage: "ruler") }
#endif
            TemplateSettingsView(appSettings: appSettings)
                .tabItem { Label("Template", systemImage: "photo") }
            ShortcutsSettingsView()
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            AboutSettingsView()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 500, height: settingsHeight)
    }
}
