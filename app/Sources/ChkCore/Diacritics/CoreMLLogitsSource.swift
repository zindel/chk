import CoreML
import Foundation

/// Runs the exported tagger: inputs `ids` and (models with the dictionary feature) `feat`, both int32
/// `[1, window]` (PAD / 0 padded), output `logits` `[1, window, 4]`. One prediction per window.
// `MLModel` is not annotated Sendable but its `prediction(from:)` may be called from any thread
// (Apple documents it as thread-safe); every other member is an immutable value.
public final class CoreMLLogitsSource: DiacriticsLogitsSource, @unchecked Sendable {
    private let model: MLModel
    private let window: Int
    private let padId: Int32
    private let usesFeatures: Bool

    public init(modelURL: URL, window: Int, padId: Int, usesFeatures: Bool, computeUnits: MLComputeUnits) throws {
        self.usesFeatures = usesFeatures
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: modelURL, configuration: config)
        self.window = window
        self.padId = Int32(padId)
    }

    private func input(_ values: [Int32], pad: Int32) throws -> MLMultiArray {
        let input = try MLMultiArray(shape: [1, NSNumber(value: window)], dataType: .int32)
        let ptr = input.dataPointer.bindMemory(to: Int32.self, capacity: window)
        for i in 0..<window { ptr[i] = i < values.count ? values[i] : pad }
        return input
    }

    public func logits(for windows: [[Int32]], features: [[Int32]]) throws -> [[Float]] {
        try zip(windows, features).map { ids, feats in
            var inputs = ["ids": try input(ids, pad: padId)]
            if usesFeatures { inputs["feat"] = try input(feats, pad: 0) }
            let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
            guard let arr = out.featureValue(for: "logits")?.multiArrayValue else {
                throw DiacriticsError.badModelOutput("missing or not a multi-array")
            }
            return try Self.read(arr, positions: ids.count)
        }
    }

    /// Reads `[1, >= positions, 4]` honouring the array's strides (the runtime may pad rows) and its
    /// dtype (float32 or float16; anything else is an error, not a guess).
    static func read(_ arr: MLMultiArray, positions: Int) throws -> [Float] {
        let k = DiacriticsTable.classCount
        let shape = arr.shape.map(\.intValue)
        guard shape.count == 3, shape[0] == 1, shape[1] >= positions, shape[2] == k else {
            throw DiacriticsError.badModelOutput("shape \(shape), expected [1, >= \(positions), \(k)]")
        }
        let s1 = arr.strides[1].intValue
        let s2 = arr.strides[2].intValue
        var out = [Float](repeating: 0, count: positions * k)
        switch arr.dataType {
        case .float16:
            let p = arr.dataPointer.bindMemory(to: Float16.self, capacity: arr.count)
            for i in 0..<positions { for c in 0..<k { out[i * k + c] = Float(p[i * s1 + c * s2]) } }
        case .float32:
            let p = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
            for i in 0..<positions { for c in 0..<k { out[i * k + c] = p[i * s1 + c * s2] } }
        default:
            throw DiacriticsError.badModelOutput("unsupported data type \(arr.dataType.rawValue)")
        }
        return out
    }
}

public enum DiacriticsError: Error, CustomStringConvertible {
    case badModelOutput(String)
    case modelNotFound(String)
    case badDictionary(String)
    case badTable(String)
    case badComputeUnits(String)

    public var description: String {
        switch self {
        case .badModelOutput(let s): return "Core ML output 'logits': \(s)"
        case .modelNotFound(let s): return s
        case .badDictionary(let s): return "diacritics dictionary: \(s)"
        case .badTable(let s): return "diacritics.json: \(s)"
        case .badComputeUnits(let s): return "unknown compute units '\(s)' (use all, cpu, cpu+gpu or cpu+ane)"
        }
    }
}
