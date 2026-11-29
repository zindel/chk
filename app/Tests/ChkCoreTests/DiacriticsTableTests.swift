import CoreML
import Foundation
import Testing

@testable import ChkCore

@Suite struct DiacriticsTableTests {
    func valid() -> DiacriticsTable { makeTable(copyAccented: true) }

    @Test func aValidTablePasses() throws { try valid().validate() }

    @Test func inconsistentTablesAreRejected() {
        var t = valid()
        t.emit.removeLast()
        #expect(throws: DiacriticsError.self) { try t.validate() }  // emit shorter than chars
        t = valid()
        t.emit[2] = ["a", "b"]
        #expect(throws: DiacriticsError.self) { try t.validate() }  // not 4 classes
        t = valid()
        t.allowed[4] = [0, 4]
        #expect(throws: DiacriticsError.self) { try t.validate() }  // class 4 does not exist
        t = valid()
        t.ownClass[4] = 7
        #expect(throws: DiacriticsError.self) { try t.validate() }
        t = valid()
        t.unkId = 99
        #expect(throws: DiacriticsError.self) { try t.validate() }  // unk outside the vocabulary
        t = valid()
        t.stride = t.window + 1
        #expect(throws: DiacriticsError.self) { try t.validate() }  // a gap between windows
        t = valid()
        t.margin = t.window / 2
        #expect(throws: DiacriticsError.self) { try t.validate() }  // margins swallow the window
    }

    @Test func computeUnitNames() {
        #expect(DiacriticsEngine.computeUnits(named: "cpu") == .cpuOnly)
        #expect(DiacriticsEngine.computeUnits(named: "cpu+gpu") == .cpuAndGPU)
        #expect(DiacriticsEngine.computeUnits(named: "all") == .all)
        #expect(DiacriticsEngine.computeUnits(named: "gpu") == nil)
    }
}

@Suite struct CoreMLOutputReadingTests {
    /// A [1, 3, 4] array whose rows are padded to 8 values (strides [24, 8, 1]), as the runtime may
    /// return it; row i, class c holds 10 * i + c.
    func padded<T: Numeric>(_ type: T.Type, _ dataType: MLMultiArrayDataType, shape: [Int] = [1, 3, 4]) throws -> MLMultiArray {
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: 24)
        buffer.initialize(repeating: 99, count: 24)  // padding values must never be read
        for i in 0..<3 { for c in 0..<4 { buffer[i * 8 + c] = T(exactly: 10 * i + c)! } }
        return try MLMultiArray(
            dataPointer: buffer, shape: shape.map { NSNumber(value: $0) }, dataType: dataType,
            strides: [24, 8, 1], deallocator: { $0.deallocate() })
    }

    @Test func float16WithPaddedRowsReadsOnlyTheValues() throws {
        let out = try CoreMLLogitsSource.read(try padded(Float16.self, .float16), positions: 3)
        #expect(out == [0, 1, 2, 3, 10, 11, 12, 13, 20, 21, 22, 23])
    }

    @Test func float32AndFewerPositionsThanRows() throws {
        let out = try CoreMLLogitsSource.read(try padded(Float.self, .float32), positions: 2)
        #expect(out == [0, 1, 2, 3, 10, 11, 12, 13])
    }

    @Test func wrongShapeOrTypeThrows() throws {
        #expect(throws: DiacriticsError.self) { try CoreMLLogitsSource.read(try padded(Float.self, .float32), positions: 4) }  // more than rows
        #expect(throws: DiacriticsError.self) {
            try CoreMLLogitsSource.read(try padded(Float.self, .float32, shape: [1, 3, 3]), positions: 3)  // 3 classes
        }
        #expect(throws: DiacriticsError.self) { try CoreMLLogitsSource.read(try padded(Int32.self, .int32), positions: 3) }
    }
}
