import AppKit

/// Settings › Wizard: how much of this Mac WizardOS gets (try-wizard#434, switch `VMResources`, off by default:
/// `defaults write org.humanitylabs.wizard.mvp VMResources -bool YES`). Shared Mac (today's sizes), Dedicated Mac
/// (every core but 2, memory minus 4 GB) or the owner's own cores and memory; saved to vm-resources.json, which the Host
/// reads at every VM start, so "Restart Wizard now" lands it. The rules live in Shared/VMResources.swift.
@MainActor
final class WizardVMResourcesSettings: NSObject {
    static let shared = WizardVMResourcesSettings()
    /// Restarts WizardOS on this Mac (AppDelegate.restartLocal).
    var restart: (() -> Void)?

    private typealias R = WizardVMResources
    private var window: NSWindow?
    private var hw = R.Hardware(cores: 2, physical: 8 << 30, manifestMiB: nil, minCPUs: 1, maxCPUs: 2,
                                minMemory: 1 << 30, maxMemory: 8 << 30)
    private var preset: R.Preset = .shared
    private let presets = NSSegmentedControl(labels: R.Preset.allCases.map(\.title), trackingMode: .selectOne,
                                             target: nil, action: nil)
    private let cpuSlider = NSSlider(value: 2, minValue: 1, maxValue: 2, target: nil, action: nil)
    private let memSlider = NSSlider(value: 4, minValue: 1, maxValue: 8, target: nil, action: nil)
    private let cpuValue = NSTextField(labelWithString: "")
    private let memValue = NSTextField(labelWithString: "")
    private let cpuRange = NSTextField(labelWithString: "")
    private let memRange = NSTextField(labelWithString: "")
    private let reason = NSTextField(wrappingLabelWithString: "")
    private let running = NSTextField(wrappingLabelWithString: "")
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let restartButton = NSButton(title: "Restart Wizard now (about 20 seconds)", target: nil, action: nil)

    /// The App menu's "Settings…" (⌘,), only with switch VMResources or RunAlwaysOn (try-wizard#453) on
    /// (or Run 24/7 still on after its switch was turned off, so it can be turned off).
    static func addMenuItem(to menu: NSMenu) {
        guard WizardShared.vmResourcesOn || WizardAlwaysOnSettings.showSection else { return }
        let item = menu.addItem(withTitle: "Settings…", action: #selector(openFromMenu(_:)), keyEquivalent: ",")
        item.target = shared
    }

    @objc func openFromMenu(_ sender: Any?) { show() }

    func show() {
        hw = Self.hardware()
        if window == nil { build() }
        let choice = R.parse(try? Data(contentsOf: WizardShared.vmResourcesFile))
        preset = choice?.preset ?? .shared
        var custom: R.Size?
        if let c = choice?.cpus, let m = choice?.memoryMiB { custom = R.Size(cpus: c, memory: m * R.mib) }
        configureRanges()
        show(R.size(for: preset, custom: custom, hw))
        saveButton.isEnabled = false
        restartButton.isHidden = true
        refreshRunning()
        if WizardAlwaysOnSettings.showSection { WizardAlwaysOnSettings.shared.refresh() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// This Mac, with the framework's bounds as the running Host reported them (host-status.json `vmLimits`).
    static func hardware() -> WizardVMResources.Hardware {
        let status = WizardUpdate.json(WizardShared.statusFile)
        let limits = status["vmLimits"] as? [String: Any] ?? [:]
        let manifest = WizardUpdate.json(WizardShared.osDir.appendingPathComponent("manifest.json"))
        let cores = ProcessInfo.processInfo.processorCount
        let physical = ProcessInfo.processInfo.physicalMemory
        func n(_ k: String) -> UInt64? { (limits[k] as? NSNumber).map { UInt64($0.int64Value) } }
        return WizardVMResources.Hardware(
            cores: cores, physical: physical, manifestMiB: (manifest["memoryMiB"] as? NSNumber)?.intValue,
            minCPUs: (limits["minCPUs"] as? NSNumber)?.intValue ?? 1,
            maxCPUs: (limits["maxCPUs"] as? NSNumber)?.intValue ?? cores,
            minMemory: (n("minMemoryMiB") ?? 128) << 20,
            maxMemory: (n("maxMemoryMiB").map { $0 << 20 }) ?? physical)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Settings"
        w.isReleasedWhenClosed = false

        let heading = NSTextField(labelWithString: "Wizard")
        heading.font = .boldSystemFont(ofSize: 15)
        let intro = NSTextField(wrappingLabelWithString:
            "How much of this Mac WizardOS gets. Pick Dedicated Mac when this Mac is just for your Wizard.")
        intro.textColor = .secondaryLabelColor

        presets.target = self; presets.action = #selector(presetChanged(_:))
        for s in [cpuSlider, memSlider] { s.target = self; s.action = #selector(sliderMoved(_:)); s.isContinuous = true }
        for l in [cpuRange, memRange, running] { l.textColor = .secondaryLabelColor; l.font = .systemFont(ofSize: 11) }
        reason.textColor = .systemOrange
        saveButton.target = self; saveButton.action = #selector(save(_:)); saveButton.keyEquivalent = "\r"
        restartButton.target = self; restartButton.action = #selector(restartNow(_:))

        func row(_ title: String, _ slider: NSSlider, _ value: NSTextField, _ range: NSTextField) -> NSView {
            let label = NSTextField(labelWithString: title)
            label.widthAnchor.constraint(equalToConstant: 70).isActive = true
            value.widthAnchor.constraint(equalToConstant: 70).isActive = true
            slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
            let line = NSStackView(views: [label, slider, value])
            line.orientation = .horizontal
            let col = NSStackView(views: [line, range])
            col.orientation = .vertical; col.alignment = .leading; col.spacing = 2
            return col
        }
        let buttons = NSStackView(views: [restartButton, saveButton])
        buttons.orientation = .horizontal
        var views: [NSView] = [heading]
        if WizardShared.vmResourcesOn {
            views += [intro, presets, row("CPU cores", cpuSlider, cpuValue, cpuRange),
                      row("Memory", memSlider, memValue, memRange), reason, running, buttons]
        }
        // try-wizard#453: Run 24/7 on this Mac, only with switch RunAlwaysOn on (or Run 24/7 still on).
        if WizardAlwaysOnSettings.showSection { views.append(WizardAlwaysOnSettings.shared.section()) }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            intro.widthAnchor.constraint(equalToConstant: 420), reason.widthAnchor.constraint(equalToConstant: 420),
            running.widthAnchor.constraint(equalToConstant: 420)
        ])
        w.contentView = content
        // Room for whichever sections the switches show (both: VM size above Run 24/7).
        w.setContentSize(NSSize(width: 460, height: max(160, stack.fittingSize.height)))
        w.center()
        window = w
    }

    /// The sliders span the Mac's real range; a preset or slider Virtualization would refuse is greyed with why.
    private func configureRanges() {
        let r = R.range(hw)
        cpuSlider.minValue = Double(r.cpus.lowerBound); cpuSlider.maxValue = Double(r.cpus.upperBound)
        cpuSlider.numberOfTickMarks = min(r.cpus.upperBound - r.cpus.lowerBound + 1, 32)
        cpuSlider.allowsTickMarkValuesOnly = cpuSlider.numberOfTickMarks == r.cpus.upperBound - r.cpus.lowerBound + 1
        memSlider.minValue = Double(r.memory.lowerBound / R.gib); memSlider.maxValue = Double(r.memory.upperBound / R.gib)
        cpuRange.stringValue = "\(r.cpus.lowerBound) to \(r.cpus.upperBound) of this Mac's \(hw.cores) cores"
        memRange.stringValue = "\(R.gbText(r.memory.lowerBound)) to \(R.gbText(r.memory.upperBound)) of this Mac's \(R.gbText(hw.physical))"
        var why: [String] = []
        for (i, p) in R.Preset.allCases.enumerated() {
            let refused = R.presetRefusal(p, hw)
            presets.setEnabled(refused == nil, forSegment: i)
            presets.setToolTip(refused, forSegment: i)
            if let refused { why.append("\(p.title): \(refused)") }
        }
        let sliders = R.sliderRefusal(hw)
        cpuSlider.isEnabled = sliders.cpus == nil; cpuSlider.toolTip = sliders.cpus
        memSlider.isEnabled = sliders.memory == nil; memSlider.toolTip = sliders.memory
        why += [sliders.cpus, sliders.memory].compactMap { $0 }
        reason.stringValue = why.joined(separator: "\n")
        reason.isHidden = why.isEmpty
    }

    private func show(_ size: R.Size) {
        presets.selectedSegment = R.Preset.allCases.firstIndex(of: preset) ?? 0
        cpuSlider.integerValue = size.cpus
        memSlider.doubleValue = (size.memoryGiB).rounded(.down)
        labels()
    }

    private func labels() {
        cpuValue.stringValue = "\(cpuSlider.integerValue) cores"
        memValue.stringValue = R.gbText(UInt64(memSlider.integerValue) * R.gib)
    }

    private var chosen: R.Size {
        R.size(for: preset, custom: R.Size(cpus: cpuSlider.integerValue, memory: UInt64(memSlider.integerValue) * R.gib), hw)
    }

    @objc private func presetChanged(_ sender: NSSegmentedControl) {
        preset = R.Preset.allCases[max(0, sender.selectedSegment)]
        if preset != .custom { show(R.size(for: preset, hw)) }
        saveButton.isEnabled = true
    }

    @objc private func sliderMoved(_ sender: NSSlider) {
        preset = .custom
        presets.selectedSegment = R.Preset.allCases.firstIndex(of: .custom) ?? 2
        labels()
        saveButton.isEnabled = true
    }

    @objc private func save(_ sender: Any?) {
        let size = chosen
        if let why = R.refusal(size, hw) { reason.stringValue = why; reason.isHidden = false; return }
        let choice = R.Choice(preset: preset, cpus: preset == .custom ? size.cpus : nil,
                              memoryMiB: preset == .custom ? size.memoryMiB : nil)
        do {
            try R.encode(choice).write(to: WizardShared.vmResourcesFile, options: .atomic)
        } catch {
            reason.stringValue = "Couldn't save: \(error.localizedDescription)"; reason.isHidden = false; return
        }
        saveButton.isEnabled = false
        refreshRunning(saved: size)
    }

    @objc private func restartNow(_ sender: Any?) {
        restartButton.isEnabled = false
        running.stringValue = "Restarting WizardOS with \(chosen.cpus) cores and \(R.gbText(chosen.memory))…"
        restart?()
        window?.close()
    }

    /// What WizardOS runs with now, and the Restart offer when the saved size differs.
    private func refreshRunning(saved: R.Size? = nil) {
        let status = WizardUpdate.json(WizardShared.statusFile)
        let vm = status["vm"] as? [String: Any]
        let isRunning = status["state"] as? String == "running" || status["state"] as? String == "starting"
        var now: R.Size?
        if let c = (vm?["cpus"] as? NSNumber)?.intValue, let m = (vm?["memoryMiB"] as? NSNumber)?.uint64Value {
            now = R.Size(cpus: c, memory: m * R.mib)
        }
        var text = now.map { "Running now: \($0.cpus) cores, \(R.gbText($0.memory))." } ?? ""
        if let why = vm?["refused"] as? String { text += " The saved size was refused (\(why)), so it started as Shared Mac." }
        if let saved {
            let differs = now.map { $0 != saved } ?? true
            if differs && WizardShared.osInstalled {
                text += " Saved: \(saved.cpus) cores, \(R.gbText(saved.memory)) from the next start of WizardOS."
                restartButton.isHidden = !isRunning
                restartButton.isEnabled = true
            } else {
                text += " Saved."
            }
        }
        if !WizardShared.osInstalled { text = "WizardOS isn't installed on this Mac yet; this size is used once it is." }
        running.stringValue = text
    }
}
