import Foundation

/// How much of the Mac WizardOS gets (try-wizard#434, switch `VMResources`, off by default).
///
/// Before this, the Host gave every Mac the same guest: `min(4, max(2, cores/2))` vCPUs and the disk manifest's
/// memory (6 GiB) on 16 GB+ Macs, 4 GiB below; a 64 GB Mac Studio that exists only to run WizardOS still ran it in
/// 6 GB. With the switch on the owner picks a size in Settings › Wizard and the Host uses it from the next VM start:
/// - Shared Mac: today's sizes, unchanged (also what a fresh install gets).
/// - Dedicated Mac: every core but 2 and the Mac's memory minus 4 GB, leaving macOS room for the Host and its helpers.
/// - Custom: the owner's own cores and memory inside the Mac's real range.
/// cpuCount and memorySize are per-boot settings of Virtualization.framework, so nothing on the disk changes, and the
/// guest sizes itself from what it boots with (wizard-zram reads /proc/meminfo; Docker and Runtipi set no limits).
/// Pure logic (no AppKit, no Virtualization) so Tests/VMResources drives it; the Host passes the framework's bounds.
enum WizardVMResources {
    /// The App's defaults key for the switch (`defaults write org.humanitylabs.wizard.mvp VMResources -bool YES`).
    static let switchKey = "VMResources"
    /// The owner's choice, in the Wizard data folder next to host-status.json.
    static let fileName = "vm-resources.json"
    static let gib: UInt64 = 1 << 30
    static let mib: UInt64 = 1 << 20
    /// Memory left to macOS by Dedicated Mac and the most the slider allows to take.
    static let macOSReserve: UInt64 = 4 << 30
    /// Cores left to macOS by Dedicated Mac.
    static let dedicatedSpareCores = 2
    /// The smallest size the owner may pick: today's floor (2 vCPUs, 4 GiB).
    static let floorCPUs = 2
    static let floorMemory: UInt64 = 4 << 30

    enum Preset: String, CaseIterable {
        case shared, dedicated, custom
        var title: String {
            switch self {
            case .shared: return "Shared Mac"
            case .dedicated: return "Dedicated Mac"
            case .custom: return "Custom"
            }
        }
    }

    /// This Mac and what Virtualization.framework accepts on it.
    struct Hardware: Equatable {
        var cores: Int
        var physical: UInt64
        /// The disk manifest's `memoryMiB` (nil: an old disk without it).
        var manifestMiB: Int?
        var minCPUs: Int
        var maxCPUs: Int
        var minMemory: UInt64
        var maxMemory: UInt64
    }

    struct Size: Equatable {
        var cpus: Int
        var memory: UInt64
        var memoryMiB: UInt64 { memory / WizardVMResources.mib }
        var memoryGiB: Double { Double(memory) / Double(WizardVMResources.gib) }
    }

    /// What the owner saved.
    struct Choice: Equatable {
        var preset: Preset
        var cpus: Int?
        var memoryMiB: UInt64?
    }

    /// Today's sizes, byte for byte the Host's formula before #434 (the switch off and the Shared Mac preset).
    static func shared(_ hw: Hardware) -> Size {
        let cpus = max(hw.minCPUs, min(4, max(2, hw.cores / 2)))
        let wantMiB = UInt64(hw.manifestMiB ?? 4096)
        let want: UInt64 = hw.physical >= (16 << 30) ? (wantMiB << 20) : (min(wantMiB, 4096) << 20)
        return Size(cpus: cpus, memory: min(max(want, hw.minMemory), hw.maxMemory))
    }

    /// Every core but 2 and physical memory minus 4 GB, inside the range.
    static func dedicated(_ hw: Hardware) -> Size {
        let r = range(hw)
        let cpus = min(max(hw.cores - dedicatedSpareCores, r.cpus.lowerBound), r.cpus.upperBound)
        let mem = hw.physical > macOSReserve ? hw.physical - macOSReserve : 0
        return Size(cpus: cpus, memory: min(max(wholeGiB(mem), r.memory.lowerBound), r.memory.upperBound))
    }

    /// What the sliders offer: today's floor up to all cores and physical memory minus 4 GB, and never outside what
    /// Virtualization.framework accepts. Memory moves in whole GiB.
    static func range(_ hw: Hardware) -> (cpus: ClosedRange<Int>, memory: ClosedRange<UInt64>) {
        let cpuHigh = max(1, min(hw.cores, hw.maxCPUs))
        let cpuLow = min(max(floorCPUs, hw.minCPUs), cpuHigh)
        let roomy = hw.physical > macOSReserve ? hw.physical - macOSReserve : 0
        let memHigh = max(wholeGiB(min(roomy, hw.maxMemory)), min(floorMemory, wholeGiB(hw.maxMemory)))
        let memLow = min(max(floorMemory, roundUpGiB(hw.minMemory)), memHigh)
        return (cpuLow...cpuHigh, memLow...memHigh)
    }

    static func size(for preset: Preset, custom: Size? = nil, _ hw: Hardware) -> Size {
        switch preset {
        case .shared: return shared(hw)
        case .dedicated: return dedicated(hw)
        case .custom: return clamp(custom ?? shared(hw), hw)
        }
    }

    static func clamp(_ s: Size, _ hw: Hardware) -> Size {
        let r = range(hw)
        return Size(cpus: min(max(s.cpus, r.cpus.lowerBound), r.cpus.upperBound),
                    memory: min(max(wholeGiB(s.memory), r.memory.lowerBound), r.memory.upperBound))
    }

    /// Why Virtualization.framework (or this Mac) would refuse this size, in words for the owner; nil = it boots.
    static func refusal(_ s: Size, _ hw: Hardware) -> String? {
        if s.cpus < hw.minCPUs { return "Virtualization needs at least \(hw.minCPUs) cores for WizardOS." }
        if s.cpus > hw.maxCPUs { return "Virtualization allows at most \(hw.maxCPUs) cores on this Mac." }
        if s.cpus > hw.cores { return "This Mac has \(hw.cores) cores." }
        if s.memory < hw.minMemory { return "Virtualization needs at least \(gbText(hw.minMemory)) for WizardOS." }
        if s.memory > hw.maxMemory { return "Virtualization allows at most \(gbText(hw.maxMemory)) on this Mac." }
        if s.memory > hw.physical { return "This Mac has \(gbText(hw.physical)) of memory." }
        if s.memory % mib != 0 { return "Memory must be a whole number of megabytes." }
        return nil
    }

    /// Why a preset can't be used on this Mac (greyed with this reason), or nil.
    static func presetRefusal(_ preset: Preset, _ hw: Hardware) -> String? { refusal(size(for: preset, hw), hw) }

    /// The sliders can't move when the range is a single value; this says why.
    static func sliderRefusal(_ hw: Hardware) -> (cpus: String?, memory: String?) {
        let r = range(hw)
        let cpu = r.cpus.lowerBound == r.cpus.upperBound
            ? "Virtualization allows only \(r.cpus.lowerBound) cores on this Mac." : nil
        let mem = r.memory.lowerBound == r.memory.upperBound
            ? "This Mac has \(gbText(hw.physical)): WizardOS needs \(gbText(floorMemory)) and macOS keeps \(gbText(macOSReserve))." : nil
        return (cpu, mem)
    }

    /// What the Host boots with. Switch off, no file, a broken file or a refused size: today's sizes.
    static func resolve(switchOn: Bool, choice: Choice?, _ hw: Hardware) -> (size: Size, preset: Preset, refused: String?) {
        guard switchOn, let choice else { return (shared(hw), .shared, nil) }
        var custom: Size?
        if let c = choice.cpus, let m = choice.memoryMiB { custom = Size(cpus: c, memory: m * mib) }
        let s = size(for: choice.preset, custom: custom, hw)
        if let why = refusal(s, hw) { return (shared(hw), .shared, why) }
        return (s, choice.preset, nil)
    }

    static func parse(_ data: Data?) -> Choice? {
        guard let data, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let p = (o["preset"] as? String).flatMap(Preset.init(rawValue:)) else { return nil }
        return Choice(preset: p, cpus: (o["cpus"] as? NSNumber)?.intValue,
                      memoryMiB: (o["memoryMiB"] as? NSNumber).map { UInt64($0.int64Value) })
    }

    static func encode(_ c: Choice) -> Data {
        var o: [String: Any] = ["preset": c.preset.rawValue, "issue": "humanitylabs-org/try-wizard#434"]
        if let v = c.cpus { o["cpus"] = v }
        if let v = c.memoryMiB { o["memoryMiB"] = v }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    static func gbText(_ bytes: UInt64) -> String {
        let g = Double(bytes) / Double(gib)
        return g == g.rounded() ? "\(Int(g)) GB" : String(format: "%.1f GB", g)
    }

    static func wholeGiB(_ bytes: UInt64) -> UInt64 { bytes / gib * gib }
    static func roundUpGiB(_ bytes: UInt64) -> UInt64 { (bytes + gib - 1) / gib * gib }
}
