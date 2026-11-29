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

// MARK: - Canonicalization

// UCS2CanonicalizationType (YarrCanonicalize.h, static_asserted in YarrPattern.cpp).
enum CanonicalizationType: UInt32 {
    case unique
    case set
    case rangeLo
    case rangeHi
    case alternatingAligned
    case alternatingUnaligned
}

// A CanonicalizationRange of the generated tables, with its index there.
struct CanonicalizationRange {
    var index: UInt32
    var begin: UInt32
    var end: UInt32
    var value: UInt32
    var type: CanonicalizationType
    var unicode: Bool

    init(_ range: JSC.Yarr.YarrCanonicalizationRange, unicode: Bool) {
        index = range.index
        begin = range.begin
        end = range.end
        value = range.value
        guard let type = CanonicalizationType(rawValue: range.type) else {
            preconditionFailure()
        }
        self.type = type
        self.unicode = unicode
    }

    // The canonicalization range of `ch`.
    init(for ch: UInt32, unicode: Bool) {
        self.init(JSC.Yarr.yarrCanonicalRangeInfoFor(ch, unicode), unicode: unicode)
    }

    var next: CanonicalizationRange {
        CanonicalizationRange(JSC.Yarr.yarrCanonicalRangeInfoAt(index + 1, unicode), unicode: unicode)
    }

    // The characters of the set `value` names (canonicalCharacterSetInfo()), up to its terminating 0.
    fileprivate func forEachInSet(_ body: (UInt32) -> Void) {
        var position: UInt32 = 0
        while true {
            let ch = JSC.Yarr.yarrCanonicalCharacterSetEntry(value, position, unicode)
            if ch == 0 {
                return
            }
            body(ch)
            position += 1
        }
    }

    // Should only be called for characters that have one canonically matching value.
    fileprivate func canonicalPair(_ ch: UInt32) -> UInt32 {
        assert(ch >= begin && ch <= end)
        // The tables pair characters within the code point range, so these do not wrap.
        switch type {
        case .rangeLo:
            return ch &+ value
        case .rangeHi:
            return ch &- value
        case .alternatingAligned:
            return ch ^ 1
        case .alternatingUnaligned:
            return ((ch &- 1) ^ 1) &+ 1
        default:
            preconditionFailure()
        }
    }
}

// UCHAR_MAX_VALUE (ICU).
private let maxCodePoint: UInt32 = 0x10_FFFF

// MARK: - The class constructor

// A constructor's 8-bit and 32-bit lists, kept empty between compiles for their capacity.
struct CharacterClassConstructorLists: ~Copyable {
    var matches8 = UniqueArray<UInt32>()
    var ranges8 = UniqueArray<CharacterRange>()
    var matches32 = UniqueArray<UInt32>()
    var ranges32 = UniqueArray<CharacterRange>()
}

struct CharacterClassConstructor: ~Copyable {
    private(set) var isCaseInsensitive: Bool
    private var anyCharacter = false
    private var mayContainStrings = false
    private(set) var hasInvertedStrings = false
    private var setOp = CharacterClassSetOp.default
    private let compileMode: CompileMode
    private let unicodeCanonicalization: Bool

    private(set) var strings: [[UInt32]] = []
    private(set) var matches8 = UniqueArray<UInt32>()
    private(set) var ranges8 = UniqueArray<CharacterRange>()
    private(set) var matches32 = UniqueArray<UInt32>()
    private(set) var ranges32 = UniqueArray<CharacterRange>()

    init(isCaseInsensitive: Bool, compileMode: CompileMode) {
        self.isCaseInsensitive = isCaseInsensitive
        self.compileMode = compileMode
        unicodeCanonicalization = compileMode != .legacy
    }

    // A constructor whose lists are `lists`, emptied, kept from an earlier parse for their capacity.
    init(isCaseInsensitive: Bool, compileMode: CompileMode, lists: consuming CharacterClassConstructorLists) {
        assert(lists.matches8.isEmpty && lists.ranges8.isEmpty && lists.matches32.isEmpty && lists.ranges32.isEmpty)
        self.init(isCaseInsensitive: isCaseInsensitive, compileMode: compileMode)
        matches8 = lists.matches8
        ranges8 = lists.ranges8
        matches32 = lists.matches32
        ranges32 = lists.ranges32
    }

    // The lists keep their capacity for the next class.
    mutating func reset() {
        removeAllLists()
        setOp = .default
        anyCharacter = false
        mayContainStrings = false
        hasInvertedStrings = false
    }

    // Exchanges the constructor's 8-bit and 32-bit lists, empty, with `lists`.
    mutating func swapLists(with lists: inout CharacterClassConstructorLists) {
        assert(matches8.isEmpty && ranges8.isEmpty && matches32.isEmpty && ranges32.isEmpty)
        assert(lists.matches8.isEmpty && lists.ranges8.isEmpty && lists.matches32.isEmpty && lists.ranges32.isEmpty)
        swap(&matches8, &lists.matches8)
        swap(&ranges8, &lists.ranges8)
        swap(&matches32, &lists.matches32)
        swap(&ranges32, &lists.ranges32)
    }

    var listsCapacityBytes: Int {
        (matches8.capacity + matches32.capacity) * MemoryLayout<UInt32>.stride
            + (ranges8.capacity + ranges32.capacity) * MemoryLayout<CharacterRange>.stride
    }

    mutating func combiningSetOp(_ setOp: CharacterClassSetOp) {
        assert(self.setOp == .default || self.setOp == setOp)
        self.setOp = setOp
    }

    mutating func setIsCaseInsensitive(_ ignoreCase: Bool) {
        isCaseInsensitive = ignoreCase
    }

    private var isUnionSetOp: Bool { setOp == .default || setOp == .union }

    mutating func append(_ other: borrowing CharacterClassView) {
        if setOp != .default {
            performSetOp(with: other)
            return
        }

        if other.hasStrings {
            strings.append(contentsOf: other.stringArrays)
        }
        for index in other.matches8.indices {
            Self.addSorted(&matches8, other.matches8[index], ranges: &ranges8)
        }
        for index in other.ranges8.indices {
            Self.addSortedRange(&ranges8, other.ranges8[index].begin, other.ranges8[index].end)
        }
        for index in other.matches32.indices {
            Self.addSorted(&matches32, other.matches32[index], ranges: &ranges32)
        }
        for index in other.ranges32.indices {
            Self.addSortedRange(&ranges32, other.ranges32[index].begin, other.ranges32[index].end)
        }
        mayContainStrings = mayContainStrings || other.hasStrings
    }

    mutating func appendInverted(_ other: borrowing CharacterClassView) {
        if other.hasStrings {
            mayContainStrings = true
            hasInvertedStrings = true
        }

        if !isUnionSetOp {
            // FIXME: Flipping the pending op (intersect with complement == subtract, and vice versa)
            // would avoid materializing the complement, but strings still needs the original op.
            var invertedMatches8 = UniqueArray<UInt32>()
            var invertedRanges8 = UniqueArray<CharacterRange>()
            var invertedMatches32 = UniqueArray<UInt32>()
            var invertedRanges32 = UniqueArray<CharacterRange>()
            Self.addSortedInverted(0, 0xff, other.matches8, other.ranges8, &invertedMatches8, &invertedRanges8)
            Self.addSortedInverted(0x100, maxCodePoint, other.matches32, other.ranges32, &invertedMatches32, &invertedRanges32)
            performSetOpWithStrings([])
            performSetOpWithMatches(invertedMatches8.span, invertedRanges8.span, invertedMatches32.span, invertedRanges32.span)
            return
        }

        Self.addSortedInverted(0, 0xff, other.matches8, other.ranges8, &matches8, &ranges8)
        Self.addSortedInverted(0x100, maxCodePoint, other.matches32, other.ranges32, &matches32, &ranges32)
    }

    private static func addSortedInverted(
        _ min: UInt32,
        _ max: UInt32,
        _ sourceMatches: Span<UInt32>,
        _ sourceRanges: Span<CharacterRange>,
        _ destinationMatches: inout UniqueArray<UInt32>,
        _ destinationRanges: inout UniqueArray<CharacterRange>
    ) {
        var lo = min
        var matchesIndex = 0
        var rangesIndex = 0

        if sourceMatches.isEmpty && sourceRanges.isEmpty {
            addSortedMatchOrRange(min, max + 1, matches: &destinationMatches, ranges: &destinationRanges)
            return
        }

        while matchesIndex < sourceMatches.count || rangesIndex < sourceRanges.count {
            let hiPlusOne: UInt32
            let nextLo: UInt32
            if matchesIndex < sourceMatches.count
                && (rangesIndex == sourceRanges.count || sourceMatches[matchesIndex] < sourceRanges[rangesIndex].begin)
            {
                hiPlusOne = sourceMatches[matchesIndex]
                nextLo = hiPlusOne + 1
                matchesIndex += 1
            } else {
                hiPlusOne = sourceRanges[rangesIndex].begin
                nextLo = sourceRanges[rangesIndex].end + 1
                rangesIndex += 1
            }
            addSortedMatchOrRange(lo, hiPlusOne, matches: &destinationMatches, ranges: &destinationRanges)
            lo = nextLo
        }

        addSortedMatchOrRange(lo, max + 1, matches: &destinationMatches, ranges: &destinationRanges)
    }

    private static func addSortedMatchOrRange(
        _ lo: UInt32,
        _ hiPlusOne: UInt32,
        matches: inout UniqueArray<UInt32>,
        ranges: inout UniqueArray<CharacterRange>
    ) {
        if lo < hiPlusOne {
            if lo + 1 == hiPlusOne {
                addSorted(&matches, lo, ranges: &ranges)
            } else {
                addSortedRange(&ranges, lo, hiPlusOne - 1)
            }
        }
    }

    // Appends `ch` to `latin1` or to `nonLatin1`, by its width.
    private static func appendSplitByWidth(_ ch: UInt32, latin1: inout [UInt32], nonLatin1: inout [UInt32]) {
        if isLatin1(ch) {
            latin1.append(ch)
        } else {
            nonLatin1.append(ch)
        }
    }

    mutating func putChar(_ ch: UInt32) {
        if !isUnionSetOp {
            putCharNonUnion(ch)
            return
        }

        if !isCaseInsensitive {
            addSorted(ch)
            return
        }

        if !unicodeCanonicalization && isASCII(ch) {
            // Handle ASCII cases.
            if isASCIIAlpha(ch) {
                Self.addSorted(&matches8, toASCIIUpper(ch), ranges: &ranges8)
                Self.addSorted(&matches8, toASCIILower(ch), ranges: &ranges8)
            } else {
                Self.addSorted(&matches8, ch, ranges: &ranges8)
            }
            return
        }

        // Add multiple matches, if necessary.
        let info = CanonicalizationRange(for: ch, unicode: unicodeCanonicalization)
        if info.type == .unique {
            addSorted(ch)
        } else {
            putUnicodeIgnoreCase(ch, info)
        }
    }

    private mutating func putCharNonUnion(_ ch: UInt32) {
        var newMatches8: [UInt32] = []
        var newMatches32: [UInt32] = []

        if setOp == .intersection {
            strings.removeAll()
        }

        if !isCaseInsensitive {
            Self.appendSplitByWidth(ch, latin1: &newMatches8, nonLatin1: &newMatches32)
        } else if !unicodeCanonicalization && isASCII(ch) {
            // Handle ASCII cases.
            if isASCIIAlpha(ch) {
                Self.appendSplitByWidth(toASCIIUpper(ch), latin1: &newMatches8, nonLatin1: &newMatches32)
                Self.appendSplitByWidth(toASCIILower(ch), latin1: &newMatches8, nonLatin1: &newMatches32)
            } else {
                Self.appendSplitByWidth(ch, latin1: &newMatches8, nonLatin1: &newMatches32)
            }
        } else {
            // Add multiple matches, if necessary.
            let info = CanonicalizationRange(for: ch, unicode: unicodeCanonicalization)
            if info.type == .unique {
                Self.appendSplitByWidth(ch, latin1: &newMatches8, nonLatin1: &newMatches32)
            } else if info.type == .set {
                info.forEachInSet { Self.appendSplitByWidth($0, latin1: &newMatches8, nonLatin1: &newMatches32) }
            } else {
                let canonicalChar = info.canonicalPair(ch)
                Self.appendSplitByWidth(min(ch, canonicalChar), latin1: &newMatches8, nonLatin1: &newMatches32)
                Self.appendSplitByWidth(max(ch, canonicalChar), latin1: &newMatches8, nonLatin1: &newMatches32)
            }
        }

        performSetOpWithMatches(newMatches8.span, Span(), newMatches32.span, Span())
    }

    mutating func putUnicodeIgnoreCase(_ ch: UInt32, _ info: CanonicalizationRange) {
        assert(ch >= info.begin && ch <= info.end)
        assert(info.type != .unique)
        if info.type == .set {
            info.forEachInSet { addSorted($0) }
        } else {
            addSorted(ch)
            addSorted(info.canonicalPair(ch))
        }
    }

    mutating func putRange(_ lo: UInt32, _ hi: UInt32) {
        var lo = lo
        // The ASCII case-folding fast path is only valid in UCS2 canonical mode. In Unicode
        // canonical mode, U+212A and U+017F canonicalize into ASCII 'k' and 's', so ASCII
        // ranges must go through the canonicalization table below.
        if !isCaseInsensitive || !unicodeCanonicalization {
            // This is ASCII-case-folding fast path. So intentionally using isASCII (not isLatin1).
            if isASCII(lo) {
                let asciiLo = lo
                let asciiHi = min(hi, 0x7f)
                addSortedRange(lo, asciiHi)

                if isCaseInsensitive {
                    if asciiLo <= 0x5a && asciiHi >= 0x41 {
                        addSortedRange(max(asciiLo, 0x41) + 0x20, min(asciiHi, 0x5a) + 0x20)
                    }
                    if asciiLo <= 0x7a && asciiHi >= 0x61 {
                        addSortedRange(max(asciiLo, 0x61) - 0x20, min(asciiHi, 0x7a) - 0x20)
                    }
                }
            }
            if isASCII(hi) {
                return
            }

            lo = max(lo, 0x80)
        }
        addSortedRange(lo, hi)

        if !isCaseInsensitive {
            return
        }

        var info = CanonicalizationRange(for: lo, unicode: unicodeCanonicalization)
        while true {
            // Handle the range [lo .. end]
            let end = min(info.end, hi)

            // The canonical equivalents of a range are code points too, so none of these wrap and no `-` or `+` traps.
            switch info.type {
            case .unique:
                // Nothing to do - no canonical equivalents.
                break
            case .set:
                // The set's characters are read as char16_t here, and a set ends at the first that reads as 0. The
                // table holds only BMP values, so the narrowing loses nothing.
                var position: UInt32 = 0
                while true {
                    let ch = UInt16(
                        truncatingIfNeeded: JSC.Yarr.yarrCanonicalCharacterSetEntry(info.value, position, unicodeCanonicalization)
                    )
                    if ch == 0 {
                        break
                    }
                    addSorted(UInt32(ch))
                    position += 1
                }
            case .rangeLo:
                addSortedRange(lo &+ info.value, end &+ info.value)
            case .rangeHi:
                addSortedRange(lo &- info.value, end &- info.value)
            case .alternatingAligned:
                // Use addSortedRange since there is likely an abutting range to combine with.
                if lo & 1 != 0 {
                    addSortedRange(lo - 1, lo - 1)
                }
                if end & 1 == 0 {
                    addSortedRange(end + 1, end + 1)
                }
            case .alternatingUnaligned:
                // Use addSortedRange since there is likely an abutting range to combine with.
                if lo & 1 == 0 {
                    addSortedRange(lo &- 1, lo &- 1)
                }
                if end & 1 != 0 {
                    addSortedRange(end + 1, end + 1)
                }
            }

            if hi == end {
                return
            }

            info = info.next
            lo = info.begin
        }
    }

    mutating func putUnicodeIgnoreCase(_ other: borrowing CharacterClassView) {
        assert(isCaseInsensitive && unicodeCanonicalization && isUnionSetOp)
        if other.hasStrings {
            strings.append(contentsOf: other.stringArrays)
        }
        for index in other.matches8.indices {
            putChar(other.matches8[index])
        }
        for index in other.ranges8.indices {
            putRange(other.ranges8[index].begin, other.ranges8[index].end)
        }
        for index in other.matches32.indices {
            putChar(other.matches32[index])
        }
        for index in other.ranges32.indices {
            putRange(other.ranges32[index].begin, other.ranges32[index].end)
        }
        mayContainStrings = mayContainStrings || other.hasStrings
    }

    mutating func atomClassStringDisjunction(_ disjunctionStrings: [[UInt32]]) {
        var utf32Strings: [[UInt32]] = []
        var newMatches8: [UInt32] = []
        var newMatches32: [UInt32] = []

        for string in Self.sorted(disjunctionStrings) {
            if string.count == 1 {
                let ch = string[0]
                if !isCaseInsensitive {
                    Self.appendSplitByWidth(ch, latin1: &newMatches8, nonLatin1: &newMatches32)
                    continue
                }

                // Add multiple matches, if necessary.
                let info = CanonicalizationRange(for: ch, unicode: unicodeCanonicalization)
                if info.type == .unique {
                    Self.appendSplitByWidth(ch, latin1: &newMatches8, nonLatin1: &newMatches32)
                } else if info.type == .set {
                    info.forEachInSet { Self.appendSplitByWidth($0, latin1: &newMatches8, nonLatin1: &newMatches32) }
                } else {
                    Self.appendSplitByWidth(ch, latin1: &newMatches8, nonLatin1: &newMatches32)
                    Self.appendSplitByWidth(info.canonicalPair(ch), latin1: &newMatches8, nonLatin1: &newMatches32)
                }
                continue
            }

            utf32Strings.append(string)
        }

        performSetOpWithStrings(utf32Strings)
        performSetOpWithMatches(newMatches8.span, Span(), newMatches32.span, Span())
    }

    mutating func invertMatches() {
        if !strings.isEmpty {
            hasInvertedStrings = true
        }

        latin1Invert()
        nonLatin1Invert()
    }

    mutating func performSetOp(with rhs: borrowing CharacterClassConstructor) {
        performSetOpWithStrings(rhs.strings)
        performSetOpWithMatches(rhs.matches8.span, rhs.ranges8.span, rhs.matches32.span, rhs.ranges32.span)
    }

    mutating func performSetOp(with rhs: borrowing CharacterClassView) {
        performSetOpWithStrings(rhs.stringArrays)
        performSetOpWithMatches(rhs.matches8, rhs.ranges8, rhs.matches32, rhs.ranges32)
    }

    private static func array<Element>(_ entries: Span<Element>) -> [Element] {
        entries.indices.map { entries[$0] }
    }

    private mutating func performSetOpWithStrings(_ utf32Strings: [[UInt32]]) {
        if compileMode != .unicodeSets {
            return
        }

        switch setOp {
        case .default, .union:
            unionStrings(utf32Strings)
        case .intersection:
            intersectionStrings(utf32Strings)
        case .subtraction:
            subtractionStrings(utf32Strings)
        }
    }

    private mutating func performSetOpWithMatches(
        _ rhsMatches8: Span<UInt32>,
        _ rhsRanges8: Span<CharacterRange>,
        _ rhsMatches32: Span<UInt32>,
        _ rhsRanges32: Span<CharacterRange>
    ) {
        if compileMode != .unicodeSets {
            return
        }

        latin1Op(rhsMatches8, rhsRanges8)
        // Sort the incoming non-Latin-1 matches, since Unicode case folding canonicalization may cause
        // characters to be added to rhsMatches32 out of code point order. Matches already in order (a class's
        // own lists, and every list of fewer than two) are used in place.
        if Self.isSorted(rhsMatches32) {
            nonLatin1OpSorted(rhsMatches32, rhsRanges32)
            return
        }
        var sortedMatches32 = Self.array(rhsMatches32)
        sortedMatches32.sort()
        nonLatin1OpSorted(sortedMatches32.span, rhsRanges32)
    }

    private static func isSorted(_ matches: Span<UInt32>) -> Bool {
        var index = 1
        while index < matches.count {
            if matches[index - 1] > matches[index] {
                return false
            }
            index += 1
        }
        return true
    }

    private static func compareUTF32Strings(_ a: [UInt32], _ b: [UInt32]) -> Int {
        // Longer strings before shorter.
        if a.count > b.count {
            return -1
        }
        if a.count < b.count {
            return 1
        }

        // Lexically sort for same length strings.
        for i in a.indices where a[i] != b[i] {
            return a[i] < b[i] ? -1 : 1
        }
        return 0
    }

    static func sorted(_ utf32Strings: [[UInt32]]) -> [[UInt32]] {
        utf32Strings.sorted { compareUTF32Strings($0, $1) < 0 }
    }

    private mutating func removeAllLists() {
        strings.removeAll(keepingCapacity: true)
        matches8.removeAll()
        ranges8.removeAll()
        matches32.removeAll()
        ranges32.removeAll()
    }

    // The class built so far, which the constructor no longer holds.
    // The class is committed to `pool` in one step; the constructor's lists are emptied, keeping their capacity.
    mutating func takeCharacterClass(into pool: inout CharacterClassPool) -> CharacterClass {
        coalesceTables()

        var characterClass = CharacterClass()
        characterClass.strings = pool.appendStrings(strings.isEmpty ? [] : Self.sorted(strings))
        characterClass.matches8 = pool.appendMatches(matches8.span)
        characterClass.ranges8 = pool.appendRanges(ranges8.span)
        characterClass.matches32 = pool.appendMatches(matches32.span)
        characterClass.ranges32 = pool.appendRanges(ranges32.span)
        characterClass.anyCharacter = anyCharacter
        characterClass.characterWidths = characterWidths
        if latin1TableIsBeneficial {
            characterClass.latin1Table = pool.appendLatin1Table(matches: matches8.span, ranges: ranges8.span)
        }
        removeAllLists()

        anyCharacter = false

        return characterClass
    }

    // Whether the class gets a Latin-1 table, which the pool builds in place from matches8 and ranges8.
    private var latin1TableIsBeneficial: Bool {
        if !strings.isEmpty || anyCharacter {
            return false
        }

        let matches = matches8.span
        let ranges = ranges8.span

        // A single range is already one subtract + one compare in the JIT, so a table would not help.
        if matches.count + ranges.count < 2 {
            return false
        }

        var low = ranges.isEmpty ? matches[0] : ranges[0].begin
        var high = ranges.isEmpty ? matches[matches.count - 1] : ranges[ranges.count - 1].end
        if !matches.isEmpty {
            low = min(low, matches[0])
            high = max(high, matches[matches.count - 1])
        }
        assert(low <= 0xff && high <= 0xff)
        let bitTestFootprint: UInt32 = 64
        return high - low >= bitTestFootprint
    }

    private mutating func addSorted(_ ch: UInt32) {
        if isLatin1(ch) {
            Self.addSorted(&matches8, ch, ranges: &ranges8)
        } else {
            Self.addSorted(&matches32, ch, ranges: &ranges32)
        }
    }

    // Adds `ch` to `matches`, or to `ranges` (the same width's) when it joins a neighbouring match into a range.
    private static func addSorted(
        _ matches: inout UniqueArray<UInt32>,
        _ ch: UInt32,
        ranges: inout UniqueArray<CharacterRange>
    ) {
        var pos = 0
        var range = matches.count

        // binary chop, find position to insert char.
        while range != 0 {
            let index = range >> 1

            let val = Int64(matches[pos + index]) - Int64(ch)
            if val == 0 {
                return
            } else if val > 0 {
                if val == 1 {
                    var lo = ch
                    let hi = ch + 1
                    _ = matches.remove(at: pos + index)
                    if pos + index > 0 && matches[pos + index - 1] == ch - 1 {
                        lo = ch - 1
                        _ = matches.remove(at: pos + index - 1)
                    }
                    addSortedRange(&ranges, lo, hi)
                    return
                }
                range = index
            } else {
                if val == -1 {
                    let lo = ch - 1
                    var hi = ch
                    _ = matches.remove(at: pos + index)
                    if pos + index + 1 < matches.count && matches[pos + index + 1] == ch + 1 {
                        hi = ch + 1
                        _ = matches.remove(at: pos + index + 1)
                    }
                    addSortedRange(&ranges, lo, hi)
                    return
                }
                pos += index + 1
                range -= index + 1
            }
        }

        matches.insert(ch, at: pos)
    }

    private static func addSortedRange(_ ranges: inout UniqueArray<CharacterRange>, _ lo: UInt32, _ hi: UInt32) {
        // The first range that does not end before lo - 1, by halving the length left as addSorted does: low + length
        // stays at most ranges.count, so none of the &+ and &- can wrap.
        var low = 0
        var length = ranges.count
        while length > 0 {
            let half = length >> 1
            if UInt64(ranges[low &+ half].end) + 1 < UInt64(lo) {
                low = low &+ half &+ 1
                length = length &- half &- 1
            } else {
                length = half
            }
        }
        let index = low
        if index == ranges.count {
            // CharacterRange comes after all existing ranges.
            ranges.append(CharacterRange(lo, hi))
            return
        }

        assert(UInt64(lo) <= UInt64(ranges[index].end) + 1)

        // does the new range fall before the current position in the array
        if hi < ranges[index].begin {
            // Concatenate appending ranges.
            if hi == ranges[index].begin - 1 {
                ranges[index].begin = lo
                return
            }
            ranges.insert(CharacterRange(lo, hi), at: index)
            return
        }

        // If the new range start at or before the end of the last range, then the overlap (if it starts one after the
        // end of the last range they concatenate, which is just as good.
        // found an intersect! we'll replace this entry in the array.
        ranges[index].begin = min(ranges[index].begin, lo)
        ranges[index].end = max(ranges[index].end, hi)
        mergeRangesFrom(&ranges, index)
    }

    private mutating func addSortedRange(_ lo: UInt32, _ hi: UInt32) {
        var lo = lo
        if lo == hi {
            addSorted(lo)
            return
        }

        if isLatin1(lo) {
            let latin1Hi = min(hi, 0xff)
            if lo == latin1Hi {
                Self.addSorted(&matches8, lo, ranges: &ranges8)
            } else {
                Self.addSortedRange(&ranges8, lo, latin1Hi)
            }

            if isLatin1(hi) {
                return
            }
            lo = 0x100
            if lo == hi {
                Self.addSorted(&matches32, hi, ranges: &ranges32)
                return
            }
        }
        Self.addSortedRange(&ranges32, lo, hi)
    }

    private static func mergeRangesFrom(_ ranges: inout UniqueArray<CharacterRange>, _ index: Int) {
        let next = index + 1

        // each iteration of the loop we will either remove something from the list, or break out of the loop.
        while next < ranges.count {
            guard UInt64(ranges[next].begin) <= UInt64(ranges[index].end) + 1 else {
                break
            }
            // the next entry now overlaps / concatenates with this one.
            ranges[index].end = max(ranges[index].end, ranges[next].end)
            _ = ranges.remove(at: next)
        }
    }

    private mutating func unionStrings(_ rhsStrings: [[UInt32]]) {
        // result should include strings in either the LHS or RHS
        var result: [[UInt32]] = []
        var lhsIndex = 0
        var rhsIndex = 0

        while lhsIndex < strings.count && rhsIndex < rhsStrings.count {
            let strCompare = Self.compareUTF32Strings(strings[lhsIndex], rhsStrings[rhsIndex])
            if strCompare <= 0 {
                result.append(strings[lhsIndex])
                lhsIndex += 1
                if strCompare == 0 {
                    rhsIndex += 1
                }
            } else {
                result.append(rhsStrings[rhsIndex])
                rhsIndex += 1
            }
        }

        // One of LHS or RHS has been exhausted, add the remaining strings.
        result.append(contentsOf: strings[lhsIndex...])
        result.append(contentsOf: rhsStrings[rhsIndex...])

        strings = result
        mayContainStrings = !strings.isEmpty
    }

    private mutating func intersectionStrings(_ rhsStrings: [[UInt32]]) {
        // result should include strings that are in both the LHS and RHS.
        var result: [[UInt32]] = []
        var lhsIndex = 0
        var rhsIndex = 0

        while lhsIndex < strings.count && rhsIndex < rhsStrings.count {
            let strCompare = Self.compareUTF32Strings(strings[lhsIndex], rhsStrings[rhsIndex])
            if strCompare == 0 {
                result.append(strings[lhsIndex])
                lhsIndex += 1
                rhsIndex += 1
            } else if strCompare < 0 {
                lhsIndex += 1
            } else {
                rhsIndex += 1
            }
        }

        strings = result
        mayContainStrings = !strings.isEmpty
    }

    private mutating func subtractionStrings(_ rhsStrings: [[UInt32]]) {
        // result should include strings in LHS that are not in RHS.
        var result: [[UInt32]] = []
        var lhsIndex = 0
        var rhsIndex = 0

        while lhsIndex < strings.count && rhsIndex < rhsStrings.count {
            let strCompare = Self.compareUTF32Strings(strings[lhsIndex], rhsStrings[rhsIndex])
            if strCompare == 0 {
                lhsIndex += 1
                rhsIndex += 1
            } else if strCompare < 0 {
                result.append(strings[lhsIndex])
                lhsIndex += 1
            } else {
                rhsIndex += 1
            }
        }

        // Add any remaining LHS strings.
        result.append(contentsOf: strings[lhsIndex...])

        strings = result
        mayContainStrings = !strings.isEmpty
    }

    private static func latin1BitSet(_ matches: Span<UInt32>, _ ranges: Span<CharacterRange>) -> CharacterBitSet {
        var bitSet = CharacterBitSet(bitCount: 0x100)
        for index in matches.indices {
            bitSet.set(matches[index])
        }
        for index in ranges.indices {
            for ch in ranges[index].begin...ranges[index].end {
                bitSet.set(ch)
            }
        }
        return bitSet
    }

    // Replaces `resultMatches` and `resultRanges` with the matches and ranges of the Latin-1 characters in `bitSet`.
    private static func latin1Lists(
        _ bitSet: CharacterBitSet,
        _ resultMatches: inout UniqueArray<UInt32>,
        _ resultRanges: inout UniqueArray<CharacterRange>
    ) {
        resultMatches.removeAll()
        resultRanges.removeAll()
        var current: CharacterRange?

        bitSet.forEachSetBit { ch in
            if let range = current, ch == range.end + 1 {
                current = CharacterRange(range.begin, ch)
            } else {
                if let range = current {
                    Self.appendToResults(range, matches: &resultMatches, ranges: &resultRanges)
                }
                current = CharacterRange(ch, ch)
            }
        }
        if let range = current {
            Self.appendToResults(range, matches: &resultMatches, ranges: &resultRanges)
        }
    }

    private static func appendToResults(
        _ range: CharacterRange,
        matches: inout UniqueArray<UInt32>,
        ranges: inout UniqueArray<CharacterRange>
    ) {
        if range.begin == range.end {
            matches.append(range.begin)
        } else {
            ranges.append(range)
        }
    }

    // As appendToResults(), and coalesces the range with the last of `ranges` when they are adjacent.
    private static func appendToResultsCoalescing(
        _ range: CharacterRange,
        matches: inout UniqueArray<UInt32>,
        ranges: inout UniqueArray<CharacterRange>
    ) {
        if range.begin == range.end {
            matches.append(range.begin)
            return
        }
        if !ranges.isEmpty && ranges[ranges.count - 1].end + 1 == range.begin {
            ranges[ranges.count - 1].end = range.end
            return
        }
        ranges.append(range)
    }

    private mutating func latin1Op(_ rhsMatches: Span<UInt32>, _ rhsRanges: Span<CharacterRange>) {
        var lhsLatin1BitSet = Self.latin1BitSet(matches8.span, ranges8.span)
        lhsLatin1BitSet.apply(setOp, Self.latin1BitSet(rhsMatches, rhsRanges))
        Self.latin1Lists(lhsLatin1BitSet, &matches8, &ranges8)
    }

    private mutating func latin1Invert() {
        var latin1BitSet = Self.latin1BitSet(matches8.span, ranges8.span)
        latin1BitSet.invert()
        Self.latin1Lists(latin1BitSet, &matches8, &ranges8)
    }

    private mutating func nonLatin1OpSorted(_ rhsMatches32: Span<UInt32>, _ rhsRanges32: Span<CharacterRange>) {
        var resultMatches = UniqueArray<UInt32>()
        var resultRanges = UniqueArray<CharacterRange>()

        let chunkSize: UInt32 = 2048
        var lhsChunkBitSet = CharacterBitSet(bitCount: Int(chunkSize))
        var rhsChunkBitSet = CharacterBitSet(bitCount: Int(chunkSize))

        var chunkLo = UInt32(Int32.max)

        var lhsMatchIndex = 0
        var lhsRangeIndex = 0
        var rhsMatchIndex = 0
        var rhsRangeIndex = 0

        if !matches32.isEmpty {
            chunkLo = min(chunkLo, matches32[0])
        }
        if !ranges32.isEmpty {
            chunkLo = min(chunkLo, ranges32[0].begin)
        }
        if !rhsMatches32.isEmpty {
            chunkLo = min(chunkLo, rhsMatches32[0])
        }
        if !rhsRanges32.isEmpty {
            chunkLo = min(chunkLo, rhsRanges32[0].begin)
        }

        while true {
            let lhsHasMore = lhsMatchIndex < matches32.count || lhsRangeIndex < ranges32.count
            let rhsHasMore = rhsMatchIndex < rhsMatches32.count || rhsRangeIndex < rhsRanges32.count
            let canProduceMore =
                switch setOp {
                case .default, .union: lhsHasMore || rhsHasMore
                case .intersection: lhsHasMore && rhsHasMore
                case .subtraction: lhsHasMore
                }
            if !canProduceMore {
                break
            }

            // Code points are below 0x110000, so a chunk's bounds do not wrap.
            let chunkHi = chunkLo &+ chunkSize &- 1

            Self.fillChunk(&lhsChunkBitSet, chunkLo, chunkHi, matches32.span, &lhsMatchIndex, ranges32.span, &lhsRangeIndex)
            Self.fillChunk(&rhsChunkBitSet, chunkLo, chunkHi, rhsMatches32, &rhsMatchIndex, rhsRanges32, &rhsRangeIndex)

            lhsChunkBitSet.apply(setOp, rhsChunkBitSet)

            var current: CharacterRange?

            lhsChunkBitSet.forEachSetBit { setVal in
                let ch = setVal + chunkLo
                if let range = current, ch == range.end + 1 {
                    current = CharacterRange(range.begin, ch)
                } else {
                    if let range = current {
                        Self.appendToResultsCoalescing(range, matches: &resultMatches, ranges: &resultRanges)
                    }
                    current = CharacterRange(ch, ch)
                }
            }
            if let range = current {
                Self.appendToResultsCoalescing(range, matches: &resultMatches, ranges: &resultRanges)
            }

            chunkLo = chunkHi &+ 1
            lhsChunkBitSet.clearAll()
            rhsChunkBitSet.clearAll()
        }

        swap(&matches32, &resultMatches)
        swap(&ranges32, &resultRanges)
    }

    // Sets the bits of the characters of `matches` and `ranges` in [chunkLo, chunkHi], from their indices on, and
    // moves the indices past them.
    private static func fillChunk(
        _ bitSet: inout CharacterBitSet,
        _ chunkLo: UInt32,
        _ chunkHi: UInt32,
        _ matches: Span<UInt32>,
        _ matchIndex: inout Int,
        _ ranges: Span<CharacterRange>,
        _ rangeIndex: inout Int
    ) {
        while matchIndex < matches.count {
            let ch = matches[matchIndex]
            if ch > chunkHi {
                break
            }
            assert(ch >= chunkLo)
            bitSet.set(ch - chunkLo)
            matchIndex += 1
        }

        while rangeIndex < ranges.count {
            let range = ranges[rangeIndex]
            if range.begin > chunkHi {
                break
            }
            let begin = max(chunkLo, range.begin)
            let end = min(range.end, chunkHi)
            if begin <= end {
                for ch in begin...end {
                    bitSet.set(ch - chunkLo)
                }
            }
            if range.end > chunkHi {
                break
            }
            rangeIndex += 1
        }
    }

    private mutating func nonLatin1Invert() {
        let currentSetOp = setOp
        setOp = .subtraction

        let matches = exchange(&matches32, with: UniqueArray())
        let ranges = exchange(&ranges32, with: UniqueArray(repeating: CharacterRange(0x0100, maxCodePoint), count: 1))

        nonLatin1OpSorted(matches.span, ranges.span)

        setOp = currentSetOp
    }

    private static func coalesceMatchesAndRanges(
        _ matches: inout UniqueArray<UInt32>,
        _ ranges: inout UniqueArray<CharacterRange>
    ) {
        var matchesIndex = 0
        var rangesIndex = 0

        while matchesIndex < matches.count && rangesIndex < ranges.count {
            if ranges[rangesIndex].begin != 0 {
                while matchesIndex < matches.count && matches[matchesIndex] < ranges[rangesIndex].begin - 1 {
                    matchesIndex += 1
                }

                if matchesIndex < matches.count && matches[matchesIndex] == ranges[rangesIndex].begin - 1 {
                    ranges[rangesIndex].begin = matches[matchesIndex]
                    _ = matches.remove(at: matchesIndex)
                }
            }

            var endIndex = matchesIndex
            while endIndex < matches.count && UInt64(matches[endIndex]) < UInt64(ranges[rangesIndex].end) + 1 {
                endIndex += 1
            }

            if matchesIndex != endIndex {
                matches.removeSubrange(matchesIndex..<endIndex)
            }

            if matchesIndex < matches.count {
                if UInt64(matches[matchesIndex]) > UInt64(ranges[rangesIndex].end) + 1 {
                    rangesIndex += 1
                    continue
                }

                if UInt64(matches[matchesIndex]) == UInt64(ranges[rangesIndex].end) + 1 {
                    ranges[rangesIndex].end = matches[matchesIndex]
                    _ = matches.remove(at: matchesIndex)

                    mergeRangesFrom(&ranges, rangesIndex)
                } else {
                    matchesIndex += 1
                }
            }
        }

        if ranges.count > 1 {
            for index in stride(from: ranges.count - 1, to: 0, by: -1) where index < ranges.count {
                if UInt64(ranges[index].begin) == UInt64(ranges[index - 1].end) + 1 {
                    ranges[index - 1].end = ranges[index].end
                    _ = ranges.remove(at: index)
                }
            }
        }
    }

    private mutating func coalesceTables() {
        Self.coalesceMatchesAndRanges(&matches8, &ranges8)
        Self.coalesceMatchesAndRanges(&matches32, &ranges32)

        if matches8.isEmpty && matches32.isEmpty && ranges8.count == 1 && ranges8[0] == CharacterRange(0, 0xff)
            && ranges32.count == 1 && ranges32[0] == CharacterRange(0x100, maxCodePoint)
        {
            anyCharacter = true
        }
    }

    private var characterWidths: CharacterClassWidths {
        var widths: CharacterClassWidths = []
        if !matches8.isEmpty || !ranges8.isEmpty {
            widths.insert(.hasBMPChars)
        }
        if !matches32.isEmpty {
            if isBMP(matches32[0]) {
                widths.insert(.hasBMPChars)
            }
            if !isBMP(matches32[matches32.count - 1]) {
                widths.insert(.hasNonBMPChars)
            }
        }
        if !ranges32.isEmpty {
            if isBMP(ranges32[0].begin) {
                widths.insert(.hasBMPChars)
            }
            if !isBMP(ranges32[ranges32.count - 1].end) {
                widths.insert(.hasNonBMPChars)
            }
        }
        return widths
    }
}

// The constructor holding the inverted class, for takeCharacterClass(into:).
func invertedCharacterClass(_ characterClass: borrowing CharacterClassView, compileMode: CompileMode) -> CharacterClassConstructor {
    var constructor = CharacterClassConstructor(isCaseInsensitive: false, compileMode: compileMode)
    constructor.appendInverted(characterClass)
    return constructor
}

// MARK: - Bit sets

// WTF::BitSet of bitCount bits, for the set operations on a class's lists.
struct CharacterBitSet: Equatable {
    var words: [UInt64]

    init(bitCount: Int) {
        words = Array(repeating: 0, count: bitCount / 64)
    }

    mutating func set(_ bit: UInt32) {
        words[Int(bit >> 6)] |= 1 << UInt64(bit & 63)
    }

    mutating func merge(_ other: CharacterBitSet) {
        for i in words.indices {
            words[i] |= other.words[i]
        }
    }

    mutating func filter(_ other: CharacterBitSet) {
        for i in words.indices {
            words[i] &= other.words[i]
        }
    }

    mutating func exclude(_ other: CharacterBitSet) {
        for i in words.indices {
            words[i] &= ~other.words[i]
        }
    }

    mutating func invert() {
        for i in words.indices {
            words[i] = ~words[i]
        }
    }

    fileprivate mutating func clearAll() {
        for i in words.indices {
            words[i] = 0
        }
    }

    mutating func apply(_ setOp: CharacterClassSetOp, _ rhs: CharacterBitSet) {
        switch setOp {
        case .default, .union:
            merge(rhs)
        case .intersection:
            filter(rhs)
        case .subtraction:
            exclude(rhs)
        }
    }

    // Calls body with each set bit, in increasing order.
    func forEachSetBit(_ body: (UInt32) -> Void) {
        for (wordIndex, word) in words.enumerated() {
            var remaining = word
            while remaining != 0 {
                body(UInt32(wordIndex * 64 + remaining.trailingZeroBitCount))
                remaining &= remaining - 1
            }
        }
    }
}
