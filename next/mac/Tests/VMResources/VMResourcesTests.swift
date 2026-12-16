import XCTest
@testable import WizardVMResources

/// try-wizard#434: Shared / Dedicated Mac presets and the owner's own size for the WizardOS VM.
final class VMResourcesTests: XCTestCase {
    typealias R = WizardVMResources
    let gib: UInt64 = 1 << 30

    /// Virtualization.framework on Apple silicon: 1 CPU minimum, memory from 128 MiB.
    func mac(cores: Int, gb: UInt64, manifest: Int? = 6144) -> R.Hardware {
        R.Hardware(cores: cores, physical: gb << 30, manifestMiB: manifest,
                   minCPUs: 1, maxCPUs: cores, minMemory: 128 << 20, maxMemory: gb << 30)
    }

    /// The Host's formula before #434, copied verbatim, so Shared Mac and the switch off never change.
    func before(_ hw: R.Hardware) -> R.Size {
        let cpus = max(hw.minCPUs, min(4, max(2, hw.cores / 2)))
        let wantMiB = UInt64(hw.manifestMiB ?? 4096)
        let want: UInt64 = hw.physical >= (16 << 30) ? (wantMiB << 20) : (min(wantMiB, 4096) << 20)
        return R.Size(cpus: cpus, memory: min(max(want, hw.minMemory), hw.maxMemory))
    }

    func testSwitchOffAndSharedAreTodaysSizesOnEveryMac() {
        for cores in [4, 8, 10, 12, 24] {
            for gb: UInt64 in [8, 16, 24, 32, 64, 192] {
                for manifest in [nil, 4096, 6144] as [Int?] {
                    let hw = mac(cores: cores, gb: gb, manifest: manifest)
                    XCTAssertEqual(R.shared(hw), before(hw))
                    let off = R.resolve(switchOn: false, choice: R.Choice(preset: .dedicated, cpus: nil, memoryMiB: nil), hw)
                    XCTAssertEqual(off.size, before(hw), "switch off ignores a saved choice")
                    XCTAssertEqual(off.preset, .shared)
                    XCTAssertEqual(R.resolve(switchOn: true, choice: nil, hw).size, before(hw), "fresh install = Shared Mac")
                }
            }
        }
        XCTAssertEqual(R.shared(mac(cores: 10, gb: 32)), R.Size(cpus: 4, memory: 6 * gib))
        XCTAssertEqual(R.shared(mac(cores: 8, gb: 8)), R.Size(cpus: 4, memory: 4 * gib))
    }

    func testDedicatedOnA32GBMacGivesAtLeast8CoresAnd28GiB() {
        let hw = mac(cores: 10, gb: 32)
        let d = R.resolve(switchOn: true, choice: R.Choice(preset: .dedicated, cpus: nil, memoryMiB: nil), hw)
        XCTAssertEqual(d.size, R.Size(cpus: 8, memory: 28 * gib))
        XCTAssertEqual(d.preset, .dedicated)
        XCTAssertNil(d.refused)
        XCTAssertEqual(R.dedicated(mac(cores: 24, gb: 64)), R.Size(cpus: 22, memory: 60 * gib))
    }

    func testDedicatedNeverGoesBelowTheFloorOnASmallMac() {
        let d = R.dedicated(mac(cores: 4, gb: 8))
        XCTAssertEqual(d, R.Size(cpus: 2, memory: 4 * gib))
    }

    func testRangeIsFloorToAllCoresAndPhysicalMinus4GB() {
        let r = R.range(mac(cores: 12, gb: 64))
        XCTAssertEqual(r.cpus, 2...12)
        XCTAssertEqual(r.memory, (4 * gib)...(60 * gib))
    }

    func testRangeStaysInsideWhatVirtualizationAccepts() {
        var hw = mac(cores: 24, gb: 192)
        hw.maxCPUs = 16; hw.maxMemory = 100 * gib
        let r = R.range(hw)
        XCTAssertEqual(r.cpus.upperBound, 16)
        XCTAssertEqual(r.memory.upperBound, 100 * gib)
        XCTAssertEqual(R.dedicated(hw), R.Size(cpus: 16, memory: 100 * gib))
    }

    func testCustomIsClampedIntoTheRangeAndKeptInWholeGiB() {
        let hw = mac(cores: 10, gb: 32)
        let big = R.resolve(switchOn: true, choice: R.Choice(preset: .custom, cpus: 64, memoryMiB: 1 << 20), hw)
        XCTAssertEqual(big.size, R.Size(cpus: 10, memory: 28 * gib))
        let small = R.resolve(switchOn: true, choice: R.Choice(preset: .custom, cpus: 1, memoryMiB: 1024), hw)
        XCTAssertEqual(small.size, R.Size(cpus: 2, memory: 4 * gib))
        let mid = R.resolve(switchOn: true, choice: R.Choice(preset: .custom, cpus: 6, memoryMiB: 12 * 1024 + 300), hw)
        XCTAssertEqual(mid.size, R.Size(cpus: 6, memory: 12 * gib))
        XCTAssertEqual(mid.preset, .custom)
    }

    func testRefusedSizeFallsBackToSharedWithAReason() {
        var hw = mac(cores: 10, gb: 32)
        hw.minCPUs = 12    // a framework that wants more cores than this Mac has
        let out = R.resolve(switchOn: true, choice: R.Choice(preset: .dedicated, cpus: nil, memoryMiB: nil), hw)
        XCTAssertEqual(out.preset, .shared)
        XCTAssertNotNil(out.refused)
        XCTAssertNotNil(R.presetRefusal(.dedicated, hw))
        XCTAssertNotNil(R.refusal(R.Size(cpus: 11, memory: 8 * gib), mac(cores: 10, gb: 32)))
        XCTAssertNotNil(R.refusal(R.Size(cpus: 4, memory: 40 * gib), mac(cores: 10, gb: 32)))
        XCTAssertNil(R.refusal(R.Size(cpus: 4, memory: 8 * gib), mac(cores: 10, gb: 32)))
        XCTAssertNil(R.presetRefusal(.dedicated, mac(cores: 10, gb: 32)))
    }

    func testSlidersSayWhyTheyCantMoveOnAn8GBMac() {
        let why = R.sliderRefusal(mac(cores: 8, gb: 8))
        XCTAssertNil(why.cpus)
        XCTAssertNotNil(why.memory)
        XCTAssertNil(R.sliderRefusal(mac(cores: 8, gb: 16)).memory)
    }

    func testChoiceRoundTripsAndBrokenFilesAreIgnored() {
        let c = R.Choice(preset: .custom, cpus: 6, memoryMiB: 16384)
        XCTAssertEqual(R.parse(R.encode(c)), c)
        XCTAssertEqual(R.parse(R.encode(R.Choice(preset: .dedicated, cpus: nil, memoryMiB: nil)))?.preset, .dedicated)
        XCTAssertNil(R.parse(Data("not json".utf8)))
        XCTAssertNil(R.parse(Data(#"{"preset":"huge"}"#.utf8)))
        XCTAssertNil(R.parse(nil))
    }
}
