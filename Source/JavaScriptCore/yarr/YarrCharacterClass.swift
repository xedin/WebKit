// Copyright (C) 2009-2023 Apple Inc. All rights reserved.
// Copyright (C) 2010 Peter Varga (pvarga@inf.u-szeged.hu), University of Szeged
// Copyright (C) 2025 Tetsuharu Ohzeki <tetsuharu.ohzeki@gmail.com>.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
// 1. Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY APPLE INC. ``AS IS'' AND ANY
// EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR
// CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
// EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
// PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
// PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
// OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

internal import CxxStdlib
internal import JSCSwiftBoundary

// MARK: - Character classes

struct CharacterRange: Equatable {
    var begin: UInt32
    var end: UInt32

    init(_ begin: UInt32, _ end: UInt32) {
        self.begin = begin
        self.end = end
    }
}

// The values of the C++ CharacterClassWidths, which YarrPattern.cpp static_asserts.
struct CharacterClassWidths: OptionSet {
    let rawValue: UInt8

    static let hasBMPChars = CharacterClassWidths(rawValue: 1)
    static let hasNonBMPChars = CharacterClassWidths(rawValue: 2)
    static let hasBothBMPAndNonBMP: CharacterClassWidths = [.hasBMPChars, .hasNonBMPChars]
}

// The classes every pattern shares, each built on its first use as the generated tables (RegExpJitTables.h) build it.
enum SharedCharacterClass: CaseIterable {
    case anyCharacter
    case newline
    case digits
    case spaces
    case wordchar
    case wordUnicodeIgnoreCaseChar
    case nondigits
    case nonspaces
    case nonwordchar
    case nonwordUnicodeIgnoreCaseChar

    // The C++ name of the class, which is how a table crosses the boundary.
    var cxxClass: JSC.Yarr.YarrSharedCharacterClass {
        switch self {
        case .anyCharacter: .AnyCharacter
        case .newline: .Newline
        case .digits: .Digits
        case .spaces: .Spaces
        case .wordchar: .Wordchar
        case .wordUnicodeIgnoreCaseChar: .WordUnicodeIgnoreCaseChar
        case .nondigits: .Nondigits
        case .nonspaces: .Nonspaces
        case .nonwordchar: .Nonwordchar
        case .nonwordUnicodeIgnoreCaseChar: .NonwordUnicodeIgnoreCaseChar
        }
    }

    var dumpName: String {
        switch self {
        case .anyCharacter: "<any character>"
        case .newline: "<newline>"
        case .digits: "<digits>"
        case .spaces: "<whitespace>"
        case .wordchar: "<word>"
        case .wordUnicodeIgnoreCaseChar: "<unicode word ignore case>"
        case .nondigits: "<non-digits>"
        case .nonspaces: "<non-whitespace>"
        case .nonwordchar: "<non-word>"
        case .nonwordUnicodeIgnoreCaseChar: "<unicode non-word ignore case>"
        }
    }

    var characterClass: CharacterClass {
        switch self {
        case .anyCharacter: sharedAnyCharacterClass.characterClass
        case .newline: sharedNewlineCharacterClass.characterClass
        case .digits: sharedDigitsCharacterClass.characterClass
        case .spaces: sharedSpacesCharacterClass.characterClass
        case .wordchar: sharedWordcharCharacterClass.characterClass
        case .wordUnicodeIgnoreCaseChar: sharedWordUnicodeIgnoreCaseCharCharacterClass.characterClass
        case .nondigits: sharedNondigitsCharacterClass.characterClass
        case .nonspaces: sharedNonspacesCharacterClass.characterClass
        case .nonwordchar: sharedNonwordcharCharacterClass.characterClass
        case .nonwordUnicodeIgnoreCaseChar: sharedNonwordUnicodeIgnoreCaseCharCharacterClass.characterClass
        }
    }

    // The class's lists, from its own pool, which lives as long as the process.
    var view: CharacterClassView {
        @_lifetime(immortal)
        get {
            switch self {
            case .anyCharacter: sharedAnyCharacterClass.view
            case .newline: sharedNewlineCharacterClass.view
            case .digits: sharedDigitsCharacterClass.view
            case .spaces: sharedSpacesCharacterClass.view
            case .wordchar: sharedWordcharCharacterClass.view
            case .wordUnicodeIgnoreCaseChar: sharedWordUnicodeIgnoreCaseCharCharacterClass.view
            case .nondigits: sharedNondigitsCharacterClass.view
            case .nonspaces: sharedNonspacesCharacterClass.view
            case .nonwordchar: sharedNonwordcharCharacterClass.view
            case .nonwordUnicodeIgnoreCaseChar: sharedNonwordUnicodeIgnoreCaseCharCharacterClass.view
            }
        }
    }
}

// A run of entries in one of a class pool's lists.
struct CharacterClassSlice: BitwiseCopyable {
    var start: Int32 = 0
    var length: Int32 = 0

    var count: Int { Int(length) }
    var isEmpty: Bool { length == 0 }
    var range: Range<Int> { Int(start)..<Int(start) + Int(length) }
}

// All CharacterClass instances have to have the full set of matches and ranges,
// they may have an optional `table` for faster lookups (which must match the
// specified matches and ranges)
// A class's lists are runs of its pool's (the pattern's, or the shared classes' for a shared class).
struct CharacterClass: BitwiseCopyable {
    static let latin1TableSize = 256

    var strings = CharacterClassSlice()
    var matches8 = CharacterClassSlice()
    var ranges8 = CharacterClassSlice()
    var matches32 = CharacterClassSlice()
    var ranges32 = CharacterClassSlice()
    // One byte per Latin-1 character, nonzero for those in the class.
    var latin1Table: CharacterClassSlice?
    // The shared class whose generated table of the BMP this class's table is.
    var table: SharedCharacterClass?
    var characterWidths: CharacterClassWidths = []
    var tableInverted = false
    var anyCharacter = false
    var inCanonicalForm = false
    // The shared class this is, whose own pool holds its lists.
    var sharedClass: SharedCharacterClass?

    var hasNonBMPCharacters: Bool { characterWidths.contains(.hasNonBMPChars) }
    var hasOneCharacterSize: Bool { characterWidths == .hasBMPChars || characterWidths == .hasNonBMPChars }
    var hasOnlyBMPCharacters: Bool { characterWidths == .hasBMPChars }
    var hasOnlyNonBMPCharacters: Bool { characterWidths == .hasNonBMPChars }
    var hasStrings: Bool { !strings.isEmpty }
    var hasSingleCharacters: Bool { !matches8.isEmpty || !ranges8.isEmpty || !matches32.isEmpty || !ranges32.isEmpty }
}

// The lists of a set of classes, each class a run of each list.
struct CharacterClassPool: ~Copyable {
    private(set) var matches = UniqueArray<UInt32>()
    private(set) var ranges = UniqueArray<CharacterRange>()
    private(set) var strings = UniqueArray<CharacterClassSlice>()
    private(set) var stringCharacters = UniqueArray<UInt32>()
    private(set) var latin1Tables = UniqueArray<UInt8>()

    mutating func removeAll() {
        matches.removeAll()
        ranges.removeAll()
        strings.removeAll()
        stringCharacters.removeAll()
        latin1Tables.removeAll()
    }

    var capacityBytes: Int {
        matches.capacity * MemoryLayout<UInt32>.stride
            + ranges.capacity * MemoryLayout<CharacterRange>.stride
            + strings.capacity * MemoryLayout<CharacterClassSlice>.stride
            + stringCharacters.capacity * MemoryLayout<UInt32>.stride
            + latin1Tables.capacity
    }

    // Each append grows its list once, by the whole run, and writes the run in place.
    mutating func appendMatches(_ source: [UInt32]) -> CharacterClassSlice {
        appendMatches(source.span)
    }

    mutating func appendMatches(_ source: Span<UInt32>) -> CharacterClassSlice {
        let slice = CharacterClassSlice(start: Int32(matches.count), length: Int32(source.count))
        matches.append(copying: source)
        return slice
    }

    mutating func appendRanges(_ source: [CharacterRange]) -> CharacterClassSlice {
        appendRanges(source.span)
    }

    mutating func appendRanges(_ source: Span<CharacterRange>) -> CharacterClassSlice {
        let slice = CharacterClassSlice(start: Int32(ranges.count), length: Int32(source.count))
        ranges.append(copying: source)
        return slice
    }

    // Appends the ranges `wordPairs` holds as a begin and an end each.
    mutating func appendRanges(wordPairs: Span<UInt32>) -> CharacterClassSlice {
        let count = wordPairs.count / 2
        let slice = CharacterClassSlice(start: Int32(ranges.count), length: Int32(count))
        ranges.append(addingCount: count) { output in
            for index in 0..<count {
                output.append(CharacterRange(wordPairs[2 * index], wordPairs[2 * index + 1]))
            }
        }
        return slice
    }

    // Starts the class's strings; each appendString() adds one to the run this returns.
    fileprivate func beginStrings() -> CharacterClassSlice {
        CharacterClassSlice(start: Int32(strings.count), length: 0)
    }

    private mutating func appendString(_ characters: Span<UInt32>, to slice: inout CharacterClassSlice) {
        strings.append(CharacterClassSlice(start: Int32(stringCharacters.count), length: Int32(characters.count)))
        stringCharacters.append(copying: characters)
        slice.length += 1
    }

    mutating func appendStrings(_ source: [[UInt32]]) -> CharacterClassSlice {
        var slice = beginStrings()
        for string in source {
            appendString(string.span, to: &slice)
        }
        return slice
    }

    // A Latin-1 table built in place from a class's 8-bit matches and ranges: one byte per character, 1 in the class.
    mutating func appendLatin1Table(matches: Span<UInt32>, ranges: Span<CharacterRange>) -> CharacterClassSlice {
        let start = latin1Tables.count
        let size = CharacterClass.latin1TableSize
        latin1Tables.append(addingCount: size) { $0.append(repeating: 0, count: size) }
        for index in matches.indices {
            latin1Tables[start + Int(matches[index])] = 1
        }
        for index in ranges.indices {
            for ch in ranges[index].begin...ranges[index].end {
                latin1Tables[start + Int(ch)] = 1
            }
        }
        return CharacterClassSlice(start: Int32(start), length: Int32(size))
    }
}

// A class's lists, borrowed from its pool.
struct CharacterClassView: ~Escapable {
    let descriptor: CharacterClass
    let matches8: Span<UInt32>
    let ranges8: Span<CharacterRange>
    let matches32: Span<UInt32>
    let ranges32: Span<CharacterRange>
    let latin1Table: Span<UInt8>
    private let stringSlices: Span<CharacterClassSlice>
    private let stringCharacters: Span<UInt32>

    // `@inline(__always)`, for speed in optimized builds: with `@inline(always)` the JIT's class generators destroy
    // each view out of line, and with no attribute the views of the pattern's own classes are built by a call.
    @_lifetime(borrow pool)
    @inline(__always)
    init(_ descriptor: CharacterClass, in pool: borrowing CharacterClassPool) {
        self.descriptor = descriptor
        matches8 = pool.matches.span.extracting(descriptor.matches8.range)
        ranges8 = pool.ranges.span.extracting(descriptor.ranges8.range)
        matches32 = pool.matches.span.extracting(descriptor.matches32.range)
        ranges32 = pool.ranges.span.extracting(descriptor.ranges32.range)
        latin1Table = pool.latin1Tables.span.extracting((descriptor.latin1Table ?? CharacterClassSlice()).range)
        stringSlices = pool.strings.span.extracting(descriptor.strings.range)
        stringCharacters = pool.stringCharacters.span
    }

    private var stringCount: Int { stringSlices.count }

    @_lifetime(copy self)
    func string(_ index: Int) -> Span<UInt32> {
        stringCharacters.extracting(stringSlices[index].range)
    }

    private func stringArray(_ index: Int) -> [UInt32] {
        let string = string(index)
        return (0..<string.count).map { string[$0] }
    }

    var stringArrays: [[UInt32]] { (0..<stringCount).map { stringArray($0) } }

    var anyCharacter: Bool { descriptor.anyCharacter }
    var table: SharedCharacterClass? { descriptor.table }
    var hasLatin1Table: Bool { descriptor.latin1Table != nil }
    var hasStrings: Bool { descriptor.hasStrings }
    var hasNonBMPCharacters: Bool { descriptor.hasNonBMPCharacters }
    var hasOnlyNonBMPCharacters: Bool { descriptor.hasOnlyNonBMPCharacters }
}

// A code point c < limit is in the class iff bit (c & 63) of words[wordIndices[c >> 6]] is set.
struct CharacterClassBitTable: Equatable {
    // YarrPattern.h's CharacterClassBitTable::wordShift and maxLimit, static_asserted in YarrPattern.cpp.
    static let wordShift: UInt32 = 6
    static let maxLimit: UInt32 = 0x20000

    let wordIndices: [UInt16]
    let words: [UInt64]

    var limit: UInt32 { UInt32(wordIndices.count) << Self.wordShift }

    init(_ characterClass: borrowing CharacterClassView) {
        var bits = [UInt64](repeating: 0, count: Int(Self.maxLimit >> Self.wordShift))

        for index in characterClass.matches8.indices {
            Self.setBits(from: characterClass.matches8[index], through: characterClass.matches8[index], in: &bits)
        }
        for index in characterClass.ranges8.indices {
            Self.setBits(from: characterClass.ranges8[index].begin, through: characterClass.ranges8[index].end, in: &bits)
        }
        for index in characterClass.matches32.indices {
            Self.setBits(from: characterClass.matches32[index], through: characterClass.matches32[index], in: &bits)
        }
        for index in characterClass.ranges32.indices {
            Self.setBits(from: characterClass.ranges32[index].begin, through: characterClass.ranges32[index].end, in: &bits)
        }
        while bits.last == 0 {
            bits.removeLast()
        }

        let uniqueWords = Set(bits).sorted()
        let wordIndex = Dictionary(uniqueKeysWithValues: uniqueWords.enumerated().map { ($1, UInt16($0)) })
        wordIndices = bits.map { bit in
            guard let index = wordIndex[bit] else {
                preconditionFailure()
            }
            return index
        }
        words = uniqueWords
    }

    private static func setBits(from begin: UInt32, through end: UInt32, in bits: inout [UInt64]) {
        guard begin < maxLimit else {
            return
        }
        let bitsPerWord: UInt32 = 1 << wordShift
        let end = min(end, maxLimit - 1)
        let firstWord = begin >> wordShift
        let lastWord = end >> wordShift
        for word in firstWord...lastWord {
            var mask = UInt64.max
            if word == firstWord {
                mask &= .max << (begin % bitsPerWord)
            }
            if word == lastWord {
                mask &= .max >> (bitsPerWord - 1 - end % bitsPerWord)
            }
            bits[Int(word)] |= mask
        }
    }
}

// A term's class: one of the shared ones, or one of the pattern's own, by its index in `characterClasses`.
enum CharacterClassReference: Hashable {
    case shared(SharedCharacterClass)
    case user(Int)
}

// A shared class in a pool of its own, built on its first use as RegExpJitTables.h's create functions and
// anycharCreate() build it.
private struct SharedCharacterClassStorage: ~Copyable {
    private var pool = CharacterClassPool()
    private(set) var characterClass = CharacterClass()

    init(
        _ sharedClass: SharedCharacterClass,
        _ characterWidths: CharacterClassWidths,
        matches8: [UInt32] = [],
        ranges8: [CharacterRange] = [],
        matches32: [UInt32] = [],
        ranges32: [CharacterRange] = [],
        table: SharedCharacterClass? = nil,
        tableInverted: Bool = false,
        anyCharacter: Bool = false
    ) {
        characterClass.strings = pool.beginStrings()
        characterClass.matches8 = pool.appendMatches(matches8)
        characterClass.ranges8 = pool.appendRanges(ranges8)
        characterClass.matches32 = pool.appendMatches(matches32)
        characterClass.ranges32 = pool.appendRanges(ranges32)
        characterClass.characterWidths = characterWidths
        characterClass.table = table
        characterClass.tableInverted = tableInverted
        characterClass.anyCharacter = anyCharacter
        characterClass.sharedClass = sharedClass
    }

    var view: CharacterClassView {
        @_lifetime(borrow self)
        get { CharacterClassView(characterClass, in: pool) }
    }
}

// Each shared class is a lazy global of its own, so a pattern builds only the classes it names.
private let sharedAnyCharacterClass = SharedCharacterClassStorage(
    .anyCharacter,
    .hasBothBMPAndNonBMP,
    ranges8: [CharacterRange(0x00, 0xff)],
    ranges32: [CharacterRange(0x0100, 0x10ffff)],
    anyCharacter: true
)

private let sharedNewlineCharacterClass = SharedCharacterClassStorage(
    .newline,
    .hasBMPChars,
    matches8: [0x0a, 0x0d],
    ranges32: [CharacterRange(0x2028, 0x2029)]
)

private let sharedDigitsCharacterClass = SharedCharacterClassStorage(
    .digits,
    .hasBMPChars,
    ranges8: [CharacterRange(0x30, 0x39)]
)

private let sharedSpacesCharacterClass = SharedCharacterClassStorage(
    .spaces,
    .hasBMPChars,
    matches8: [0x20, 0xa0],
    ranges8: [CharacterRange(0x09, 0x0d)],
    matches32: [0x1680, 0x202f, 0x205f, 0x3000, 0xfeff],
    ranges32: [CharacterRange(0x2000, 0x200a), CharacterRange(0x2028, 0x2029)],
    table: .spaces
)

private let sharedWordcharCharacterClass = SharedCharacterClassStorage(
    .wordchar,
    .hasBMPChars,
    matches8: [0x5f],
    ranges8: [CharacterRange(0x30, 0x39), CharacterRange(0x41, 0x5a), CharacterRange(0x61, 0x7a)],
    table: .wordchar
)

private let sharedWordUnicodeIgnoreCaseCharCharacterClass = SharedCharacterClassStorage(
    .wordUnicodeIgnoreCaseChar,
    .hasBMPChars,
    matches8: [0x5f],
    ranges8: [CharacterRange(0x30, 0x39), CharacterRange(0x41, 0x5a), CharacterRange(0x61, 0x7a)],
    matches32: [0x017f, 0x212a]
)

private let sharedNondigitsCharacterClass = SharedCharacterClassStorage(
    .nondigits,
    .hasBothBMPAndNonBMP,
    ranges8: [CharacterRange(0x00, 0x2f), CharacterRange(0x3a, 0xff)],
    ranges32: [CharacterRange(0x0100, 0x10ffff)]
)

private let sharedNonspacesCharacterClass = SharedCharacterClassStorage(
    .nonspaces,
    .hasBothBMPAndNonBMP,
    ranges8: [CharacterRange(0x00, 0x08), CharacterRange(0x0e, 0x1f), CharacterRange(0x21, 0x9f), CharacterRange(0xa1, 0xff)],
    ranges32: [
        CharacterRange(0x0100, 0x167f), CharacterRange(0x1681, 0x1fff), CharacterRange(0x200b, 0x2027),
        CharacterRange(0x202a, 0x202e), CharacterRange(0x2030, 0x205e), CharacterRange(0x2060, 0x2fff),
        CharacterRange(0x3001, 0xfefe), CharacterRange(0xff00, 0x10ffff),
    ],
    table: .spaces,
    tableInverted: true
)

private let sharedNonwordcharCharacterClass = SharedCharacterClassStorage(
    .nonwordchar,
    .hasBothBMPAndNonBMP,
    matches8: [0x60],
    ranges8: [CharacterRange(0x00, 0x2f), CharacterRange(0x3a, 0x40), CharacterRange(0x5b, 0x5e), CharacterRange(0x7b, 0xff)],
    ranges32: [CharacterRange(0x0100, 0x10ffff)],
    table: .wordchar,
    tableInverted: true
)

private let sharedNonwordUnicodeIgnoreCaseCharCharacterClass = SharedCharacterClassStorage(
    .nonwordUnicodeIgnoreCaseChar,
    .hasBothBMPAndNonBMP,
    matches8: [0x60],
    ranges8: [CharacterRange(0x00, 0x2f), CharacterRange(0x3a, 0x40), CharacterRange(0x5b, 0x5e), CharacterRange(0x7b, 0xff)],
    ranges32: [CharacterRange(0x0100, 0x017e), CharacterRange(0x0180, 0x2129), CharacterRange(0x212b, 0x10ffff)]
)

extension CharacterClassPool {
    // The class of a Unicode property, as createUnicodeCharacterClassFor() builds it.
    mutating func appendUnicodePropertyCharacterClass(_ classID: BuiltInCharacterClassID) -> CharacterClass {
        appendCharacterClass(fromWords: JSC.Yarr.yarrUnicodePropertyCharacterClass(classID.rawValue))
    }

    // Reads a class as yarrUnicodePropertyCharacterClass() writes it (YarrCharacterClassWords).
    fileprivate mutating func appendCharacterClass(fromWords vector: JSC.Yarr.YarrCharacterClassWords) -> CharacterClass {
        let words = vector.span
        var characterClass = CharacterClass()
        let header = words[0]
        func has(_ bits: JSC.Yarr.YarrCharacterClassHeader) -> Bool { header & bits.rawValue != 0 }
        let widths = header & JSC.Yarr.YarrCharacterClassHeader.WidthsMask.rawValue
        characterClass.characterWidths = CharacterClassWidths(rawValue: UInt8(widths))
        characterClass.tableInverted = has(.TableInverted)
        let tableIndex = header >> JSC.Yarr.yarrCharacterClassHeaderTableShift
        if tableIndex != 0 {
            characterClass.table = SharedCharacterClass.allCases.first { $0.cxxClass.rawValue == tableIndex - 1 }
            precondition(characterClass.table != nil)
        }
        characterClass.anyCharacter = has(.AnyCharacter)
        characterClass.inCanonicalForm = has(.InCanonicalForm)
        let stringCount = Int(words[1])
        let matches8Count = Int(words[2])
        let ranges8Count = Int(words[3])
        let matches32Count = Int(words[4])
        let ranges32Count = Int(words[5])
        var position = 6
        characterClass.strings = beginStrings()
        for _ in 0..<stringCount {
            let length = Int(words[position])
            appendString(words.extracting((position + 1)..<(position + 1 + length)), to: &characterClass.strings)
            position += 1 + length
        }
        characterClass.matches8 = appendMatches(words.extracting(position..<position + matches8Count))
        position += matches8Count
        characterClass.ranges8 = appendRanges(wordPairs: words.extracting(position..<position + 2 * ranges8Count))
        position += 2 * ranges8Count
        characterClass.matches32 = appendMatches(words.extracting(position..<position + matches32Count))
        position += matches32Count
        characterClass.ranges32 = appendRanges(wordPairs: words.extracting(position..<position + 2 * ranges32Count))
        return characterClass
    }
}
