// Settings page for Wi-Fi Switcher: the network list (in priority order), passwords and
// the Location Services permission macOS needs before it tells apps network names.

import SwiftUI
import CoreLocation

struct WifiSettingsView: View {
    @ObservedObject var switcher: WifiSwitcher
    @State private var newSSID = ""
    @State private var newMode: WifiRule.Mode = .always

    var body: some View {
        Form {
            Section {
                Toggle("Switch networks automatically", isOn: $switcher.enabled)
                LabeledContent("Status", value: switcher.statusText)
                LabeledContent("Connected to", value: switcher.currentSSID ?? "Nothing")
                Text(switcher.lastAction).font(.caption).foregroundStyle(.secondary)
            }

            if !switcher.hasLocationAccess {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Location Services is needed", systemImage: "location.slash")
                            .font(.headline)
                        Text("macOS only shows Wi-Fi network names to apps that may use Location Services. MacMod's doesn't use your location for anything else here.")
                            .font(.callout).foregroundStyle(.secondary)
                        HStack {
                            if switcher.locationStatus == .notDetermined {
                                Button("Allow…") { switcher.requestLocation() }
                            }
                            Button("Open Location Services Settings") { switcher.openLocationSettings() }
                        }
                    }
                }
            }

            Section {
                if switcher.rules.isEmpty {
                    Text("Add your home Wi-Fi as “Always switch to it” and your phone's hotspot as “Only when offline”.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(switcher.rules.enumerated()), id: \.element.id) { index, rule in
                    RuleRow(switcher: switcher, rule: rule, index: index, count: switcher.rules.count)
                }
            } header: {
                Text("Networks, best first")
            } footer: {
                Text("“Always switch to it”: joins it as soon as it's in range, even when on another network. “Only when offline”: joins it only when the Mac has lost Wi-Fi, so a phone hotspot isn't used while a better network is around.")
            }

            Section("Add a network") {
                HStack {
                    TextField("Network name", text: $newSSID)
                    Menu("Pick") {
                        if let current = switcher.currentSSID {
                            Button("Current: \(current)") { newSSID = current }
                            Divider()
                        }
                        if switcher.nearby.isEmpty {
                            Text("No networks found yet")
                        }
                        ForEach(switcher.nearby, id: \.self) { name in
                            Button(name) { newSSID = name }
                        }
                        Divider()
                        Button("Scan Again") { switcher.scanNearby() }
                    }
                    .fixedSize()
                }
                Picker("When", selection: $newMode) {
                    ForEach(WifiRule.Mode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Button("Add") {
                    switcher.add(newSSID, mode: newMode)
                    newSSID = ""
                }
                .disabled(newSSID.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 460, minHeight: 420)
        .onAppear {
            switcher.refreshState()
            switcher.scanNearby()
        }
    }
}

private struct RuleRow: View {
    @ObservedObject var switcher: WifiSwitcher
    let rule: WifiRule
    let index: Int
    let count: Int
    @State private var password = ""
    @State private var hasPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: rule.ssid == switcher.currentSSID ? "wifi" : "wifi.circle")
                    .foregroundStyle(rule.ssid == switcher.currentSSID ? Color.accentColor : .secondary)
                Text(rule.ssid).fontWeight(.medium)
                Spacer()
                Button { switcher.move(rule, by: -1) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless).disabled(index == 0).help("Move up")
                Button { switcher.move(rule, by: 1) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless).disabled(index == count - 1).help("Move down")
                Button(role: .destructive) { switcher.remove(rule) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Remove")
            }
            Picker("When", selection: Binding(get: { rule.mode },
                                              set: { switcher.setMode($0, for: rule) })) {
                ForEach(WifiRule.Mode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            HStack {
                SecureField(hasPassword ? "Password saved (type to change)" : "Password (leave empty to use the one macOS knows)",
                            text: $password)
                Button("Save") {
                    WifiKeychain.setPassword(password, for: rule.ssid)
                    password = ""
                    hasPassword = WifiKeychain.hasPassword(for: rule.ssid)
                }
                .disabled(password.isEmpty)
                if hasPassword {
                    Button("Forget") {
                        WifiKeychain.setPassword(nil, for: rule.ssid)
                        hasPassword = false
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .onAppear { hasPassword = WifiKeychain.hasPassword(for: rule.ssid) }
    }
}
