// Wi-Fi Switcher as a MacMod's plug-in. Built by macmod/build_module.sh.

import Cocoa
import SwiftUI

@MainActor
@objc(MMWifiTool)
final class WifiTool: NSObject, MacModPlugin {
    static let id = "wifi"
    let toolID = WifiTool.id
    let title = "Wi-Fi Switcher"
    let symbol = "wifi"
    let blurb = "Joins your home Wi-Fi when it's in range and your phone's hotspot when nothing else is."
    let canStopLive = true

    private let switcher = WifiSwitcher()
    private var started = false

    func attach(host: MacModHost) { ModHost.host = host }

    func start() {
        guard !started else { return }
        started = true
        switcher.start()
        if switcher.rules.isEmpty { ModHost.openSettings(Self.id) }
    }

    func stop() {
        guard started else { return }
        started = false
        switcher.stop()
    }

    var statusText: String { switcher.statusText }
    var needsAttention: Bool { switcher.needsAttention }

    func buildMenu(_ menu: NSMenu) {
        switcher.refreshState()
        menu.addItem(ModMenu.disabled(switcher.statusText))
        menu.addItem(.separator())
        let toggle = ModMenu.item("Switch Automatically", target: self, action: #selector(toggleEnabled))
        toggle.state = switcher.enabled ? .on : .off
        menu.addItem(toggle)
        let check = ModMenu.item("Check Now", target: self, action: #selector(checkNow))
        check.isEnabled = switcher.enabled && !switcher.rules.isEmpty
        menu.addItem(check)
    }

    @objc private func toggleEnabled() { switcher.enabled.toggle() }
    @objc private func checkNow() { switcher.check(force: true) }

    func makeSettingsController() -> NSViewController {
        NSHostingController(rootView: WifiSettingsView(switcher: switcher))
    }
}
