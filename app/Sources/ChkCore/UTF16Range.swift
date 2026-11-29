import Foundation

/// A range in UTF-16 code units, the unit of Accessibility ranges (`CFRange`) and `NSString`.
public struct UTF16Range: Sendable, Equatable {
    public var location: Int
    public var length: Int
    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
    public var end: Int { location + length }
}
