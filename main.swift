import AppKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement

/// Reads the built-in temperature sensors. macOS has no public API for this, so
/// the functions are looked up at run time, and readings are nil if they are missing.
@MainActor
final class Temperatures {
    private typealias CopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias FloatValue = @convention(c) (CFTypeRef, Int32) -> Double
    private var client: CFTypeRef?
    private var copyEvent: CopyEvent?
    private var floatValue: FloatValue?
    private var batterySensors: [CFTypeRef] = []
    private var chipSensors: [CFTypeRef] = []

    init() {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = dlsym(lib, "IOHIDEventSystemClientCreate"),
              let match = dlsym(lib, "IOHIDEventSystemClientSetMatching"),
              let services = dlsym(lib, "IOHIDEventSystemClientCopyServices"),
              let property = dlsym(lib, "IOHIDServiceClientCopyProperty"),
              let event = dlsym(lib, "IOHIDServiceClientCopyEvent"),
              let value = dlsym(lib, "IOHIDEventGetFloatValue") else { return }
        typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
        typealias Match = @convention(c) (CFTypeRef, CFDictionary) -> Int32
        typealias Services = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
        typealias Property = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
        guard let c = unsafeBitCast(create, to: Create.self)(nil)?.takeRetainedValue() else { return }
        client = c
        copyEvent = unsafeBitCast(event, to: CopyEvent.self)
        floatValue = unsafeBitCast(value, to: FloatValue.self)
        // Apple's vendor usage page and its temperature sensor usage.
        _ = unsafeBitCast(match, to: Match.self)(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let all = unsafeBitCast(services, to: Services.self)(c)?.takeRetainedValue() as [CFTypeRef]? ?? []
        for sensor in all {
            let name = unsafeBitCast(property, to: Property.self)(sensor, "Product" as CFString)?.takeRetainedValue() as? String ?? ""
            if name.hasPrefix("gas gauge battery") { batterySensors.append(sensor) }
            if name.hasPrefix("PMU tdie") { chipSensors.append(sensor) }
        }
    }

    var battery: Double? { hottest(batterySensors) }
    var chip: Double? { hottest(chipSensors) }

    private func hottest(_ sensors: [CFTypeRef]) -> Double? {
        guard let copyEvent, let floatValue else { return nil }
        let temperature: Int64 = 15
        return sensors.compactMap { sensor in
            copyEvent(sensor, temperature, 0, 0).map { floatValue($0.takeRetainedValue(), Int32(temperature << 16)) }
        }.filter { $0 > 0 && $0 < 150 }.max()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = UserDefaults.standard
    private var item: NSStatusItem!
    private var on = true
    private var screenOn = true
    private var offAfter = 0       // Minutes; 0 means never.
    private var batteryLimit = 10  // Percent; 0 means never.
    private var batteryHeatLimit = 45  // °C; 0 means never.
    private var chipHeatLimit = 100    // °C; 0 means never.
    private let temperatures = Temperatures()
    private var batteryHeat: Double?
    private var chipHeat: Double?
    private var chipHotSince: Date?
    private var offReason: String?
    private var deadline: Date?
    private var settings: NSWindow?
    private let timePopup = NSPopUpButton()
    private let batteryPopup = NSPopUpButton()
    private let batteryHeatPopup = NSPopUpButton()
    private let chipHeatPopup = NSPopUpButton()
    private let heatLabel = NSTextField(labelWithString: "")
    private let screenBox = NSButton(checkboxWithTitle: "Keep the screen on too", target: nil, action: nil)
    private let loginBox = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
    private var system = IOPMAssertionID(0)
    private var display = IOPMAssertionID(0)
    /// While this file exists, the root helper keeps lid-closed sleep disabled.
    private var lidFlag: String?
    private var lidStarting = Date.distantPast
    private var lidEnding = Date.distantPast

    func applicationDidFinishLaunching(_ note: Notification) {
        store.register(defaults: ["on": true, "screenOn": true, "offAfter": 0, "batteryLimit": 10,
                                  "batteryHeatLimit": 45, "chipHeatLimit": 100])
        on = store.bool(forKey: "on")
        screenOn = store.bool(forKey: "screenOn")
        offAfter = store.integer(forKey: "offAfter")
        batteryLimit = store.integer(forKey: "batteryLimit")
        batteryHeatLimit = store.integer(forKey: "batteryHeatLimit")
        chipHeatLimit = store.integer(forKey: "chipHeatLimit")

        // Only a default: Command-dragging the icon elsewhere overrides it.
        let position = "NSStatusItem Preferred Position KeepAwake"
        if store.object(forKey: position) == nil { store.set(280, forKey: position) }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "KeepAwake"
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        readHeat()
        apply()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func applicationWillTerminate(_ note: Notification) { endLid() }

    // MARK: State

    private func hold(_ want: Bool, _ type: String, _ id: inout IOPMAssertionID) {
        if want && id == 0 {
            let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "Keep Awake is on" as CFString, &id)
            if result != kIOReturnSuccess { id = 0; NSSound.beep() }
        } else if !want && id != 0 {
            IOPMAssertionRelease(id)
            id = 0
        }
    }

    private func apply() {
        store.set(on, forKey: "on")
        store.set(screenOn, forKey: "screenOn")
        if on { offReason = nil }
        if !on { deadline = nil } else if deadline == nil { restartTimer() }
        hold(on, kIOPMAssertionTypePreventUserIdleSystemSleep, &system)
        hold(on && screenOn, kIOPMAssertionTypePreventUserIdleDisplaySleep, &display)
        refresh()
    }

    private func restartTimer() {
        deadline = on && offAfter > 0 ? Date().addingTimeInterval(Double(offAfter) * 60) : nil
    }

    private func tick() {
        readHeat()
        if on, let reason = reasonToStop() {
            offReason = "Turned off: " + reason
            turnOff()
        } else {
            refresh()
        }
    }

    private func readHeat() {
        batteryHeat = temperatures.battery
        chipHeat = temperatures.chip
        if chipHeatLimit > 0, let chipHeat, chipHeat >= Double(chipHeatLimit) {
            if chipHotSince == nil { chipHotSince = Date() }
        } else {
            chipHotSince = nil
        }
    }

    private func batteryTooHot() -> Bool {
        batteryHeatLimit > 0 && (batteryHeat ?? 0) >= Double(batteryHeatLimit)
    }

    private func reasonToStop() -> String? {
        if let deadline, Date() >= deadline { return "time is up" }
        if let charge = batteryLow() { return "battery is at \(charge)%" }
        if batteryTooHot() { return "battery reached \(degrees(batteryHeat))" }
        // Short spikes are normal for the chip, so it must stay hot for a minute.
        if let chipHotSince, Date().timeIntervalSince(chipHotSince) >= 60 { return "chip reached \(degrees(chipHeat))" }
        return nil
    }

    private func degrees(_ value: Double?) -> String {
        value.map { String(format: "%.1f °C", $0) } ?? "not available"
    }

    private var heatText: String { "Battery: \(degrees(batteryHeat))   Chip: \(degrees(chipHeat))" }

    private func turnOff() {
        on = false
        endLid()  // Off means off, including lid-closed mode.
        apply()
    }

    /// The charge while on battery power, or nil when plugged in.
    private func batteryCharge() -> Int? {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        guard IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue
        else { return nil }
        for source in IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef] {
            if let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
               d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
               let now = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 {
                return now * 100 / max
            }
        }
        return nil
    }

    /// The charge if it has reached the limit, otherwise nil.
    private func batteryLow() -> Int? {
        guard batteryLimit > 0, let charge = batteryCharge(), charge <= batteryLimit else { return nil }
        return charge
    }

    private func sleepDisabled() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }

    /// The helper needs a few seconds to restore normal sleep, so report "off" meanwhile.
    private var lidOn: Bool { Date() >= lidEnding && sleepDisabled() }

    private func refresh() {
        // The helper stopped by itself, for example because the battery ran low.
        if lidFlag != nil && Date() > lidStarting && !sleepDisabled() { endLid() }
        let lid = lidOn
        var text = lid ? "Keep Awake: On, even with the lid closed"
                       : on ? "Keep Awake: On" : "Keep Awake: Off"
        for line in [deadlineText(), offReason, heatText] { if let line { text += "\n" + line } }
        heatLabel.stringValue = heatText
        item.button?.image = NSImage(systemSymbolName: on || lid ? "cup.and.saucer.fill" : "cup.and.saucer",
                                     accessibilityDescription: text)
        item.button?.toolTip = text
    }

    private func deadlineText() -> String? {
        deadline.map { "Turns off at " + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) }
    }

    // MARK: Clicks and menu

    @objc private func clicked() {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            toggleAwake()
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, _ checked: Bool, _ enabled: Bool = true) {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.state = checked ? .on : .off
            entry.isEnabled = enabled
        }
        add("Keep Awake", #selector(toggleAwake), on)
        for line in [deadlineText(), offReason, heatText] {
            if let line { add(line, #selector(toggleAwake), false, false) }
        }
        add("Keep Screen On Too", #selector(toggleScreen), screenOn, on)
        add("Keep Awake With Lid Closed…", #selector(toggleLid), lidOn, Date() >= lidEnding)
        add("Open at Login", #selector(toggleLogin), SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        add("Settings…", #selector(openSettings), false)
        add("About Keep Awake", #selector(openAbout), false)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    private func showMenu() {
        readHeat()
        refresh()
        item.menu = makeMenu()
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func toggleAwake() {
        if on { offReason = nil; turnOff(); return }
        if refuseToStart() { return }
        on = true
        apply()
    }

    private func refuseToStart() -> Bool {
        readHeat()
        if batteryTooHot() {
            alert("Battery is at \(degrees(batteryHeat))", "Keep Awake is set to turn off at \(batteryHeatLimit) °C. Let your Mac cool down, or choose a higher limit in Settings.")
            return true
        }
        guard let charge = batteryLow() else { return false }
        alert("Battery is at \(charge)%", "Keep Awake is set to turn off at \(batteryLimit)%. Connect the charger, or choose a lower limit in Settings.")
        return true
    }

    @objc private func toggleScreen() {
        screenOn.toggle()
        apply()
        syncSettings()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { alert("Could not change Open at Login", error.localizedDescription) }
        syncSettings()
    }

    // MARK: Settings

    private func fill(_ popup: NSPopUpButton, _ values: [Int], _ title: (Int) -> String) {
        for value in values {
            popup.addItem(withTitle: title(value))
            popup.lastItem?.tag = value
        }
        popup.target = self
        popup.action = #selector(settingsChanged)
    }

    private func buildSettings() -> NSWindow {
        fill(timePopup, [0, 15, 30, 45, 60, 120, 180, 240, 300, 360, 480, 600, 720, 1440]) {
            $0 == 0 ? "Never" : $0 < 60 ? "\($0) minutes" : $0 == 60 ? "1 hour" : "\($0 / 60) hours"
        }
        fill(batteryPopup, [0] + Array(stride(from: 5, through: 90, by: 5))) { $0 == 0 ? "Never" : "\($0)%" }
        fill(batteryHeatPopup, [0, 35, 38, 40, 42, 45, 50, 55]) { $0 == 0 ? "Never" : "\($0) °C" }
        fill(chipHeatPopup, [0] + Array(stride(from: 60, through: 105, by: 5))) { $0 == 0 ? "Never" : "\($0) °C" }
        heatLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        screenBox.target = self
        screenBox.action = #selector(toggleScreen)
        loginBox.target = self
        loginBox.action = #selector(toggleLogin)
        let note = NSTextField(wrappingLabelWithString:
            "The battery limit applies only when the charger is not connected. With the lid closed, Keep Awake always stops at 10% if this is set to Never. The chip must stay hot for 1 minute, because short spikes are normal.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 270
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Turn off after:"), timePopup],
            [NSTextField(labelWithString: "Turn off when battery reaches:"), batteryPopup],
            [NSTextField(labelWithString: "Turn off when battery heats to:"), batteryHeatPopup],
            [NSTextField(labelWithString: "Turn off when chip heats to:"), chipHeatPopup],
            [NSTextField(labelWithString: "Temperature now:"), heatLabel],
            [NSGridCell.emptyContentView, note],
            [NSGridCell.emptyContentView, screenBox],
            [NSGridCell.emptyContentView, loginBox],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.translatesAutoresizingMaskIntoConstraints = false
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Keep Awake Settings"
        window.isReleasedWhenClosed = false
        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        return window
    }

    private func syncSettings() {
        guard settings != nil else { return }
        timePopup.selectItem(withTag: offAfter)
        batteryPopup.selectItem(withTag: batteryLimit)
        batteryHeatPopup.selectItem(withTag: batteryHeatLimit)
        chipHeatPopup.selectItem(withTag: chipHeatLimit)
        screenBox.state = screenOn ? .on : .off
        loginBox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func openSettings() {
        tick()  // Fresh temperatures, also so the window is sized for them.
        if settings == nil { settings = buildSettings() }
        syncSettings()
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    @objc private func openAbout() {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: center,
        ]
        let credits = NSMutableAttributedString(string: "Made by iShivansh\nFree and open source\n\n", attributes: style)
        let profile = "https://github.com/ShivanshPro"
        let links = [
            ("ishivansh.com", "https://ishivansh.com"),
            ("GitHub: ShivanshPro", profile),
            ("Source code", profile + "/keep-awake-mac"),
        ]
        for (title, address) in links {
            var link = style
            link[.link] = URL(string: address)
            credits.append(NSAttributedString(string: title, attributes: link))
            credits.append(NSAttributedString(string: "\n", attributes: style))
        }
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.credits: credits]
        let look = NSImage.SymbolConfiguration(pointSize: 56, weight: .regular).applying(.init(paletteColors: [.systemBrown]))
        if let icon = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Keep Awake")?
            .withSymbolConfiguration(look) { options[.applicationIcon] = icon }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    @objc private func settingsChanged() {
        let minutes = timePopup.selectedTag()
        if minutes != offAfter {
            offAfter = minutes
            restartTimer()  // The new time counts from now.
        }
        batteryLimit = batteryPopup.selectedTag()
        batteryHeatLimit = batteryHeatPopup.selectedTag()
        chipHeatLimit = chipHeatPopup.selectedTag()
        store.set(batteryHeatLimit, forKey: "batteryHeatLimit")
        store.set(chipHeatLimit, forKey: "chipHeatLimit")
        store.set(offAfter, forKey: "offAfter")
        store.set(batteryLimit, forKey: "batteryLimit")
        if let path = lidFlag { try? writeLimit(path) }
        tick()
    }

    // MARK: Lid-closed mode

    /// Runs as root. Restores normal sleep when the flag file is removed, the app
    /// stops for any reason, or the battery falls to the limit stored in the flag file.
    private static func helper(flag: String, pid: Int32) -> String {
        "/usr/bin/pmset -a disablesleep 1 || exit 1; ( while [ -e '\(flag)' ] && ps -p \(pid) -o comm= | grep -q 'KeepAwake'; do "
        + "b=$(/usr/bin/pmset -g batt); case \"$b\" in *'Battery Power'*) "
        + "n=$(echo \"$b\" | grep -Eo '[0-9]+%' | head -1 | tr -d '%'); t=$(head -c 3 '\(flag)' | tr -cd '0-9'); [ \"${n:-100}\" -le \"${t:-10}\" ] && break;; esac; "
        + "sleep 2; done; /usr/bin/pmset -a disablesleep 0 ) </dev/null >/dev/null 2>&1 &"
    }

    private func writeLimit(_ path: String) throws {
        try "\(batteryLimit > 0 ? batteryLimit : 10)".write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func endLid() {
        guard let path = lidFlag else { return }
        try? FileManager.default.removeItem(atPath: path)
        lidFlag = nil
        lidEnding = Date().addingTimeInterval(4)
    }

    @objc private func toggleLid() {
        if lidFlag != nil {
            endLid()
        } else if sleepDisabled() {
            _ = runAdmin("/usr/bin/pmset -a disablesleep 0", "Keep Awake wants to let your Mac sleep normally again.")
        } else {
            if refuseToStart() { return }
            let path = NSTemporaryDirectory() + "keepawake-" + UUID().uuidString
            do { try writeLimit(path) } catch { alert("Could not change the lid setting", error.localizedDescription); return }
            lidFlag = path
            let prompt = "Keep Awake wants to keep your Mac running with the lid closed. Keep it on a hard, open surface, never in a bag."
            if runAdmin(Self.helper(flag: path, pid: getpid()), prompt) {
                lidStarting = Date().addingTimeInterval(5)
                on = true
            } else {
                endLid()
            }
        }
        apply()
    }

    private func runAdmin(_ command: String, _ prompt: String) -> Bool {
        func quote(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let source = "do shell script \"\(quote(command))\" with prompt \"\(quote(prompt))\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        guard let error else { return true }
        if (error[NSAppleScript.errorNumber] as? Int) != -128 {  // -128: the user cancelled.
            alert("Could not change the lid setting", error[NSAppleScript.errorMessage] as? String ?? "")
        }
        return false
    }

    private func alert(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let box = NSAlert()
        box.messageText = title
        box.informativeText = detail
        box.runModal()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
