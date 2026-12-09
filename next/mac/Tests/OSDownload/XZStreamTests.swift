import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import WizardOSDownload

/// try-wizard#339: the disk decodes on every core and comes out byte for byte the same.
final class XZStreamTests: XCTestCase {
    /// Multi-block xz from the same liblzma (`lzma_stream_encoder_mt`, small blocks), like `xz -T0` writes the disk.
    func encode(_ data: Data, blockSize: UInt64 = 256 << 10) throws -> Data {
        var handle: UnsafeMutableRawPointer?
        for p in WizardXZ.libraryPaths { if let h = dlopen(p, RTLD_NOW) { handle = h; break } }
        guard let h = handle, let encSym = dlsym(h, "lzma_stream_encoder_mt"), let codeSym = dlsym(h, "lzma_code"),
              let endSym = dlsym(h, "lzma_end") else { throw XCTSkip("no liblzma encoder here") }
        typealias Enc = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer) -> Int32
        typealias Code = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
        typealias End = @convention(c) (UnsafeMutableRawPointer) -> Void
        let strm = calloc(1, 256)!, mt = calloc(1, 256)!
        defer { unsafeBitCast(endSym, to: End.self)(strm); free(strm); free(mt) }
        mt.storeBytes(of: UInt32(4), toByteOffset: 4, as: UInt32.self)          // threads
        mt.storeBytes(of: blockSize, toByteOffset: 8, as: UInt64.self)          // block_size
        mt.storeBytes(of: UInt32(1), toByteOffset: 20, as: UInt32.self)         // preset
        mt.storeBytes(of: Int32(4), toByteOffset: 32, as: Int32.self)           // LZMA_CHECK_CRC64
        XCTAssertEqual(unsafeBitCast(encSym, to: Enc.self)(strm, mt), 0)
        let code = unsafeBitCast(codeSym, to: Code.self)
        var out = Data(); var buf = [UInt8](repeating: 0, count: 1 << 20)
        try data.withUnsafeBytes { inp in
            strm.storeBytes(of: inp.baseAddress!, toByteOffset: 0, as: UnsafeRawPointer.self)
            strm.storeBytes(of: inp.count, toByteOffset: 8, as: Int.self)
            while true {
                let ret: Int32 = buf.withUnsafeMutableBytes { b in
                    strm.storeBytes(of: b.baseAddress!, toByteOffset: 24, as: UnsafeMutableRawPointer.self)
                    strm.storeBytes(of: b.count, toByteOffset: 32, as: Int.self)
                    let r = code(strm, 3)   // LZMA_FINISH
                    let left = strm.load(fromByteOffset: 32, as: Int.self)
                    out.append(contentsOf: b.prefix(b.count - left))
                    return r
                }
                if ret == 1 { break }
                guard ret == 0 else { throw WizardXZ.Failure(code: ret) }
            }
        }
        return out
    }

    func sample(_ n: Int) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { b in
            var x: UInt32 = 2463534242
            for i in 0..<n {
                // Text-like runs, zero runs (holes in a disk image) and noise.
                if (i / 65536) % 3 == 1 { b[i] = 0; continue }
                x ^= x << 13; x ^= x >> 17; x ^= x << 5
                b[i] = (i / 4096) % 2 == 0 ? UInt8(97 + x % 8) : UInt8(truncatingIfNeeded: x)
            }
        }
        return d
    }

    func decodeAll(_ xz: WizardXZ, _ archive: Data, piece: Int) throws -> Data {
        var out = Data()
        var i = 0
        while i < archive.count {
            let j = min(archive.count, i + piece)
            try xz.decode(archive.subdata(in: i..<j)) { out.append(contentsOf: $0) }
            i = j
        }
        try xz.finish { out.append(contentsOf: $0) }
        return out
    }

    func decoder() throws -> WizardXZ {
        guard let xz = WizardXZ(threads: 4, outputSize: 64 << 10) else { throw XCTSkip("this liblzma has no threaded decoder") }
        return xz
    }

    func testDecodesManyBlocksOnThreadsByteForByte() throws {
        let data = sample(6 << 20)
        let archive = try encode(data)
        XCTAssertLessThan(archive.count, data.count)
        for piece in [1 << 10, 8 << 20] {   // tiny reads and the installer's 8 MiB reads
            let xz = try decoder()
            XCTAssertGreaterThan(xz.threads, 1)
            XCTAssertEqual(try decodeAll(xz, archive, piece: piece), data)
            XCTAssertTrue(xz.finished)
        }
    }

    func testTwoStreamsBackToBackDecodeLikeXZ() throws {
        let a = sample(1 << 20), b = sample(700_000)
        let xz = try decoder()
        XCTAssertEqual(try decodeAll(xz, try encode(a) + encode(b), piece: 100_000), a + b)
    }

    func testDamagedDataFails() throws {
        var archive = try encode(sample(2 << 20))
        archive[archive.count / 2] ^= 0xff
        let xz = try decoder()
        XCTAssertThrowsError(try decodeAll(xz, archive, piece: 1 << 20))
    }

    func testShortFileFailsAtTheEnd() throws {
        let archive = try encode(sample(2 << 20))
        let xz = try decoder()
        XCTAssertThrowsError(try decodeAll(xz, archive.prefix(archive.count - 100), piece: 1 << 20)) { e in
            XCTAssertTrue("\(e)".contains("xz"), "\(e)")
        }
    }

    func testNotXZFails() throws {
        let xz = try decoder()
        XCTAssertThrowsError(try decodeAll(xz, Data("this is a plain tar, not xz".utf8), piece: 1 << 20))
    }

    func testNoLibraryMeansNoDecoder() {
        XCTAssertNil(WizardXZ(libraries: ["/nonexistent/liblzma.dylib"]))
        XCTAssertNil(WizardXZ(threads: 0))
    }

    func testMemoryLimitIsBounded() {
        let m = WizardXZ.defaultMemoryLimit()
        XCTAssertGreaterThanOrEqual(m, 256 << 20)
        XCTAssertLessThanOrEqual(m, 2 << 30)
    }

    #if os(macOS)
    /// The library every Mac has: the installer's fast path must be there on macOS.
    func testMacOSHasAThreadedDecoder() throws {
        let xz = WizardXZ()
        XCTAssertNotNil(xz, "macOS /usr/lib/liblzma.5.dylib has no lzma_stream_decoder_mt")
        XCTAssertEqual(xz?.threads, min(ProcessInfo.processInfo.activeProcessorCount, 64))
    }
    #endif
}
