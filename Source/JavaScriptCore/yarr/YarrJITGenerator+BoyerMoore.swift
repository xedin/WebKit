//
// Copyright (C) 2009-2026 Apple Inc. All rights reserved.
// Copyright (C) 2019-2026 the V8 project authors. All rights reserved.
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
//

// The start-position search of the body's repeated alternatives: the Boyer-Moore candidate tables and their
// collection from the pattern, the multi-pattern alternatives, and the choice between their searches at the
// alternatives' head.

// MARK: - Candidate tables

/// BoyerMooreBitmap::Map (YarrJIT.h), whose size YarrJITSwiftAssembler.cpp static_asserts: one bit for each character
/// modulo the map's size.
struct YarrBoyerMooreMap: Equatable {
    static let mapSize: UInt32 = 128
    fileprivate static let mapMask: UInt32 = 128 - 1

    // Bits 0-63 and 64-127, as BoyerMooreBitmap::Map's storage holds them.
    private(set) var word0: UInt64 = 0
    private(set) var word1: UInt64 = 0

    func get(_ position: UInt32) -> Bool {
        let bit = UInt64(1) << UInt64(position & 63)
        return (position < 64 ? word0 : word1) & bit != 0
    }

    mutating func set(_ position: UInt32) {
        let bit = UInt64(1) << UInt64(position & 63)
        if position < 64 {
            word0 |= bit
        } else {
            word1 |= bit
        }
    }

    mutating func merge(_ other: YarrBoyerMooreMap) {
        word0 |= other.word0
        word1 |= other.word1
    }

    var count: UInt32 { UInt32(word0.nonzeroBitCount + word1.nonzeroBitCount) }

    func forEachSetBit(_ body: (UInt32) -> Void) {
        for position in 0..<Self.mapSize where get(position) {
            body(position)
        }
    }
}

/// Up to maxSize characters, the whole set of a candidate position, while it stays that small.
struct YarrBoyerMooreFastCandidates {
    static let maxSize = 2

    // The characters in the order they were added, held inline so a bitmap is trivial and copies without a retain;
    // `first` and `second` past `count` are 0.
    private var first: UInt32 = 0
    private var second: UInt32 = 0
    private(set) var count = 0
    private(set) var isValid = true

    mutating func invalidate() {
        first = 0
        second = 0
        count = 0
        isValid = false
    }

    var isEmpty: Bool { count == 0 }

    subscript(index: Int) -> UInt32 {
        precondition(index < count)
        return index == 0 ? first : second
    }

    mutating func add(_ character: UInt32) {
        if !isValid {
            return
        }
        if (count > 0 && first == character) || (count > 1 && second == character) {
            return
        }
        switch count {
        case 0:
            first = character
            count = 1
        case 1:
            second = character
            count = 2
        default:
            invalidate()
        }
    }

    mutating func merge(_ other: YarrBoyerMooreFastCandidates) {
        if !isValid {
            return
        }
        if !other.isValid {
            invalidate()
            return
        }
        for index in 0..<other.count {
            add(other[index])
        }
    }
}

/// BoyerMooreBitmap: the characters one position of the search may hold.
struct YarrBoyerMooreBitmap {
    private(set) var map = YarrBoyerMooreMap()
    private(set) var charactersFastPath = YarrBoyerMooreFastCandidates()
    private(set) var count: UInt32 = 0

    private var isAllSet: Bool { count == YarrBoyerMooreMap.mapSize }

    mutating func setAll() {
        count = YarrBoyerMooreMap.mapSize
    }

    // Whether the bitmap can still take characters.
    @discardableResult
    mutating func add(_ charSize16: Bool, _ character: UInt32) -> Bool {
        if isAllSet {
            return false
        }
        if !charSize16 && character > 0xff {
            return true
        }
        charactersFastPath.add(character)
        let position = character & YarrBoyerMooreMap.mapMask
        if !map.get(position) {
            map.set(position)
            count += 1
        }
        return !isAllSet
    }

    fileprivate mutating func addCharacters(_ charSize16: Bool, _ characters: Span<UInt32>) {
        if isAllSet {
            return
        }
        assert((1..<max(characters.count, 1)).allSatisfy { characters[$0 - 1] <= characters[$0] })
        for index in characters.indices {
            let character = characters[index]
            // Early return since characters are sorted.
            if !charSize16 && character > 0xff {
                return
            }
            if !add(charSize16, character) {
                return
            }
        }
    }

    fileprivate mutating func addRanges(_ charSize16: Bool, _ ranges: Span<CharacterRange>) {
        if isAllSet {
            return
        }
        assert((1..<max(ranges.count, 1)).allSatisfy { ranges[$0 - 1].begin <= ranges[$0].begin })
        for index in ranges.indices {
            let range = ranges[index]
            let begin = range.begin
            var end = range.end
            if !charSize16 {
                // Early return since ranges are sorted.
                if begin > 0xff {
                    return
                }
                if end > 0xff {
                    end = 0xff
                }
            }
            if end &- begin &+ 1 >= YarrBoyerMooreMap.mapSize {
                setAll()
                return
            }
            for character in begin...end where !add(charSize16, character) {
                return
            }
        }
    }
}

// MARK: - Subject sampling

// We should pick the less frequently appearing character as a BM search's anchor to make BM search more and more
// efficient. This class takes some samples from the passed subject string to put weight on characters so that we can
// pick an optimal one adaptively.
struct YarrSubjectSampler {
    static let sampleSize = 128

    private var samples = [UInt8](repeating: 0, count: Int(YarrBoyerMooreMap.mapSize))
    private var size: UInt8 = 0

    func frequency(_ character: UInt32) -> Int32 {
        if size == 0 {
            return 1
        }
        return Int32(samples[Int(character & YarrBoyerMooreMap.mapMask)]) * Int32(Self.sampleSize) / Int32(size)
    }

    // The caller passes the middle sampleSize characters (YarrJIT.cpp's sampleWindowSize); size counts them in a
    // UInt8, and frequency() scales by sampleSize.
    mutating func sample(_ string: Span<UInt16>) {
        precondition(string.count <= Self.sampleSize, "the sample is wider than sampleSize")
        for index in string.indices {
            add(string[index])
        }
    }

    private mutating func add(_ character: UInt16) {
        size += 1
        samples[Int(UInt32(character) & YarrBoyerMooreMap.mapMask)] += 1
    }
}

// MARK: - Boyer-Moore info

// The candidate characters of each of the first positions of a match.
// The generator holds one, and keeps its bitmaps' buffer across compiles (YarrJITGeneratorSpareBuffers).
struct YarrBoyerMooreInfo: ~Copyable {
    static let maxLength: UInt32 = 32

    private var characters: UniqueArray<YarrBoyerMooreBitmap>
    private var charSize16 = false

    init(_ characters: consuming UniqueArray<YarrBoyerMooreBitmap> = UniqueArray()) {
        self.characters = characters
        self.characters.removeAll()
    }

    // The info of a new search: length empty bitmaps.
    mutating func reset(charSize16: Bool, length: UInt32) {
        assert(length <= Self.maxLength)
        self.charSize16 = charSize16
        characters.removeAll()
        characters.append(addingCount: Int(length)) { $0.append(repeating: YarrBoyerMooreBitmap(), count: Int(length)) }
    }

    consuming func takeCharacters() -> UniqueArray<YarrBoyerMooreBitmap> {
        characters
    }

    var length: UInt32 { UInt32(characters.count) }

    fileprivate mutating func shortenLength(_ length: UInt32) {
        if length <= self.length {
            characters.removeLast(characters.count - Int(length))
        }
    }

    mutating func set(_ index: UInt32, _ character: UInt32) {
        characters[Int(index)].add(charSize16, character)
    }

    mutating func setAll(_ index: UInt32) {
        characters[Int(index)].setAll()
    }

    fileprivate mutating func addCharacters(_ index: UInt32, _ characters: Span<UInt32>) {
        self.characters[Int(index)].addCharacters(charSize16, characters)
    }

    fileprivate mutating func addRanges(_ index: UInt32, _ ranges: Span<CharacterRange>) {
        characters[Int(index)].addRanges(charSize16, ranges)
    }

    private func findBestCharacterSequence(
        _ sampler: YarrSubjectSampler,
        _ numberOfCandidatesLimit: UInt32
    )
        -> (point: Int32, begin: UInt32, end: UInt32)
    {
        var biggestPoint = Int32.min
        var beginResult: UInt32 = 0
        var endResult: UInt32 = 0
        let bitmaps = characters.span
        var index: UInt32 = 0
        while index < length {
            while index < length && bitmaps[Int(index)].count > numberOfCandidatesLimit {
                index += 1
            }
            if index == length {
                break
            }
            let begin = index
            var map = YarrBoyerMooreMap()
            while index < length && bitmaps[Int(index)].count <= numberOfCandidatesLimit {
                map.merge(bitmaps[Int(index)].map)
                index += 1
            }

            var frequency: Int32 = 0
            map.forEachSetBit { character in
                frequency += sampler.frequency(character)
            }

            // Cutoff at 50%. If we could encounter the character more than 50%, then BM search would be useless
            // probably.
            let matchingProbability = Int32(YarrBoyerMooreMap.mapSize / 2) - frequency
            let point = Int32(truncatingIfNeeded: index - begin) &* matchingProbability
            if point > biggestPoint {
                biggestPoint = point
                beginResult = begin
                endResult = index
            }
        }
        return (biggestPoint, beginResult, endResult)
    }

    fileprivate func findWorthwhileCharacterSequenceForLookahead(_ sampler: YarrSubjectSampler) -> (begin: UInt32, end: UInt32)? {
        // If candiates-per-character becomes larger, then sequence is not profitable since this sequence will match
        // against too many characters. But if we limit candiates-per-character smaller, it is possible that we only
        // find very short character sequence. We start with low limit, then enlarging the limit to find more and more
        // profitable character sequence.
        var biggestPoint = Int32.min
        var begin: UInt32 = 0
        var end: UInt32 = 0
        let maxCandidatesPerCharacter: UInt32 = 32
        assert(maxCandidatesPerCharacter < YarrBoyerMooreMap.mapSize)
        var limit: UInt32 = 4
        while limit < maxCandidatesPerCharacter {
            let candidate = findBestCharacterSequence(sampler, limit)
            if candidate.point > biggestPoint {
                biggestPoint = candidate.point
                begin = candidate.begin
                end = candidate.end
            }
            limit *= 2
        }
        if biggestPoint < 0 {
            return nil
        }
        return (begin, end)
    }

    fileprivate func createCandidateBitmap(
        _ begin: UInt32,
        _ end: UInt32
    ) -> (map: YarrBoyerMooreMap, fastCandidates: YarrBoyerMooreFastCandidates) {
        var map = YarrBoyerMooreMap()
        var charactersFastPath = YarrBoyerMooreFastCandidates()
        let bitmaps = characters.span
        for index in Int(begin)..<Int(end) {
            map.merge(bitmaps[index].map)
            charactersFastPath.merge(bitmaps[index].charactersFastPath)
        }
        return (map, charactersFastPath)
    }
}

// collectBoyerMooreInfoFromAlternative's open alternatives and parentheses: the generator's, empty between walks and
// kept across compiles (YarrJITGeneratorSpareBuffers).
struct YarrBoyerMooreCollectStacks: ~Copyable {
    struct OpenAlternative {
        let alternative: PatternAlternativeIndex
        let termCount: Int
        var index = 0
        var cursor: UInt32
    }
    struct OpenParentheses {
        let term: PatternTerm
        let cursor: UInt32
        var nextAlternative = 0
        var minimumCursor: UInt32?
    }

    var alternatives = UniqueArray<OpenAlternative>()
    var parentheses = UniqueArray<OpenParentheses>()
}

// MARK: - Masked alternatives

// SIMD multi-pattern search info for alternation patterns.
// For patterns like /agggtaaa|tttaccct/i, extracts the first 4 bytes of each alternative
// and creates masks for parallel SIMD comparison across multiple starting positions.
//
// Load input at 4 offsets (0,1,2,3), apply mask, compare as 4-byte words.
// This checks 4 consecutive starting positions per 16-byte SIMD register.
//
// FIXME: Currently we are only supporting 2 alternative cases at first, aligned to V8's optimization.
// We will extend it to 1 and 3 later.
struct YarrMaskedAlternativeInfo {
    fileprivate static let maxAlternatives = 2 // Support 2 alternatives initially
    fileprivate static let patternBytes: UInt32 = 4 // Match first 4 bytes
    fileprivate static let thresholdForDistinctCharacters = 16

    // Per-alternative pattern data
    struct Alternative {
        var chars: UInt32 = 0 // First 4 bytes as little-endian uint32
        var mask: UInt32 = 0 // Mask for case-insensitive matching (0xFF = exact, 0xDF = case-insensitive)
    }

    var alternatives = InlineArray<2, Alternative>(repeating: Alternative())
    var numAlternatives: UInt32 = 0
    fileprivate var minPatternLength: UInt32 = 0 // Minimum length across alternatives
}

extension YarrJITGenerator {
    // Compute mask and char value for a character class that makes all members equivalent
    // Returns nil if the class is too complex (e.g., ranges spanning many bits, inverted class)
    private func computeMaskForCharacterClass(
        _ charClass: borrowing CharacterClassView,
        _ ignoreCase: Bool
    ) -> (char: UInt8, mask: UInt8)? {
        // Don't handle inverted classes or classes with ranges for now
        // Only handle simple character sets like [acg] or [cgt]
        if charClass.matches8.isEmpty {
            return nil
        }
        if !charClass.ranges8.isEmpty {
            return nil
        }
        if !charClass.matches32.isEmpty || !charClass.ranges32.isEmpty {
            return nil
        }

        // Collect all characters (and their case variants if ignoreCase)
        // At most thresholdForDistinctCharacters + 2 before the check below returns.
        var chars = InlineArray<18, UInt8>(repeating: 0)
        var charCount = 0
        for index in charClass.matches8.indices {
            let ch = charClass.matches8[index]
            if !isASCII(ch) {
                return nil // ASCII only
            }

            if ignoreCase && isASCIIAlpha(ch) {
                chars[charCount] = UInt8(toASCIILower(ch))
                chars[charCount + 1] = UInt8(toASCIIUpper(ch))
                charCount += 2
            } else {
                chars[charCount] = UInt8(ch)
                charCount += 1
            }

            if charCount > YarrMaskedAlternativeInfo.thresholdForDistinctCharacters {
                return nil
            }
        }

        guard charCount != 0, charCount <= YarrMaskedAlternativeInfo.thresholdForDistinctCharacters else {
            return nil
        }
        let first = chars[0]

        // Compute XOR of all differing bits
        var differingBits: UInt8 = 0
        for index in 1..<charCount {
            differingBits |= first ^ chars[index]
        }

        // Mask clears all differing bits
        let mask = ~differingBits

        // The character value is any character ANDed with the mask (they all produce the same result)
        return (first & mask, mask)
    }

    // Create from a disjunction with exactly 2 fixed alternatives
    // Returns nil if the pattern doesn't qualify for this optimization
    func maskedAlternativeInfo(_ disjunction: Int, _ ignoreCase: Bool) -> YarrMaskedAlternativeInfo? {
        var info = YarrMaskedAlternativeInfo()

        // Only support Latin1 (8-bit) for now
        if charSize16 {
            return nil
        }

        // Need exactly 2 alternatives
        let alternativeCount = pattern.alternativeCount(of: disjunction)
        if alternativeCount != YarrMaskedAlternativeInfo.maxAlternatives {
            return nil
        }

        // Both alternatives must have at least 4 characters and be fixed-size
        info.minPatternLength = UInt32.max
        for i in 0..<alternativeCount {
            let altIndex = PatternAlternativeIndex(disjunction: disjunction, alternative: i)
            let alt = pattern[alternative: altIndex]
            if !alt.hasFixedSize {
                return nil
            }
            if alt.minimumSize < YarrMaskedAlternativeInfo.patternBytes {
                return nil
            }
            info.minPatternLength = min(info.minPatternLength, alt.minimumSize)

            // Extract first 4 characters - can be simple characters or character classes
            var chars: UInt32 = 0
            var mask: UInt32 = 0
            var charIndex: UInt32 = 0
            for t in 0..<pattern.termCount(of: altIndex) {
                let term = pattern[term: altIndex, t]
                if charIndex >= YarrMaskedAlternativeInfo.patternBytes {
                    break
                }
                if term.quantityType != .fixedCount || term.quantityMinCount != 1 {
                    return nil // No quantifiers
                }

                var byteChar: UInt8 = 0
                var byteMask: UInt8 = 0xFF

                switch term.type {
                case .patternCharacter:
                    let ch = term.patternCharacter
                    if !isASCII(ch) {
                        return nil // ASCII only for now
                    }

                    byteChar = UInt8(ch)
                    // Mask: 0xDF for case-insensitive letters, 0xFF for exact match
                    if ignoreCase && isASCIIAlpha(ch) {
                        byteMask = 0xDF // Clear bit 5 to normalize case
                    }
                case .characterClass:
                    // Handle character class by computing a mask that makes all members equivalent
                    if term.invert {
                        return nil // Don't handle inverted classes
                    }
                    guard let classMask = computeMaskForCharacterClass(pattern[classView: term.characterClass], ignoreCase) else {
                        return nil // Class too complex
                    }
                    (byteChar, byteMask) = classMask
                default:
                    return nil // Unsupported term type
                }

                // Build the 4-byte pattern (little-endian)
                chars |= UInt32(byteChar) << (charIndex * 8)
                mask |= UInt32(byteMask) << (charIndex * 8)

                charIndex += 1
            }

            if charIndex < YarrMaskedAlternativeInfo.patternBytes {
                return nil // Not enough characters
            }

            info.alternatives[i].chars = chars
            info.alternatives[i].mask = mask
        }

        info.numAlternatives = 2
        return info
    }
}

// MARK: - Collection

extension YarrJITGenerator {
    // If we have a searching pattern /abcdef/, then we can check the 6th character against a set of {a, b, c, d, e, f}.
    // If it does not match, we can shift 6 characters. We use this strategy since this way can be extended easily to
    // support disjunction, character-class, and ignore-cases. For example, in the case of /(?:abc|def)/, we can check
    // 3rd character against {a, b, c, d, e, f} and shift 3 characters if it does not match.
    //
    // Then, the best way to perform the above shifting is that finding the longest character sequence which does not
    // have many candidates. In the case of /[a-z]aaaaaaa[a-z]/, we can extract "aaaaaaa" sequence and check 8th
    // character against {a}. If it does not match, then we can shift 7 characters (length of "aaaaaaa"). This shifting
    // is better than using "[a-z]aaaaaaa[a-z]" sequence and {a-z} set since {a-z} set will almost always match.
    //
    // We first collect possible characters for each character position. Then, apply heuristics to extract good
    // character sequence from that and construct fast searching with long stride.
    private func collectBoyerMooreInfo(
        _ disjunction: Int,
        _ currentAlternativeIndex: Int,
        _ bmInfo: inout YarrBoyerMooreInfo,
        _ stacks: inout YarrBoyerMooreCollectStacks
    ) -> Bool {
        assert(pattern[disjunction: disjunction].minimumSize != 0)

        // FIXME: Support non-fixed-sized lookahead (e.g. /.*abc/ and extract "abc" sequence).
        // https://bugs.webkit.org/show_bug.cgi?id=228612
        for alternative in currentAlternativeIndex..<pattern.alternativeCount(of: disjunction) {
            let index = PatternAlternativeIndex(disjunction: disjunction, alternative: alternative)
            _ = collectBoyerMooreInfoFromAlternative(index, 0, &bmInfo, &stacks)
        }
        return bmInfo.length != 0
    }

    // The loop of collectBoyerMooreInfo and of collectBoyerMooreInfoFromTerm's parentheses over an alternative's
    // terms: the cursor after them. The open parentheses and alternatives are kept on heap stacks, so the native
    // stack does not grow with their nesting.
    private func collectBoyerMooreInfoFromAlternative(
        _ alternative: PatternAlternativeIndex,
        _ cursor: UInt32,
        _ bmInfo: inout YarrBoyerMooreInfo,
        _ stacks: inout YarrBoyerMooreCollectStacks
    )
        -> UInt32
    {
        typealias OpenAlternative = YarrBoyerMooreCollectStacks.OpenAlternative
        typealias OpenParentheses = YarrBoyerMooreCollectStacks.OpenParentheses
        var alternatives = UniqueArray<OpenAlternative>()
        var parentheses = UniqueArray<OpenParentheses>()
        swap(&alternatives, &stacks.alternatives)
        swap(&parentheses, &stacks.parentheses)
        defer {
            alternatives.removeAll()
            parentheses.removeAll()
            swap(&alternatives, &stacks.alternatives)
            swap(&parentheses, &stacks.parentheses)
        }
        alternatives.append(OpenAlternative(alternative: alternative, termCount: pattern.termCount(of: alternative), cursor: cursor))

        while let top = alternatives.indices.last {
            if alternatives[top].index < alternatives[top].termCount && alternatives[top].cursor < bmInfo.length {
                let term = pattern[term: alternatives[top].alternative, alternatives[top].index]
                let termCursor = alternatives[top].cursor
                if term.type == .parenthesesSubpattern && collectsBoyerMooreInfoFromParentheses(term) {
                    parentheses.append(OpenParentheses(term: term, cursor: termCursor))
                } else if let nextCursor = collectBoyerMooreInfoFromTerm(term, termCursor, &bmInfo) {
                    alternatives[top].cursor = nextCursor
                    alternatives[top].index += 1
                    continue
                } else {
                    bmInfo.shortenLength(termCursor)
                    alternatives[top].index = alternatives[top].termCount
                    continue
                }
            } else {
                // The alternative is done: its cursor goes to its parentheses, or is the result.
                let alternativeCursor = alternatives.removeLast().cursor
                guard let group = parentheses.indices.last else {
                    return alternativeCursor
                }
                if let current = parentheses[group].minimumCursor {
                    if current != alternativeCursor {
                        // Alternatives have different size.
                        // Let's say we have /(aaa|b)c/. Then, we would like to create BM info,
                        //
                        //     offset     0 1
                        //     characters a a
                        //                b c
                        //
                        // And we do not want to create 2, 3, 4 offsets since it changes based on whether we pick "aaa"
                        // or "b". So, when we encounter (aaa|b), after applying each alternative to BMInfo, we cut
                        // BMInfo candidate length with the shortest + 1 size, in this case "2".
                        let shortest = min(current, alternativeCursor)
                        parentheses[group].minimumCursor = shortest
                        bmInfo.shortenLength(shortest + 1)
                    }
                } else {
                    parentheses[group].minimumCursor = alternativeCursor
                }
            }

            // Collect from the open parentheses' next alternative, or finish them.
            let group = parentheses.count - 1
            let disjunction = parentheses[group].term.parentheses.disjunction
            if parentheses[group].nextAlternative < pattern.alternativeCount(of: disjunction) {
                let next = PatternAlternativeIndex(disjunction: disjunction, alternative: parentheses[group].nextAlternative)
                parentheses[group].nextAlternative += 1
                alternatives.append(
                    OpenAlternative(alternative: next, termCount: pattern.termCount(of: next), cursor: parentheses[group].cursor)
                )
                continue
            }
            let finished = parentheses.removeLast()
            var cursorAfter = finished.cursor
            if finished.term.quantityType == .fixedCount {
                guard let minimumCursor = finished.minimumCursor else {
                    preconditionFailure("a disjunction without an alternative")
                }
                cursorAfter = minimumCursor
            } else {
                // Let's see /(aaaa|bbbb)?c/. In this case, we do not update the cursor since "(aaaa|bbbb)" is optional.
                // And let's shorten the candidate to "1" in this case since we do not want to apply "c" to all possible
                // subsequent cases.
                bmInfo.shortenLength(finished.cursor + 1)
            }
            alternatives[alternatives.count - 1].cursor = cursorAfter
            alternatives[alternatives.count - 1].index += 1
        }
        preconditionFailure("the outermost alternative returns its cursor")
    }

    // Whether collectBoyerMooreInfoFromTerm collects from a parentheses term's alternatives.
    private func collectsBoyerMooreInfoFromParentheses(_ term: PatternTerm) -> Bool {
        // Right now, we only support /(...)/ or /(...)?/ case.
        if term.quantityType != .fixedCount && term.quantityType != .greedy {
            return false
        }
        if term.quantityMaxCount != 1 {
            return false
        }
        if term.matchDirection != .forward {
            return false
        }
        return !term.invert
    }

    // The cursor after the term, or nil when the term ends the collection. The parentheses it collects from are
    // collectBoyerMooreInfoFromAlternative's.
    private func collectBoyerMooreInfoFromTerm(_ term: PatternTerm, _ cursor: UInt32, _ bmInfo: inout YarrBoyerMooreInfo) -> UInt32? {
        switch term.type {
        case .assertionBOL, .assertionEOL, .assertionBOI, .assertionEOI, .assertionWordBoundary, .parentheticalAssertion:
            // Conservatively say any assertions just match.
            return cursor

        case .numberedBackReference, .namedBackReference:
            return nil

        case .numberedForwardReference, .namedForwardReference:
            return cursor

        case .parenthesesSubpattern:
            return nil

        case .dotStarEnclosure:
            return nil

        case .characterClass:
            if term.quantityType != .fixedCount && term.quantityType != .greedy {
                return nil
            }
            if term.quantityMaxCount != 1 && term.quantityType != .fixedCount {
                return nil
            }
            if term.inputPosition != cursor {
                return nil
            }
            let characterClass = characterClass(of: term)
            // In Unicode mode, a class which can match a non-BMP code point consumes one or two code
            // units, so the offsets of subsequent terms are not fixed. End the BM window here to avoid
            // false negatives (e.g. /(.A)\1/u).
            if decodeSurrogatePairs && (term.invert || characterClass.hasNonBMPCharacters) {
                return nil
            }
            return collectBoyerMooreInfoRepeating(term, cursor, &bmInfo) { bmInfo, index in
                if term.invert || characterClass.anyCharacter {
                    bmInfo.setAll(index)
                    return
                }
                let view = pattern[classView: characterClass]
                if !characterClass.ranges32.isEmpty {
                    bmInfo.addRanges(index, view.ranges32)
                }
                if !characterClass.matches32.isEmpty {
                    bmInfo.addCharacters(index, view.matches32)
                }
                if !characterClass.ranges8.isEmpty {
                    bmInfo.addRanges(index, view.ranges8)
                }
                if !characterClass.matches8.isEmpty {
                    bmInfo.addCharacters(index, view.matches8)
                }
            }

        case .patternCharacter:
            if term.quantityType != .fixedCount && term.quantityType != .greedy {
                return nil
            }
            if term.quantityMaxCount != 1 && term.quantityType != .fixedCount {
                return nil
            }
            if term.inputPosition != cursor {
                return nil
            }
            if utf16Length(term.patternCharacter) != 1 && decodeSurrogatePairs {
                return nil
            }
            // For case-insesitive compares, non-ascii characters that have different
            // upper & lower case representations are already converted to a character class.
            let character = term.patternCharacter
            assert(
                !term.ignoreCase || isASCIIAlpha(character)
                    || CanonicalizationRange(for: character, unicode: pattern.eitherUnicode).type == .unique
            )
            return collectBoyerMooreInfoRepeating(term, cursor, &bmInfo) { bmInfo, index in
                if term.ignoreCase && isASCIIAlpha(character) {
                    bmInfo.set(index, toASCIIUpper(character))
                    bmInfo.set(index, toASCIILower(character))
                } else {
                    bmInfo.set(index, character)
                }
            }
        }
    }

    // A character or class term's positions: a fixed count adds one per repetition up to the info's length; a
    // greedy term adds one and ends the info after it.
    private func collectBoyerMooreInfoRepeating(
        _ term: PatternTerm,
        _ cursor: UInt32,
        _ bmInfo: inout YarrBoyerMooreInfo,
        _ add: (inout YarrBoyerMooreInfo, UInt32) -> Void
    ) -> UInt32 {
        var cursor = cursor
        if term.quantityType == .fixedCount {
            var i: UInt32 = 0
            while i < term.quantityMaxCount && cursor < bmInfo.length {
                add(&bmInfo, cursor)
                cursor += 1
                i += 1
            }
            return cursor
        }

        // If this is greedy one-character pattern "a?", we should not increase cursor.
        // If we see greedy pattern, then we cut bmInfo here to avoid possibility explosion.
        add(&bmInfo, cursor)
        bmInfo.shortenLength(cursor + 1)
        return cursor
    }
}

// MARK: - Start-position searches

extension YarrJITGenerator {
    // opCompileBody's YarrBoyerMooreInfo and YarrMaskedAlternativeInfo for the repeated alternatives' BodyAlternativeBegin.
    mutating func opCompileBodyStartSearches(_ currentAlternativeIndex: Int) {
        let disjunction = YarrPatternModel.body
        let disjunctionMinimumSize = pattern[disjunction: disjunction].minimumSize
        // Collect BoyerMooreInfo if it is possible and profitable. BoyerMooreInfo will be used to emit fast skip path
        // with large stride at the beginning of the body alternatives. We do not emit these fast path when RegExp has
        // sticky flag. Sticky case does not need this since it fails when the body alternatives fail to match with the
        // current offset.
        var bmInfo = YarrBoyerMooreInfo()
        var stacks = YarrBoyerMooreCollectStacks()
        swap(&bmInfo, &boyerMooreInfo)
        swap(&stacks, &boyerMooreCollectStacks)
        bmInfo.reset(charSize16: charSize16, length: min(disjunctionMinimumSize, YarrBoyerMooreInfo.maxLength))
        let collected = collectBoyerMooreInfo(disjunction, currentAlternativeIndex, &bmInfo, &stacks)
        swap(&bmInfo, &boyerMooreInfo)
        swap(&stacks, &boyerMooreCollectStacks)
        if collected {
            bodyAlternativeBoyerMooreOpIndex = ops.count - 1
            usesT2 = true
            subjectSampler.sample(sampleString.span)
        }

        #if arch(arm64) || arch(x86_64)
        // Try multi-pattern SIMD search for alternations with 2 fixed alternatives
        // This is more effective than bitmap lookahead for patterns like /agggtaaa|tttaccct/i
        if !pattern.eitherUnicode && !charSize16 && pattern.alternativeCount(of: disjunction) >= 2 {
            if let maskedInfo = maskedAlternativeInfo(disjunction, pattern.ignoreCase) {
                if verboseCompilation {
                    let alternatives = pattern.alternativeCount(of: disjunction)
                    verboseCompilationLog +=
                        "Found multi-pattern SIMD candidate: \(alternatives) alternatives, minLen=\(maskedInfo.minPatternLength)\n"
                }
                bodyAlternativeMaskedAlternativeInfo = (ops.count - 1, maskedInfo)
            }
        }
        #endif
    }

    #if arch(arm64) || arch(x86_64)
    // emitStartPositionPrefilters' multi-pattern SIMD search.
    mutating func emitMultiPatternSIMDSearchPrefilter(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ minimumSize: UInt32,
        _ info: YarrMaskedAlternativeInfo
    ) {
        var matched = context.jumpList()
        guard
            let simdResult = generateMultiPatternSIMDSearch(
                &context,
                info: info,
                checkedOffset: ops[opIndex].checkedOffset,
                matched: &matched
            )
        else {
            assert(matched.isEmpty)
            return
        }

        // If SIMD search was generated, use backtrack entry as reentry point.
        // The backtrack entry re-computes the SIMD threshold which gets clobbered
        // by the scalar loop's use of regT1 as a scratch register.
        usesSIMD = true
        context.setReentry(op: opIndex, simdResult.backtrackTarget)

        // Scalar loop fell through (out of input). Do not enter the
        // body; index would be past length and the body would OOB.
        setMatchStartBeforeAlternative(&context, minimumSize)
        let outOfInput = context.jump()
        context.append(op: opIndex, outOfInput)

        context.link(matched)
        setMatchStartBeforeAlternative(&context, minimumSize)
    }
    #endif

    // emitStartPositionPrefilters' Boyer-Moore search.
    // Emit fast skip path with stride if we have BoyerMooreInfo.
    mutating func emitBoyerMoorePrefilter(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ minimumSize: UInt32
    ) {
        guard let (beginIndex, endIndex) = boyerMooreInfo.findWorthwhileCharacterSequenceForLookahead(subjectSampler) else {
            if verboseCompilation {
                verboseCompilationLog += "BM search candidates were not efficient enough. Not using BM search\n"
            }
            return
        }
        assert(endIndex <= minimumSize)

        let (map, charactersFastPath) = boyerMooreInfo.createCandidateBitmap(beginIndex, endIndex)
        // If candiate characters are <= 2, checking each is better than using vector.
        // Patterns like /[]/ have zero candidates. Since it is rare, we do not do nothing for now.
        if map.count == 0 {
            return
        }
        var matched = context.jumpList()

        let strideLength = endIndex - beginIndex
        let checkedOffset = ops[opIndex].checkedOffset
        #if arch(arm64) || arch(x86_64)
        // Try SIMD nibble table optimization first for any number of candidates.
        // This includes the scalar loop internally for tail processing,
        // following the same pattern as generateMultiPatternSIMDSearch.
        if let simdResult = generateBitInTableSIMDSearch(
            &context,
            map: map,
            fastCandidates: charactersFastPath,
            strideLength: strideLength,
            endIndex: endIndex,
            checkedOffset: checkedOffset,
            matched: &matched
        ) {
            usesSIMD = true
            context.setReentry(op: opIndex, simdResult.backtrackTarget)
            if verboseCompilation {
                verboseCompilationLog += "Using SIMD nibble table lookahead count:(\(map.count)),range:[\(beginIndex), \(endIndex))\n"
            }

            // Handle failure path - out of characters
            // After scalar loop exhausts, we fall through here
            setMatchStartBeforeAlternative(&context, minimumSize)
            let outOfInput = context.jump()
            context.append(op: opIndex, outOfInput)

            // Handle match path
            context.link(matched)
            setMatchStartBeforeAlternative(&context, minimumSize)
            return
        }
        #endif

        // SIMD not available or returned nullopt - use scalar-only paths
        generateBoyerMooreScalarLoop(
            &context,
            map: map,
            fastCandidates: charactersFastPath,
            strideLength: strideLength,
            endIndex: endIndex,
            checkedOffset: checkedOffset,
            matched: &matched
        )

        // Fallthrough if out-of-length failure happens.

        // If the pattern size is not fixed, then store the start index for use if we match.
        // This is used for adjusting match-start when we failed to find the start with BoyerMoore search.
        setMatchStartBeforeAlternative(&context, minimumSize)
        let outOfInput = context.jump()
        context.append(op: opIndex, outOfInput)

        context.link(matched)
        // If the pattern size is not fixed, then store the start index for use if we match.
        // This is used for adjusting match-start when we start pattern matching with the updated index
        // by BoyerMoore search.
        setMatchStartBeforeAlternative(&context, minimumSize)
    }
}
