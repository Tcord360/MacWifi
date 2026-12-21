// Wi-Fi Switcher: joins the best network from the user's list on its own.
//
// Networks are kept in priority order. Each one is either
//   • "always":       switch to it whenever it's in range (e.g. home Wi-Fi), or
//   • "when offline": only join it when the Mac has no Wi-Fi at all (e.g. a phone's hotspot).
// The switcher looks again whenever the Wi-Fi connection changes, after waking from sleep, and
// every so often while it's not on the best network it could be on.

import Foundation
import CoreWLAN
import CoreLocation
import AppKit

struct WifiRule: Codable, Identifiable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case always, whenOffline
        var label: String { self == .always ? "Always switch to it" : "Only when offline" }
    }
    var id = UUID()
    var ssid: String
    var mode: Mode
}

enum WifiPrefs {
    static let store = UserDefaults(suiteName: "com.tcord360.macmods.wifi") ?? .standard
    static let enabledKey = "enabled"
    static let rulesKey = "rules"

    static var enabled: Bool {
        get { store.object(forKey: enabledKey) as? Bool ?? true }
        set { store.set(newValue, forKey: enabledKey) }
    }

    static var rules: [WifiRule] {
        get {
            guard let data = store.data(forKey: rulesKey),
                  let rules = try? JSONDecoder().decode([WifiRule].self, from: data) else { return [] }
            return rules
        }
        set { store.set(try? JSONEncoder().encode(newValue), forKey: rulesKey) }
    }
}

/// Wi-Fi passwords the user typed into Settings, kept in their login keychain.
enum WifiKeychain {
    private static let service = "com.tcord360.macmods.wifi"

    static func password(for ssid: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: ssid,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasPassword(for ssid: String) -> Bool { password(for: ssid) != nil }

    static func setPassword(_ password: String?, for ssid: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: ssid]
        SecItemDelete(base as CFDictionary)
        guard let password, !password.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrLabel as String] = "MacMod's Wi-Fi: \(ssid)"
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// CoreWLAN calls its delegate on a background queue; this hops to the main thread.
private final class WifiEventRelay: NSObject, CWEventDelegate {
    var onChange: (() -> Void)?

    private func fire() {
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) { fire() }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { fire() }
    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) { fire() }
}

@MainActor
final class WifiSwitcher: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var currentSSID: String?
    @Published private(set) var isPoweredOn = true
    @Published private(set) var isBusy = false
    @Published private(set) var lastAction = "Nothing done yet"
    @Published private(set) var nearby: [String] = []
    @Published private(set) var locationStatus: CLAuthorizationStatus = .notDetermined
    @Published var rules: [WifiRule] = WifiPrefs.rules {
        didSet { WifiPrefs.rules = rules; scheduleCheck(after: 1) }
    }
    @Published var enabled: Bool = WifiPrefs.enabled {
        didSet { WifiPrefs.enabled = enabled; if enabled { scheduleCheck(after: 0.5) } }
    }

    private let client = CWWiFiClient.shared()
    private let relay = WifiEventRelay()
    private let location = CLLocationManager()
    private var timer: Timer?
    private var pendingCheck: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?
    private var lastScan = Date.distantPast
    /// SSIDs that just failed to join, and when to try them again.
    private var backoff: [String: Date] = [:]
    private var running = false

    override init() {
        super.init()
        location.delegate = self
        locationStatus = location.authorizationStatus
        refreshState()
    }

    private var interface: CWInterface? { client.interface() }

    // MARK: Start / stop

    func start() {
        guard !running else { return }
        running = true
        relay.onChange = { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshState()
                // Give macOS a moment to auto-join on its own before stepping in.
                self?.scheduleCheck(after: 3)
            }
        }
        client.delegate = relay
        for event in [CWEventType.ssidDidChange, .linkDidChange, .powerDidChange] {
            try? client.startMonitoringEvent(with: event)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck(after: 5) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check(force: false) }
        }
        if locationStatus == .notDetermined { requestLocation() }
        scheduleCheck(after: 1)
    }

    func stop() {
        guard running else { return }
        running = false
        try? client.stopMonitoringAllEvents()
        client.delegate = nil
        relay.onChange = nil
        timer?.invalidate(); timer = nil
        pendingCheck?.cancel(); pendingCheck = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    // MARK: Location (macOS only reveals network names to apps with Location Services access)

    var hasLocationAccess: Bool {
        locationStatus == .authorizedAlways || locationStatus == .authorizedWhenInUse || locationStatus == .authorized
    }

    func requestLocation() {
        location.requestWhenInUseAuthorization()
    }

    func openLocationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.locationStatus = status
                self?.refreshState()
                self?.scheduleCheck(after: 1)
            }
        }
    }

    // MARK: State

    func refreshState() {
        let iface = interface
        isPoweredOn = iface?.powerOn() ?? false
        currentSSID = iface?.ssid()
    }

    /// Whether the Mac currently has a Wi-Fi link at all (even when the name is hidden from us).
    private var isAssociated: Bool {
        guard let iface = interface else { return false }
        return iface.wlanChannel() != nil || iface.ssid() != nil
    }

    var statusText: String {
        if !enabled { return "Paused" }
        if !hasLocationAccess { return "Needs Location Services" }
        if rules.isEmpty { return "No networks set up" }
        if !isPoweredOn { return "Wi-Fi is off" }
        if isBusy { return "Switching…" }
        if let ssid = currentSSID { return "On \(ssid)" }
        return "Looking for a network"
    }

    var needsAttention: Bool { enabled && (!hasLocationAccess || rules.isEmpty) }

    // MARK: Deciding

    func scheduleCheck(after seconds: TimeInterval) {
        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.check(force: true) }
        }
        pendingCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// The networks worth switching to from where the Mac is now, best first.
    private func candidates() -> [WifiRule] {
        let current = currentSSID
        if let current, let index = rules.firstIndex(where: { $0.ssid == current }) {
            let here = rules[index]
            switch here.mode {
            case .always:
                // Only a higher "always" network beats one we already like.
                return rules[..<index].filter { $0.mode == .always }
            case .whenOffline:
                // On a fallback (hotspot): any "always" network, or a higher fallback.
                return rules.enumerated().filter { $0.element.mode == .always || $0.offset < index }.map(\.element)
            }
        }
        if current != nil || isAssociated {
            // On some other network: only "always" networks are worth leaving it for.
            return rules.filter { $0.mode == .always }
        }
        // Offline: anything on the list.
        return rules
    }

    /// Looks for a better network and joins it. `force` skips the scan throttle.
    func check(force: Bool) {
        guard running, enabled, !isBusy else { return }
        refreshState()
        guard isPoweredOn, let iface = interface else { return }

        let now = Date()
        backoff = backoff.filter { $0.value > now }
        let wanted = candidates().filter { backoff[$0.ssid] == nil }
        guard !wanted.isEmpty else { return }

        let offline = currentSSID == nil && !isAssociated
        let minGap: TimeInterval = offline ? 10 : 60
        guard force || now.timeIntervalSince(lastScan) >= minGap else { return }
        lastScan = now

        isBusy = true
        let names = wanted.map(\.ssid)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = (try? iface.scanForNetworks(withName: nil, includeHidden: false)) ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.nearby = Array(Set(found.compactMap(\.ssid))).sorted()
                    // Best rule first; for that name, the strongest access point.
                    for name in names {
                        let matches = found.filter { $0.ssid == name }
                        if let best = matches.max(by: { $0.rssiValue < $1.rssiValue }) {
                            self.join(best, ssid: name, on: iface)
                            return
                        }
                    }
                    self.isBusy = false
                }
            }
        }
    }

    private func join(_ network: CWNetwork, ssid: String, on iface: CWInterface) {
        let password = WifiKeychain.password(for: ssid)
        let ifaceName = iface.interfaceName ?? "en0"
        lastAction = "Joining \(ssid)…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var error: String?
            do {
                try iface.associate(to: network, password: password)
            } catch let first {
                // No saved password: let macOS use the one it remembers for this network.
                if password == nil, WifiSwitcher.joinWithNetworksetup(interface: ifaceName, ssid: ssid) {
                    error = nil
                } else {
                    error = first.localizedDescription
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isBusy = false
                    self.refreshState()
                    let time = Date().formatted(date: .omitted, time: .shortened)
                    if let error {
                        self.backoff[ssid] = Date().addingTimeInterval(120)
                        self.lastAction = "Couldn't join \(ssid) at \(time): \(error)"
                    } else {
                        self.lastAction = "Switched to \(ssid) at \(time)"
                    }
                }
            }
        }
    }

    nonisolated private static func joinWithNetworksetup(interface: String, ssid: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-setairportnetwork", interface, ssid]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        // networksetup exits 0 even on failure, but then prints why.
        return p.terminationStatus == 0 && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Scans without joining anything, for the "add a network" list in Settings.
    func scanNearby() {
        guard let iface = interface else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = (try? iface.scanForNetworks(withName: nil, includeHidden: false)) ?? []
            let names = Array(Set(found.compactMap(\.ssid))).sorted()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.nearby = names }
            }
        }
    }

    // MARK: Editing the list

    func add(_ ssid: String, mode: WifiRule.Mode) {
        let name = ssid.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !rules.contains(where: { $0.ssid == name }) else { return }
        rules.append(WifiRule(ssid: name, mode: mode))
    }

    func remove(_ rule: WifiRule) {
        rules.removeAll { $0.id == rule.id }
        WifiKeychain.setPassword(nil, for: rule.ssid)
    }

    func move(_ rule: WifiRule, by offset: Int) {
        guard let i = rules.firstIndex(of: rule) else { return }
        let j = i + offset
        guard rules.indices.contains(j) else { return }
        rules.swapAt(i, j)
    }

    func setMode(_ mode: WifiRule.Mode, for rule: WifiRule) {
        guard let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[i].mode = mode
    }
}
