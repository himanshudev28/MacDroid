import SwiftUI

// Settings rows for: hiding banner content while the screen may be seen by others, pausing Mac audio for a call,
// opening links from the phone, and the "port in use" warning. Each is a self-contained row so a pane only has to
// place it.

/// Notifications > "Hide content when locked or mirrored" (`PrivacyShield`).
struct HideBannerContentToggle: View {
    @AppStorage(PrivacyShield.enabledKey) private var on = true
    @State private var shield = PrivacyShield.shared

    var body: some View {
        DescribedToggle(tr("Hide content when locked or mirrored"),
                        detail: [tr("While this Mac is locked or its screen is mirrored, banners show only the app's name. Screen sharing and recording cannot always be detected, so that part is best effort. The full text stays in DroidDock's Notifications list."),
                                 on ? shield.statusText : nil].compactMap { $0 }.joined(separator: "\n"),
                        symbol: "eye.slash.fill", tint: Color(nsColor: .systemGray), isOn: $on)
            .onAppear { shield.refresh() }
    }
}

/// Notifications > Call alerts > "Pause Mac audio during calls" (core setting `pauseMediaOnCall`).
struct PauseMediaOnCallToggle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        DescribedToggle(tr("Pause Mac audio during calls"),
                        detail: tr("When a call is answered on your phone, Music, Spotify, TV or VLC is paused and resumes afterwards. Other sound, such as a browser video, is turned down instead."),
                        symbol: "pause.circle.fill", tint: Color(nsColor: .systemPurple),
                        isOn: model.cfg(\.pauseMediaOnCall, "pauseMediaOnCall"))
    }
}

/// Privacy > "Open links from my phone automatically" (Continue browsing, phone to Mac). Off: a banner asks first.
struct OpenPhoneLinksToggle: View {
    @AppStorage(OTPPrefs.scriptingAllowedKey) private var scriptingAllowed = ""

    var body: some View {
        let allowed = ScriptGuard.parse(scriptingAllowed)
        DescribedToggle(tr("Open links from my phone automatically"),
                        detail: tr("When you send a web page from your phone it opens in your browser at once. Any app on the phone can send a link this way, so addresses on your own network still ask first. Off: a banner names the site and waits 30 seconds for you to open it. Links never open while this Mac is locked."),
                        symbol: "safari.fill", tint: Color(nsColor: .systemBlue),
                        isOn: Binding(get: { allowed.contains(ScriptGuard.openLinksKey) },
                                      set: { ScriptGuard.setAllowed(ScriptGuard.openLinksKey, $0) }))
    }
}

/// Connection: shown only while the core cannot open its port, so no phone can connect.
struct PortInUseNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let text = model.portInUseWarning {
            Label {
                Text(text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(DD.Font.callout)
            .foregroundStyle(DD.warnText)
            .accessibilityElement(children: .combine)
        }
    }
}
