//
// Copyright (C) 2009-2026 Apple Inc. All rights reserved.
// Copyright (C) 2019-2026 the V8 project authors. All rights reserved.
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
//

internal import JSCSwiftBoundary

// Code generation for pattern character and character class terms, and the reads and class matchers they use.

// MARK: - Registers, conditions and constants

/// The constants the character and character class terms use. errorCodePoint and surrogateTagMask are YarrJIT.cpp's,
/// which static_asserts them.
enum YarrJITTermConstants {
    static let errorCodePoint: Int32 = -1
    static let surrogateTagMask = Int32(bitPattern: 0xfc00_fc00)
    static let surrogatePairTags = Int32(bitPattern: 0xdc00_d800)
    fileprivate static let surrogateTagShiftedRight11: Int32 = 0xd800 >> 11
    static let quantifyInfinite = UInt32.max
    // A greedy or non-greedy term's frame slots: its begin index and its match count.
    fileprivate static let backTrackInfoBeginIndex: UInt32 = 0
    fileprivate static let backTrackInfoMatchAmountIndex: UInt32 = 1
    fileprivate static let maximumCharacterClassSizeForBitTest = UInt32(UInt.bitWidth)
    fileprivate static let minimumCharacterClassSizeForBitTable = 128
}

/// Where a term's comparison sends a match and a failure, as the indices of the ops whose jumps receive them.
struct YarrJITMatchTargets {
    enum PreferredTarget: UInt8 {
        case noPreference = 0
        case preferMatchSucceeded = 1
        case preferMatchFailed = 2

        static let matchFailFallThrough = PreferredTarget.preferMatchSucceeded
        static let matchSuccessFallThrough = PreferredTarget.preferMatchFailed
    }

    var succeeded: Int?
    var failed: Int?
    var preferredTarget = PreferredTarget.noPreference

    fileprivate var hasSucceedTarget: Bool { succeeded != nil }
}

// MARK: - Term predicates

extension YarrJITGenerator {
    func term(_ opIndex: Int) -> PatternTerm {
        term(of: ops[opIndex])
    }

    @inline(always)
    func term(of op: borrowing YarrOp) -> PatternTerm {
        guard let (alternativeIndex, index) = op.term else {
            preconditionFailure("a term op without its term")
        }
        return pattern[term: alternativeIndex, index]
    }

    @inline(always)
    func characterClass(of term: PatternTerm) -> CharacterClass {
        pattern[characterClass: term.characterClass]
    }

    // For a class holding only non-surrogate BMP code points, the code unit at the current position is a
    // member exactly when the decoded code point would be: a surrogate code unit, a decoded non-BMP code
    // point and errorCodePoint all lie outside of such a class.
    private func shouldReadRawCodeUnitForCharacterClassTerm(_ term: PatternTerm) -> Bool {
        assert(term.type == .characterClass)
        return !decodeSurrogatePairs || (!term.invert && pattern.hasOnlyNonSurrogateBMPCharacters(characterClass(of: term)))
    }

    // bitTableFor()'s size test. addCharacterClassBitTable returns nil when there is no code block.
    private func wantsBitTable(_ characterClass: borrowing CharacterClassView) -> Bool {
        if !charSize16 {
            return false
        }
        var coveredEntries = characterClass.matches8.count + characterClass.ranges8.count
        coveredEntries += Self.prefixCount(characterClass.matches32) { $0 < CharacterClassBitTable.maxLimit }
        coveredEntries += Self.prefixCount(characterClass.ranges32) { $0.begin < CharacterClassBitTable.maxLimit }
        return coveredEntries >= YarrJITTermConstants.minimumCharacterClassSizeForBitTable
    }

    // The number of leading entries that satisfy the predicate.
    private static func prefixCount<Element>(_ entries: Span<Element>, while predicate: (Element) -> Bool) -> Int {
        var count = 0
        while count < entries.count && predicate(entries[count]) {
            count += 1
        }
        return count
    }
}

// MARK: - Pattern and character class predicates

extension YarrPatternModel {
    fileprivate func isFixedWidthCharacterClass(_ term: PatternTerm) -> Bool {
        term.type == .characterClass && self[characterClass: term.characterClass].hasOneCharacterSize && !term.invert
    }

    // The class's 32-bit lists are read only when its descriptor has some.
    fileprivate func hasOnlyNonSurrogateBMPCharacters(_ characterClass: CharacterClass) -> Bool {
        if characterClass.hasStrings || !characterClass.hasOnlyBMPCharacters {
            return false
        }
        if characterClass.matches32.isEmpty && characterClass.ranges32.isEmpty {
            return true
        }
        let view = self[classView: characterClass]
        for index in view.matches32.indices where isSurrogate(view.matches32[index]) {
            return false
        }
        for index in view.ranges32.indices {
            let range = view.ranges32[index]
            if range.end >= 0xd800 && range.begin <= 0xdfff {
                return false
            }
        }
        return true
    }

    // The lead surrogate every code point of a class of non-BMP code points and no strings shares, if there is one.
    // The class's lists are read only for such a class.
    func sharedLeadSurrogate(_ characterClass: CharacterClass) -> UInt16? {
        if !characterClass.hasOnlyNonBMPCharacters || characterClass.hasStrings {
            return nil
        }
        let view = self[classView: characterClass]
        assert(view.matches8.isEmpty)
        assert(view.ranges8.isEmpty)

        var commonLeadSurrogate: UInt16?
        for index in view.matches32.indices {
            assert(!isBMP(view.matches32[index]))
            let lead = leadSurrogate(view.matches32[index])
            if commonLeadSurrogate == nil {
                commonLeadSurrogate = lead
            } else if lead != commonLeadSurrogate {
                return nil
            }
        }

        for index in view.ranges32.indices {
            let range = view.ranges32[index]
            assert(!isBMP(range.begin))
            assert(!isBMP(range.end))
            let leadSurrogateBegin = leadSurrogate(range.begin)
            let leadSurrogateEnd = leadSurrogate(range.end)
            if leadSurrogateBegin != leadSurrogateEnd {
                return nil
            }

            if commonLeadSurrogate == nil {
                commonLeadSurrogate = leadSurrogateBegin
            } else if leadSurrogateBegin != commonLeadSurrogate {
                return nil
            }
        }

        return commonLeadSurrogate
    }
}

extension CharacterClassView {
    fileprivate var onlyRange: CharacterRange {
        ranges8.isEmpty ? ranges32[0] : ranges8[0]
    }

    // A class of the trail surrogates of this class's 32-bit entries, whose lists are appended to `pool`.
    fileprivate func trailsOnlyClass(into pool: inout CharacterClassPool) -> CharacterClass {
        var trailMatches: [UInt32] = []
        for index in matches32.indices {
            assert(!isBMP(matches32[index]))
            trailMatches.append(UInt32(trailSurrogate(matches32[index])))
        }
        var trailRanges: [CharacterRange] = []
        for index in ranges32.indices {
            let range = ranges32[index]
            assert(!isBMP(range.begin))
            assert(!isBMP(range.end))
            trailRanges.append(CharacterRange(UInt32(trailSurrogate(range.begin)), UInt32(trailSurrogate(range.end))))
        }
        trailMatches.sort()
        trailRanges.sort { $0.begin < $1.begin }
        var destination = CharacterClass()
        destination.matches32 = pool.appendMatches(trailMatches)
        destination.ranges32 = pool.appendRanges(trailRanges)
        return destination
    }
}

// MARK: - The backtracking state

// This class encapsulates information about the state of code generation
// whilst generating the code for backtracking, when a term fails to match.
// Upon entry to code generation of the backtracking code for a given node,
// the Backtracking state will hold references to all control flow sources
// that are outputs in need of further backtracking from the prior node
// generated (which is the subsequent operation in the regular expression,
// and in ops, since we generated backtracking backwards).
// These references to control flow take the form of:
//  - A jump list of jumps, to be linked to code that will backtrack them
//    further.
//  - A set of DataLabelPtr values, to be populated with values to be
//    treated effectively as return addresses backtracking into complex
//    subpatterns.
//  - A flag indicating that the current sequence of generated code up to
extension YarrJITGenerator {
    // Add a jump or jumps, a return address, or set the flag indicating
    // that the current 'fallthrough' control flow requires backtracking.
    mutating func backtrackingAppend(_ context: inout YarrJITContext, jumpsOf opIndex: Int) {
        context.appendLaterFailures(op: opIndex)
    }

    mutating func backtrackingAppend(_ context: inout YarrJITContext, _ jump: consuming YarrJITJump) {
        context.appendLaterFailure(jump)
    }

    mutating func backtrackingFallthrough(_ context: inout YarrJITContext) {
        assert(!context.pendingFallthrough)
        context.pendingFallthrough = true
    }

    // These methods clear the backtracking state, either linking to the
    // current location, a provided label, or copying the backtracking out
    // to a JumpList. All actions may require code generation to take place,
    // and as such are passed a pointer to the assembler.
    mutating func backtrackingLink(_ context: inout YarrJITContext, _ opIndex: Int) {
        if context.hasPendingReturns {
            let here = context.label()
            context.linkPendingReturns(to: here)
        }
        context.linkLaterFailures()
        context.pendingFallthrough = false
        if traceExecution {
            context.traceExecution(opIndex, ops[opIndex].op, backtrack: true, index: regs.index)
        }
    }

    mutating func backtrackingLink(_ context: inout YarrJITContext, to label: YarrJITLabel) {
        if context.hasPendingReturns {
            context.linkPendingReturns(to: label)
        }
        if context.pendingFallthrough {
            jump(&context, to: label)
        }
        context.linkLaterFailures(to: label)
        context.pendingFallthrough = false
    }

    mutating func backtrackingTake(_ context: inout YarrJITContext, into jumpList: inout YarrJITJumpList) {
        if context.hasPendingReturns {
            let here = context.label()
            context.linkPendingReturns(to: here)
            context.pendingFallthrough = true
        }
        if context.pendingFallthrough {
            jumpList.append(context.jump(), &context)
        }
        context.takeLaterFailures(into: &jumpList)
        context.pendingFallthrough = false
    }

    // This method provides a default implementation of backtracking common
    // to many terms; terms commonly jump out of the forwards  matching path
    // on any failed conditions, and add these jumps to the op's jumps list. If
    // no special handling is required we can often just backtrack to the op's jumps.
    mutating func backtrackTermDefault(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackingAppend(&context, jumpsOf: opIndex)
    }
}

// MARK: - Input position and frame

extension YarrJITGenerator {
    func advance(_ context: inout YarrJITContext, _ position: YarrJITGPR, trusted count: Int32) {
        if direction == .backward {
            context.sub32(count, position)
        } else {
            context.add32(count, position)
        }
    }

    func advance(_ context: inout YarrJITContext, _ position: YarrJITGPR, register count: YarrJITGPR) {
        if direction == .backward {
            context.sub32(count, position)
        } else {
            context.add32(count, position)
        }
    }

    func consumeIndex(_ context: inout YarrJITContext, trusted count: Int32) {
        advance(&context, regs.index, trusted: count)
    }

    func rewindIndex(_ context: inout YarrJITContext, trusted count: Int32) {
        if direction == .backward {
            context.add32(count, regs.index)
        } else {
            context.sub32(count, regs.index)
        }
    }

    func rewindIndex(_ context: inout YarrJITContext, register count: YarrJITGPR) {
        if direction == .backward {
            context.add32(count, regs.index)
        } else {
            context.sub32(count, regs.index)
        }
    }

    func positionFromIndex(_ context: inout YarrJITContext, _ negativeOffset: UInt32, _ destination: YarrJITGPR) {
        if direction == .backward {
            context.add32BlindedImmRegReg(Int32(bitPattern: negativeOffset), regs.index, destination)
        } else {
            context.sub32RegBlindedImmReg(regs.index, Int32(bitPattern: negativeOffset), destination)
        }
    }

    @_lifetime(copy context)
    func atEndOfInput(_ context: inout YarrJITContext) -> YarrJITJump {
        if direction == .backward {
            return context.branchTest32(YarrJITResultCondition.zero, regs.index)
        }
        return context.branch32(Cond.equal, regs.index, regs.length)
    }

    @_lifetime(copy context)
    private func notAtEndOfInput(_ context: inout YarrJITContext) -> YarrJITJump {
        if direction == .backward {
            return context.branchTest32(YarrJITResultCondition.nonZero, regs.index)
        }
        return context.branch32(Cond.notEqual, regs.index, regs.length)
    }

    mutating func negativeOffsetIndexedAddress(
        _ context: inout YarrJITContext,
        _ negativeCharacterOffset: UInt32,
        _ tempReg: YarrJITGPR
    ) -> YarrJITBaseIndex {
        negativeOffsetIndexedAddress(&context, negativeCharacterOffset, tempReg, regs.index)
    }

    mutating func negativeOffsetIndexedAddress(
        _ context: inout YarrJITContext,
        _ negativeCharacterOffset: UInt32,
        _ tempReg: YarrJITGPR,
        _ indexReg: YarrJITGPR
    ) -> YarrJITBaseIndex {
        var base = regs.input

        var characterOffset = direction == .backward ? Int64(negativeCharacterOffset) - 1 : -Int64(negativeCharacterOffset)

        // MacroAssembler::BaseIndex() addressing can take a int32_t offset. Given that we can have a regular
        // expression that has unsigned character offsets, MacroAssembler::BaseIndex's signed offset is insufficient
        // for addressing in extreme cases where we might underflow. Therefore we check to see if
        // negativeCharacterOffset will underflow directly or after converting for 16 bit characters.
        // If so, we do our own address calculating by adjusting the base, using the result register
        // as a temp address register.
        let maximumOffsetForCharacterSize: Int64 = charSize16 ? 0x3fff_ffff : 0x7fff_ffff
        let offsetAdjustAmount: Int32 = 0x4000_0000
        func offsetIsTooLarge(_ characterOffset: Int64) -> Bool {
            characterOffset < -maximumOffsetForCharacterSize || characterOffset > maximumOffsetForCharacterSize
        }
        if offsetIsTooLarge(characterOffset) {
            base = tempReg
            context.move(regs.input, base)
            while offsetIsTooLarge(characterOffset) {
                for _ in 0..<(charSize16 ? 2 : 1) {
                    if characterOffset < 0 {
                        context.subPtrImmReg(offsetAdjustAmount, base)
                    } else {
                        context.addPtrImmReg(offsetAdjustAmount, base)
                    }
                }
                characterOffset += characterOffset < 0 ? Int64(offsetAdjustAmount) : -Int64(offsetAdjustAmount)
            }
        }

        if !charSize16 {
            return YarrJITBaseIndex(base: base, index: indexReg, scale: YarrJITScale.timesOne, offset: Int32(characterOffset))
        }
        return YarrJITBaseIndex(base: base, index: indexReg, scale: YarrJITScale.timesTwo, offset: Int32(characterOffset) * 2)
    }

    // frameAddress: the frame is addressed from the call frame register, below the callee saves, or from the stack
    // pointer for the inlined test.
    func frameOffset(_ frameLocation: UInt32) -> (base: YarrJITGPR, offset: Int32) {
        // Cannot overflow: a frame location is below the frame's size in slots, whose product by 8
        // alignCallFrameSizeInBytes already computed, and a frame over 0xffffff bytes is rejected before any code is
        // emitted.
        let slot = Int32(frameLocation * 8)
        if executionMode == .inlineTest {
            return (Regs.stackPointerRegister, slot)
        }
        return (Regs.callFrameRegister, -(stackSizeForCalleeSaves + Int32(callFrameSizeInBytes)) + slot)
    }

    func storeToFrame(_ context: inout YarrJITContext, _ reg: YarrJITGPR, _ frameLocation: UInt32) {
        let address = frameOffset(frameLocation)
        context.storePtr(reg, address.base, address.offset)
    }

    func loadFromFrame(_ context: inout YarrJITContext, _ frameLocation: UInt32, _ reg: YarrJITGPR) {
        let address = frameOffset(frameLocation)
        context.loadPtr(address.base, address.offset, reg)
    }
}

// MARK: - Character reads

extension YarrJITGenerator {
    mutating func tryReadUnicodeChar(_ context: inout YarrJITContext, _ address: YarrJITBaseIndex, _ resultReg: YarrJITGPR) {
        assert(charSize16)

        context.getEffectiveAddress(address, regs.regUnicodeInputAndTrail)

        tryReadUnicodeCharImpl(&context, resultReg)
    }

    private mutating func tryReadUnicodeCharImpl(_ context: inout YarrJITContext, _ resultReg: YarrJITGPR) {
        var slowCases = context.jumpList()
        var done = context.jumpList()

        if resultReg != regs.regT0 {
            context.swapRegReg(regs.regT0, resultReg)
        }

        // A code unit that is not a surrogate is a BMP code point on its own.
        context.load16Unaligned(regs.regUnicodeInputAndTrail, 0, resultReg)
        context.urshift32(resultReg, 11, regs.unicodeAndSubpatternIdTemp)
        done.append(
            context.branch32(Cond.notEqual, regs.unicodeAndSubpatternIdTemp, YarrJITTermConstants.surrogateTagShiftedRight11),
            &context
        )

        // The first character is a surrogate. Check if we can read the trailing code unit as well.
        context.add64(4, regs.regUnicodeInputAndTrail, regs.unicodeAndSubpatternIdTemp)
        slowCases.append(context.branchPtr(Cond.above, regs.unicodeAndSubpatternIdTemp, regs.endOfStringAddress), &context)

        // Load the pair. If it is a proper surrogate pair, compute the non-BMP codepoint.
        context.load32(regs.regUnicodeInputAndTrail, 0, resultReg)
        context.and32(YarrJITTermConstants.surrogateTagMask, resultReg, regs.unicodeAndSubpatternIdTemp)
        slowCases.append(
            context.branch32(Cond.notEqual, regs.unicodeAndSubpatternIdTemp, YarrJITTermConstants.surrogatePairTags),
            &context
        )

        // Create the UTF32 character from the surrogate pair.
        #if arch(arm64)
        context.urshift32(resultReg, 16, regs.unicodeAndSubpatternIdTemp)
        context.insertBitField32(resultReg, 10, 10, regs.unicodeAndSubpatternIdTemp)
        context.add32(0x10000, regs.unicodeAndSubpatternIdTemp, resultReg)
        #else
        context.and32(0xffff, resultReg, regs.unicodeAndSubpatternIdTemp)
        context.lshift32(10, regs.unicodeAndSubpatternIdTemp)
        context.urshift32(resultReg, 16, resultReg)
        // U16_SURROGATE_OFFSET is (0xd800 << 10) + 0xdc00 - 0x10000.
        context.getEffectiveAddress(
            YarrJITBaseIndex(
                base: regs.unicodeAndSubpatternIdTemp,
                index: resultReg,
                scale: YarrJITScale.timesOne,
                offset: -((0xd800 << 10) + 0xdc00 - 0x10000)
            ),
            resultReg
        )
        #endif

        done.append(context.jump(), &context)

        context.link(slowCases)
        flushVerboseCompilationLog(&context)
        context.nearCallTryReadUnicodeCharSlowThunk()
        context.link(done)

        if resultReg != regs.regT0 {
            context.swapRegReg(regs.regT0, resultReg)
        }
    }

    private mutating func tryReadUnicodeCharBackward(_ context: inout YarrJITContext, _ address: YarrJITBaseIndex, _ resultReg: YarrJITGPR)
    {
        assert(charSize16)
        assert(direction == .backward)

        var done = context.jumpList()

        context.getEffectiveAddress(address, regs.regUnicodeInputAndTrail)
        context.load16Unaligned(regs.regUnicodeInputAndTrail, 0, resultReg)
        context.urshift32(resultReg, 11, regs.unicodeAndSubpatternIdTemp)
        done.append(
            context.branch32(Cond.notEqual, regs.unicodeAndSubpatternIdTemp, YarrJITTermConstants.surrogateTagShiftedRight11),
            &context
        )
        let isLeadSurrogate = context.branchTest32(YarrJITResultCondition.zero, resultReg, 0x400)

        done.append(context.branchPtr(Cond.belowOrEqual, regs.regUnicodeInputAndTrail, regs.input), &context)
        context.load16Unaligned(regs.regUnicodeInputAndTrail, -2, regs.unicodeAndSubpatternIdTemp)
        context.sub32(0xd800, regs.unicodeAndSubpatternIdTemp)
        done.append(context.branch32(Cond.aboveOrEqual, regs.unicodeAndSubpatternIdTemp, 0x400), &context)
        #if arch(arm64)
        context.insertBitField32(regs.unicodeAndSubpatternIdTemp, 10, 10, resultReg)
        context.add32(0x10000, resultReg)
        #else
        context.lshift32(10, regs.unicodeAndSubpatternIdTemp)
        context.getEffectiveAddress(
            YarrJITBaseIndex(
                base: regs.unicodeAndSubpatternIdTemp,
                index: resultReg,
                scale: YarrJITScale.timesOne,
                offset: 0x10000 - 0xdc00
            ),
            resultReg
        )
        #endif
        done.append(context.jump(), &context)

        // A leading surrogate followed by a trailing surrogate is the middle of a code point, which reads as
        // errorCodePoint like it does forward.
        context.link(isLeadSurrogate)
        context.add64(4, regs.regUnicodeInputAndTrail, regs.unicodeAndSubpatternIdTemp)
        done.append(context.branchPtr(Cond.above, regs.unicodeAndSubpatternIdTemp, regs.endOfStringAddress), &context)
        context.load16Unaligned(regs.regUnicodeInputAndTrail, 2, regs.unicodeAndSubpatternIdTemp)
        context.and32(0xfc00, regs.unicodeAndSubpatternIdTemp)
        done.append(context.branch32(Cond.notEqual, regs.unicodeAndSubpatternIdTemp, 0xdc00), &context)
        context.move32Imm(YarrJITTermConstants.errorCodePoint, resultReg)

        context.link(done)
    }

    mutating func readCharacter(_ context: inout YarrJITContext, _ negativeCharacterOffset: UInt32, _ resultReg: YarrJITGPR) {
        readCharacter(&context, negativeCharacterOffset, resultReg, regs.index)
    }

    mutating func readCharacter(
        _ context: inout YarrJITContext,
        _ negativeCharacterOffset: UInt32,
        _ resultReg: YarrJITGPR,
        _ indexReg: YarrJITGPR
    ) {
        let address = negativeOffsetIndexedAddress(&context, negativeCharacterOffset, resultReg, indexReg)

        if !charSize16 {
            context.load8(address, resultReg)
        } else if !decodeSurrogatePairs {
            context.load16Unaligned(address, resultReg)
        } else if direction == .backward {
            tryReadUnicodeCharBackward(&context, address, resultReg)
        } else {
            tryReadUnicodeChar(&context, address, resultReg)
        }
    }

    private mutating func readCharacterForCharacterClassTerm(
        _ context: inout YarrJITContext,
        _ negativeCharacterOffset: UInt32,
        _ resultReg: YarrJITGPR,
        _ indexReg: YarrJITGPR,
        _ term: PatternTerm
    ) {
        if shouldReadRawCodeUnitForCharacterClassTerm(term) {
            readCharacterRaw(&context, negativeCharacterOffset, resultReg, indexReg)
        } else {
            readCharacter(&context, negativeCharacterOffset, resultReg, indexReg)
        }
    }

    // Read a raw code unit without surrogate pair decoding.
    mutating func readCharacterRaw(
        _ context: inout YarrJITContext,
        _ negativeCharacterOffset: UInt32,
        _ resultReg: YarrJITGPR,
        _ indexReg: YarrJITGPR
    ) {
        let address = negativeOffsetIndexedAddress(&context, negativeCharacterOffset, resultReg, indexReg)

        if !charSize16 {
            context.load8(address, resultReg)
        } else {
            context.load16Unaligned(address, resultReg)
        }
    }

    @_lifetime(copy context)
    private mutating func jumpIfCharCond(
        _ context: inout YarrJITContext,
        _ condition: YarrJITRelationalCondition,
        _ character: UInt32,
        _ negativeCharacterOffset: UInt32,
        _ characterReg: YarrJITGPR,
        _ ignoreCase: Bool
    ) -> YarrJITJump {
        var character = character
        readCharacter(&context, negativeCharacterOffset, characterReg)

        // For case-insesitive compares, non-ascii characters that have different
        // upper & lower case representations are converted to a character class.
        assert(
            !ignoreCase || isASCIIAlpha(character)
                || CanonicalizationRange(for: character, unicode: pattern.eitherUnicode).type == .unique
        )
        if ignoreCase && isASCIIAlpha(character) {
            context.or32(0x20, characterReg)
            character |= 0x20
        }

        return context.branch32RegBlindedImm(condition, characterReg, Int32(bitPattern: character))
    }

    @_lifetime(copy context)
    private mutating func jumpIfCharNotEquals(
        _ context: inout YarrJITContext,
        _ character: UInt32,
        _ negativeCharacterOffset: UInt32,
        _ characterReg: YarrJITGPR,
        _ ignoreCase: Bool
    ) -> YarrJITJump {
        jumpIfCharCond(&context, Cond.notEqual, character, negativeCharacterOffset, characterReg, ignoreCase)
    }

    @_lifetime(copy context)
    private mutating func jumpIfCharEquals(
        _ context: inout YarrJITContext,
        _ character: UInt32,
        _ negativeCharacterOffset: UInt32,
        _ characterReg: YarrJITGPR,
        _ ignoreCase: Bool
    ) -> YarrJITJump {
        jumpIfCharCond(&context, Cond.equal, character, negativeCharacterOffset, characterReg, ignoreCase)
    }
}

// MARK: - Class matching

extension YarrJITGenerator {
    private func matchCharacterClassByBitTest(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ matchDest: inout YarrJITJumpList,
        _ min: UInt32,
        _ max: UInt32,
        _ mask: UInt64
    ) {
        // Does not wrap: each bit of mask is a member minus min, the members are within min...max, and bits is nonzero.
        switch mask.nonzeroBitCount {
        case 0:
            return
        case 1, 2, 3, 4:
            // If the set is small enough, still defer to a series of branches.
            var bits = mask
            while bits != 0 {
                let value = UInt32(bits.trailingZeroBitCount)
                matchDest.append(context.branch32(Cond.equal, character, Int32(bitPattern: min &+ value)), &context)
                bits &= bits &- 1
            }
        default:
            // Otherwise, actually perform the bit test.
            context.sub32RegBlindedImmReg(character, Int32(bitPattern: min), scratch)
            let notInVector = context.branch32(Cond.above, scratch, Int32(bitPattern: max &- min))
            context.lshift64(1, scratch, scratch)
            matchDest.append(context.branchTest64RegImm64(YarrJITResultCondition.nonZero, scratch, Int64(bitPattern: mask)), &context)
            context.link(notInVector)
        }
    }

    private func matchCharacterClassSet(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ matchDest: inout YarrJITJumpList,
        _ matches: Span<UInt32>
    ) {
        if matches.isEmpty {
            return
        }

        if matches.count == 1 {
            matchDest.append(context.branch32RegBlindedImm(Cond.equal, character, Int32(bitPattern: matches[0])), &context)
            return
        }

        // If we have multiple matches close together (not necessarily contiguous), we
        // can try a biased bitmask - subtract the minimum match from the character,
        // then see if it's present in a precomputed mask. We keep the bitset size quite
        // small in order to keep it easy to materialize - this approach lets us avoid
        // a load or lookup table in favor of just masking against an immediate.

        let min = matches[0]
        let max = matches[matches.count - 1]
        assert(max > min)
        if max - min < YarrJITTermConstants.maximumCharacterClassSizeForBitTest {
            var mask: UInt64 = 0
            for index in matches.indices {
                mask |= 1 << UInt64(matches[index] - min)
            }
            matchCharacterClassByBitTest(&context, character, scratch, &matchDest, min, max, mask)
            return
        }

        // We have too many matches to handle in a single set, but we may be able to
        // recursively group some of our matches together. Worst case, we just do a
        // character-by-character match. Greedily matching is potentially suboptimal,
        // but I doubt worth spending time doing better.

        var lastStart = 0
        for index in 1..<matches.count
        where matches[index] - matches[lastStart] >= YarrJITTermConstants.maximumCharacterClassSizeForBitTest {
            matchCharacterClassSet(&context, character, scratch, &matchDest, matches.extracting(lastStart..<index))
            lastStart = index
        }
        if lastStart < matches.count {
            matchCharacterClassSet(&context, character, scratch, &matchDest, matches.extracting(lastStart..<matches.count))
        }
    }

    private func matchCharacterClassRange(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ failures: inout YarrJITJumpList,
        _ matchDest: inout YarrJITJumpList,
        _ ranges: Span<CharacterRange>,
        _ matches: Span<UInt32>,
        _ shouldGenerateFailureJump: inout Bool,
        isTopLevel: Bool
    ) {
        if ranges.count == 1 && matches.isEmpty {
            matchCharacterClassOnlyOneRange(&context, character, scratch, &failures, ranges[0])
            matchDest.append(context.jump(), &context)
            shouldGenerateFailureJump = false
            return
        }
        assert(!ranges.isEmpty) // We could handle this case, but we shouldn't expect to reach here without any ranges.

        // Let's first see if all our ranges and matches neatly fit into a bitvector...
        var min = ranges[0].begin
        var max = ranges[ranges.count - 1].end
        if !matches.isEmpty {
            min = Swift.min(min, matches[0])
            max = Swift.max(max, matches[matches.count - 1])
        }
        // Does not wrap: the ranges and matches are sorted, so max >= min here and nextHi >= lo below.
        if max &- min < YarrJITTermConstants.maximumCharacterClassSizeForBitTest {
            var mask: UInt64 = 0
            for index in ranges.indices {
                for ch in stride(from: ranges[index].begin, through: ranges[index].end, by: 1) {
                    mask |= 1 << UInt64(ch - min)
                }
            }
            for index in matches.indices {
                mask |= 1 << UInt64(matches[index] - min)
            }
            matchCharacterClassByBitTest(&context, character, scratch, &matchDest, min, max, mask)
            return
        }

        // Otherwise, binary search the ranges and matches. We still want to take advantage of a bitvector test
        // if possible, so we greedily add ranges to the median as long as we fit within the bit test size.
        let whichFirst = ranges.count >> 1
        var whichLast = whichFirst
        let lo = ranges[whichFirst].begin
        var hi = ranges[whichLast].end
        while whichLast < ranges.count - 1 {
            let nextHi = ranges[whichLast + 1].end
            guard nextHi &- lo < YarrJITTermConstants.maximumCharacterClassSizeForBitTest else {
                break
            }
            whichLast += 1
            hi = nextHi
        }

        // First, explore any matches below the minimum of the current range.
        var smallerMatchCount = 0
        while smallerMatchCount < matches.count && matches[smallerMatchCount] < lo {
            smallerMatchCount += 1
        }

        // Otherwise, explore any matches beyond the maximum of the current range.
        var higherMatchStart = smallerMatchCount
        while higherMatchStart < matches.count && matches[higherMatchStart] <= hi {
            higherMatchStart += 1
        }

        if whichFirst != 0 {
            let loOrAbove = context.branch32RegBlindedImm(Cond.greaterThanOrEqual, character, Int32(bitPattern: lo))
            var shouldGenerateFailureJump = true
            matchCharacterClassRange(
                &context,
                character,
                scratch,
                &failures,
                &matchDest,
                ranges.extracting(0..<whichFirst),
                matches.extracting(0..<smallerMatchCount),
                &shouldGenerateFailureJump,
                isTopLevel: false
            )
            if shouldGenerateFailureJump {
                failures.append(context.jump(), &context)
            }
            context.link(loOrAbove)
        } else if smallerMatchCount != 0 {
            let loOrAbove = context.branch32RegBlindedImm(Cond.greaterThanOrEqual, character, Int32(bitPattern: lo))
            matchCharacterClassSet(&context, character, scratch, &matchDest, matches.extracting(0..<smallerMatchCount))
            failures.append(context.jump(), &context)
            context.link(loOrAbove)
        } else {
            failures.append(context.branch32RegBlindedImm(Cond.lessThan, character, Int32(bitPattern: lo)), &context)
        }

        // At this point we will have either matched, failed, or character is >= lo. Next, let's check if we're actually
        // in the current range.

        if whichFirst != whichLast {
            var mask: UInt64 = 0
            for index in whichFirst...whichLast {
                for ch in stride(from: ranges[index].begin, through: ranges[index].end, by: 1) {
                    mask |= 1 << UInt64(ch - lo)
                }
            }
            for index in smallerMatchCount..<higherMatchStart {
                mask |= 1 << UInt64(matches[index] - lo)
            }
            matchCharacterClassByBitTest(&context, character, scratch, &matchDest, lo, hi, mask)
        } else {
            matchDest.append(context.branch32RegBlindedImm(Cond.lessThanOrEqual, character, Int32(bitPattern: hi)), &context)
        }

        if whichLast + 1 < ranges.count {
            var shouldGenerateFailureJump = true
            matchCharacterClassRange(
                &context,
                character,
                scratch,
                &failures,
                &matchDest,
                ranges.extracting((whichLast + 1)..<ranges.count),
                matches.extracting(higherMatchStart..<matches.count),
                &shouldGenerateFailureJump,
                isTopLevel: false
            )
            if shouldGenerateFailureJump {
                failures.append(context.jump(), &context)
            }
        } else if higherMatchStart < matches.count {
            matchCharacterClassSet(&context, character, scratch, &matchDest, matches.extracting(higherMatchStart..<matches.count))
            if !isTopLevel {
                failures.append(context.jump(), &context)
            }
        }
    }

    private func matchCharacterClassOnlyOneRange(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ failMatches: inout YarrJITJumpList,
        _ range: CharacterRange
    ) {
        // Instead of doing two branches, we rely on unsigned underflow - any values below ranges.begin
        // will wrap around to the top of the 32-bit unsigned integer range, meaning all values outside
        // the range will be strictly above (end - begin).
        // Computing end - begin here does not wrap: a range's end is at least its begin.
        let biasedEnd = range.end &- range.begin
        context.sub32RegBlindedImmReg(character, Int32(bitPattern: range.begin), scratch)
        failMatches.append(context.branch32(Cond.above, scratch, Int32(bitPattern: biasedEnd)), &context)
    }

    func matchCharacterClassTable(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ succeeded: inout YarrJITJumpList,
        _ failed: inout YarrJITJumpList?,
        _ characterClass: CharacterClass
    ) {
        guard let table = characterClass.table else {
            preconditionFailure("a class without a table")
        }
        if failed != nil {
            let condition = characterClass.tableInverted ? YarrJITResultCondition.nonZero : YarrJITResultCondition.zero
            failed?.append(context.branchTest8SharedCharacterClassTable(condition, table, character), &context)
        } else {
            let condition = characterClass.tableInverted ? YarrJITResultCondition.zero : YarrJITResultCondition.nonZero
            succeeded.append(context.branchTest8SharedCharacterClassTable(condition, table, character), &context)
        }
    }

    mutating func matchCharacterClass(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ succeeded: inout YarrJITJumpList,
        _ failed: inout YarrJITJumpList?,
        term characterClassTerm: PatternTerm
    ) {
        assert(characterClassTerm.type == .characterClass)
        let characterClass = characterClass(of: characterClassTerm)
        if characterClass.table != nil && shouldReadRawCodeUnitForCharacterClassTerm(characterClassTerm) {
            matchCharacterClassTable(&context, character, &succeeded, &failed, characterClass)
            return
        }
        matchCharacterClassMatchesAndRanges(
            &context,
            character,
            scratch,
            &succeeded,
            &failed,
            pattern[classView: characterClass]
        )
    }

    mutating func matchCharacterClass(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ succeeded: inout YarrJITJumpList,
        _ failed: inout YarrJITJumpList?,
        _ characterClass: CharacterClass
    ) {
        matchCharacterClass(
            &context,
            character,
            scratch,
            &succeeded,
            &failed,
            pattern[classView: characterClass]
        )
    }

    func matchCharacterClass(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ succeeded: inout YarrJITJumpList,
        _ failed: inout YarrJITJumpList?,
        _ characterClass: borrowing CharacterClassView
    ) {
        if characterClass.table != nil && !decodeSurrogatePairs {
            matchCharacterClassTable(
                &context,
                character,
                &succeeded,
                &failed,
                characterClass.descriptor
            )
            return
        }
        matchCharacterClassMatchesAndRanges(
            &context,
            character,
            scratch,
            &succeeded,
            &failed,
            characterClass
        )
    }

    private func matchCharacterClassRangeOrSet(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ matchDest: inout YarrJITJumpList,
        _ ranges: Span<CharacterRange>,
        _ matches: Span<UInt32>
    ) {
        if ranges.isEmpty {
            matchCharacterClassSet(&context, character, scratch, &matchDest, matches)
            return
        }

        var failures = context.jumpList()
        var shouldGenerateFailureJump = false
        matchCharacterClassRange(
            &context,
            character,
            scratch,
            &failures,
            &matchDest,
            ranges,
            matches,
            &shouldGenerateFailureJump,
            isTopLevel: true
        )
        context.link(failures)
    }

    @_lifetime(copy context)
    private func branchTestBitOfWord(
        _ context: inout YarrJITContext,
        _ condition: YarrJITResultCondition,
        _ word: YarrJITGPR,
        _ bitIndex: YarrJITGPR
    ) -> YarrJITJump {
        #if arch(x86_64)
        return context.branchTestBit64(condition, word, bitIndex)
        #else
        context.urshift64(word, bitIndex, word)
        return context.branchTest64RegImm(condition, word, 1)
        #endif
    }

    func matchCharacterClassBitTable(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ succeeded: inout YarrJITJumpList,
        _ failed: inout YarrJITJumpList?,
        _ characterClass: borrowing CharacterClassView,
        bitTable: CharacterClassBitTable,
        tableID bitTableID: YarrJITTableID
    ) {
        let limit = bitTable.limit
        let matches32 = characterClass.matches32
        let firstMatchAboveTable = Self.prefixCount(matches32) { $0 < limit }
        let ranges32 = characterClass.ranges32
        let firstRangeAboveTable = Self.prefixCount(ranges32) { $0.end < limit }
        let hasEntriesAboveTable =
            decodeSurrogatePairs && (firstMatchAboveTable < matches32.count || firstRangeAboveTable < ranges32.count)
        let checksLimit = decodeSurrogatePairs || limit <= 0xffff

        context.urshift32(character, Int32(CharacterClassBitTable.wordShift), scratch)
        if !hasEntriesAboveTable && failed != nil {
            // Above the table fails, so there is no aboveTable list.
            if checksLimit {
                failed?.append(context.branchBitTableIndexAboveLimit(bitTableID, scratch), &context)
            }
            context.load16BitTableWordIndex(bitTableID, scratch)
            context.load64BitTableWord(bitTableID, scratch)
            failed?.append(branchTestBitOfWord(&context, YarrJITResultCondition.zero, scratch, character), &context)
            return
        }

        var aboveTable = context.jumpList()
        if checksLimit {
            aboveTable.append(context.branchBitTableIndexAboveLimit(bitTableID, scratch), &context)
        }
        context.load16BitTableWordIndex(bitTableID, scratch)
        context.load64BitTableWord(bitTableID, scratch)

        succeeded.append(branchTestBitOfWord(&context, YarrJITResultCondition.nonZero, scratch, character), &context)
        if !hasEntriesAboveTable {
            context.link(aboveTable)
            return
        }

        let notInTable = context.jump()
        context.link(aboveTable)
        matchCharacterClassRangeOrSet(
            &context,
            character,
            scratch,
            &succeeded,
            ranges32.extracting(firstRangeAboveTable..<ranges32.count),
            matches32.extracting(firstMatchAboveTable..<matches32.count)
        )
        if failed != nil {
            failed?.append(notInTable, &context)
        } else {
            context.link(notInTable)
        }
    }

    func matchCharacterClassMatchesAndRanges(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ succeeded: inout YarrJITJumpList,
        _ failed: inout YarrJITJumpList?,
        _ characterClass: borrowing CharacterClassView
    ) {
        if characterClass.hasLatin1Table {
            let pureLatin1 = characterClass.matches32.isEmpty && characterClass.ranges32.isEmpty
            if !charSize16 || pureLatin1 {
                let table = context.addLatin1Table(characterClass.latin1Table)
                let needsHighGuard = charSize16
                if failed != nil {
                    if needsHighGuard {
                        failed?.append(context.branch32(Cond.aboveOrEqual, character, 0x100), &context)
                    }
                    failed?.append(context.branchTest8Table(YarrJITResultCondition.zero, table, character), &context)
                    return
                }

                var isHigh = context.jumpList()
                if needsHighGuard {
                    isHigh.append(context.branch32(Cond.aboveOrEqual, character, 0x100), &context)
                }
                succeeded.append(context.branchTest8Table(YarrJITResultCondition.nonZero, table, character), &context)
                context.link(isHigh)
                return
            }
        }

        if wantsBitTable(characterClass) {
            let bitTable = CharacterClassBitTable(characterClass)
            // FIXME: Share the tables of Unicode properties between RegExps.
            if let bitTableID = context.addCharacterClassBitTable(bitTable) {
                matchCharacterClassBitTable(
                    &context,
                    character,
                    scratch,
                    &succeeded,
                    &failed,
                    characterClass,
                    bitTable: bitTable,
                    tableID: bitTableID
                )
                return
            }
        }

        // matches32 / ranges32 hold non-Latin-1 entries (>= 0x100). For Char8
        // input the character register can only ever hold a value <= 0xff, so those entries
        // are unreachable — skip them to avoid emitting dead compares.
        if !charSize16 || (characterClass.matches32.isEmpty && characterClass.ranges32.isEmpty) {
            if characterClass.ranges8.isEmpty && characterClass.matches8.isEmpty && failed != nil {
                failed?.append(context.jump(), &context)
                return
            }
            matchCharacterClassRangeOrSet(&context, character, scratch, &succeeded, characterClass.ranges8, characterClass.matches8)
            return
        }

        var unifiedMatches: [UInt32] = []
        unifiedMatches.reserveCapacity(characterClass.matches8.count + characterClass.matches32.count)
        for index in characterClass.matches8.indices {
            unifiedMatches.append(characterClass.matches8[index])
        }
        for index in characterClass.matches32.indices {
            unifiedMatches.append(characterClass.matches32[index])
        }
        var unifiedRanges: [CharacterRange] = []
        unifiedRanges.reserveCapacity(characterClass.ranges8.count + characterClass.ranges32.count)
        for index in characterClass.ranges8.indices {
            unifiedRanges.append(characterClass.ranges8[index])
        }
        for index in characterClass.ranges32.indices {
            unifiedRanges.append(characterClass.ranges32[index])
        }
        assert(unifiedMatches.indices.dropFirst().allSatisfy { unifiedMatches[$0 - 1] < unifiedMatches[$0] })
        assert(unifiedRanges.indices.dropFirst().allSatisfy { unifiedRanges[$0 - 1].begin < unifiedRanges[$0].begin })

        matchCharacterClassRangeOrSet(&context, character, scratch, &succeeded, unifiedRanges.span, unifiedMatches.span)
    }

    private mutating func matchCharacterClassTermInner(
        _ context: inout YarrJITContext,
        _ term: PatternTerm,
        _ failures: inout YarrJITJumpList,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR
    ) {
        assert(term.type == .characterClass)
        let characterClassToProcess = characterClass(of: term)

        if decodeSurrogatePairs && (term.invert || characterClassToProcess.anyCharacter) {
            failures.append(context.branch32(Cond.equal, character, YarrJITTermConstants.errorCodePoint), &context)
        }
        if term.invert {
            matchCharacterClass(&context, character, scratch, &failures, characterClassToProcess)
        } else if characterClassToProcess.matches8.isEmpty && characterClassToProcess.matches32.isEmpty
            && characterClassToProcess.ranges8.count + characterClassToProcess.ranges32.count == 1
        {
            if !charSize16 && characterClassToProcess.ranges8.isEmpty {
                // The sole range is in ranges32 (>= 0x100), unreachable for Char8 input.
                failures.append(context.jump(), &context)
            } else {
                let range = pattern[classView: characterClassToProcess].onlyRange
                matchCharacterClassOnlyOneRange(&context, character, scratch, &failures, range)
            }
        } else {
            var matchDest = context.jumpList()
            // If we are matching the "any character" builtin class for non-unicode patterns,
            // we only need to read the character and don't need to match as it will always succeed.
            if !characterClassToProcess.anyCharacter {
                var failed = Optional(consume failures)
                matchCharacterClass(&context, character, scratch, &matchDest, &failed, term: term)
                guard let kept = failed.take() else {
                    preconditionFailure("the matchers keep the failure list")
                }
                failures = kept
                if !matchDest.isEmpty {
                    failures.append(context.jump(), &context)
                }
            }
            context.link(matchDest)
        }

        // Note that this falls through on a successful characterClass match.
    }

    private func advanceIndexAfterCharacterClassTermMatch(
        _ context: inout YarrJITContext,
        _ term: PatternTerm,
        _ failuresAfterIncrementingIndex: inout YarrJITJumpList,
        _ character: YarrJITGPR
    ) {
        assert(term.type == .characterClass)

        consumeIndex(&context, trusted: 1)
        if pattern.isFixedWidthCharacterClass(term) {
            if characterClass(of: term).hasNonBMPCharacters {
                failuresAfterIncrementingIndex.append(atEndOfInput(&context), &context)
                consumeIndex(&context, trusted: 1)
            }
        } else {
            let isBMPChar = context.branch32(Cond.lessThan, character, 0x10000)
            failuresAfterIncrementingIndex.append(atEndOfInput(&context), &context)
            consumeIndex(&context, trusted: 1)
            context.link(isBMPChar)
        }
    }

    // The read+match below for a class whose code points all share `sharedLead`, matching the trails against a
    // class built from `characterClass`.
    private mutating func readSurrogatePairAndMatchTrail(
        _ context: inout YarrJITContext,
        at negativeCharacterOffset: UInt32,
        character: YarrJITGPR,
        scratch: YarrJITGPR,
        index indexReg: YarrJITGPR,
        sharedLead: UInt16,
        of characterClass: CharacterClass,
        failures: inout YarrJITJumpList
    ) {
        var trailsOnlyPool = CharacterClassPool()
        let trailsOnlyClass = pattern[classView: characterClass].trailsOnlyClass(into: &trailsOnlyPool)
        readSurrogatePairAndMatchTrailForSharedLead(
            &context,
            at: negativeCharacterOffset,
            character: character,
            scratch: scratch,
            index: indexReg,
            sharedLead: sharedLead,
            trails: CharacterClassView(trailsOnlyClass, in: trailsOnlyPool),
            failures: &failures
        )
    }

    // Specialized read+match for character classes whose codepoints all share a single UTF-16
    // lead surrogate. Loads the (lead, trail) pair as a single 32-bit value, branches to
    // |failures| if the lead doesn't match |sharedLead|, otherwise leaves the trail surrogate
    // in |character| and matches it against |trailsOnlyClass| (a transient class containing
    // only the trail surrogate values from the source class). Skips the full surrogate-pair
    // decode that tryReadUnicodeCharImpl would emit (~16 instructions).
    private mutating func readSurrogatePairAndMatchTrailForSharedLead(
        _ context: inout YarrJITContext,
        at negativeCharacterOffset: UInt32,
        character: YarrJITGPR,
        scratch: YarrJITGPR,
        index indexReg: YarrJITGPR,
        sharedLead: UInt16,
        trails trailsOnlyClass: borrowing CharacterClassView,
        failures: inout YarrJITJumpList
    ) {
        assert(charSize16)
        assert(trailsOnlyClass.matches8.isEmpty && trailsOnlyClass.ranges8.isEmpty)

        let address = negativeOffsetIndexedAddress(&context, negativeCharacterOffset, character, indexReg)
        context.getEffectiveAddress(address, regs.regUnicodeInputAndTrail)
        context.load32(regs.regUnicodeInputAndTrail, 0, character)

        // Fast path for a small matches-only trail set (e.g., OfAKindRegExp's
        // {0xa1,0xb1,0xc1,0xd1}): compare the loaded 32-bit pair directly against
        // ((trail << 16) | sharedLead) for each match. This folds the lead check
        // into each cmp — no separate and+cmp+lsr needed. ARM64's cached-temp
        // tracker emits movk-only updates between consecutive compares since only
        // the upper 16 bits change.
        if trailsOnlyClass.ranges32.isEmpty && !trailsOnlyClass.matches32.isEmpty {
            let matches = trailsOnlyClass.matches32
            #if arch(arm64)
            // For 2+ matches, fold the chain into cmp + ccmp(NE, Z=1) ... + b.ne.
            // ccmp keeps the EQ flag sticky once any compare matches, so the
            // entire alternation collapses to a single conditional branch. Saves
            // (matches.count - 1) branches and avoids creating a matchDest label
            // (which would invalidate the cached temp register holding sharedLead).
            if matches.count >= 2 {
                let nzcvEqual: Int32 = 0x4 // Z=1 → flag is Equal.
                let expected0 = (matches[0] << 16) | UInt32(sharedLead)
                context.compareOnFlags32(character, Int32(bitPattern: expected0))
                for index in 1..<matches.count {
                    let expected = (matches[index] << 16) | UInt32(sharedLead)
                    context.compareConditionallyOnFlags32(character, Int32(bitPattern: expected), nzcvEqual, Cond.notEqual)
                }
                failures.append(context.branchOnFlags(Cond.notEqual), &context)
                return
            }
            #endif
            var matchDest = context.jumpList()
            for index in 0..<matches.count - 1 {
                let expected = (matches[index] << 16) | UInt32(sharedLead)
                matchDest.append(context.branch32RegBlindedImm(Cond.equal, character, Int32(bitPattern: expected)), &context)
            }
            let expected = (matches[matches.count - 1] << 16) | UInt32(sharedLead)
            failures.append(context.branch32RegBlindedImm(Cond.notEqual, character, Int32(bitPattern: expected)), &context)
            context.link(matchDest)
            return
        }

        // Fast path for a single trail-only range (e.g., FlushRegExp's [0xa1-0xae]):
        // emit a single sub+cmp+b.hi straight to outer failures with no trampolines.
        if trailsOnlyClass.matches32.isEmpty && trailsOnlyClass.ranges32.count == 1 {
            let range = trailsOnlyClass.ranges32[0]
            #if arch(arm64)
            // Fold the lead-check and range-check into a single conditional branch
            // via ccmp. Saves one instruction and one branch per inner iteration.
            //   uxth   scratch, character           ; scratch = lead (low 16, zero-extended)
            //   cmp    scratch, sharedLead          ; Z=1 iff lead matches
            //   lsr    character, character, 16     ; trail (no flags)
            //   sub    scratch, character, begin    ; biased trail (no flags)
            //   ccmp   scratch, biasedEnd, #2, eq   ; if lead matched: real cmp; else NZCV→hi
            //   b.hi   failures
            // Does not wrap: the range's code points share a lead, so its end's trail is at least its begin's.
            let biasedEnd = range.end &- range.begin
            let nzcvHi: Int32 = 0x2 // C=1, Z=0 → b.hi takes when lead mismatched
            context.zeroExtend16To32(character, scratch)
            context.compareOnFlags32(scratch, Int32(sharedLead))
            context.urshift32(character, 16, character)
            context.sub32RegBlindedImmReg(character, Int32(bitPattern: range.begin), scratch)
            context.compareConditionallyOnFlags32(scratch, Int32(bitPattern: biasedEnd), nzcvHi, Cond.equal)
            failures.append(context.branchOnFlags(Cond.above), &context)
            return
            #else
            context.zeroExtend16To32(character, scratch)
            failures.append(context.branch32(Cond.notEqual, scratch, Int32(sharedLead)), &context)
            context.urshift32(character, 16, character)
            matchCharacterClassOnlyOneRange(&context, character, scratch, &failures, range)
            return
            #endif
        }

        context.zeroExtend16To32(character, scratch)
        failures.append(context.branch32(Cond.notEqual, scratch, Int32(sharedLead)), &context)

        context.urshift32(character, 16, character)

        var matchDest = context.jumpList()
        var failed = Optional(consume failures)
        matchCharacterClass(&context, character, scratch, &matchDest, &failed, trailsOnlyClass)
        guard let kept = failed.take() else {
            preconditionFailure("the matchers keep the failure list")
        }
        failures = kept
        if !matchDest.isEmpty {
            failures.append(context.jump(), &context)
        }
        context.link(matchDest)
    }
}

// MARK: - Op list: optimizeAlternative

extension YarrJITGenerator {
    // optimizeAlternative's swaps as a term order on opCompileTermOrder: returns where it starts (nil when no term
    // moves) and its length.
    mutating func pushOptimizedTermOrder(_ alternativeIndex: PatternAlternativeIndex) -> (start: Int?, count: Int) {
        let termCount = pattern.termCount(of: alternativeIndex)
        if termCount == 0 {
            return (nil, 0)
        }
        // Until the first swap the order is the pattern's.
        guard let firstSwap = (0..<(termCount - 1)).first(where: { swapsWithNextTerm(alternativeIndex, $0, $0 + 1) }) else {
            return (nil, termCount)
        }
        let start = opCompileTermOrder.count
        opCompileTermOrder.reserveCapacity(start + termCount)
        for i in 0..<termCount {
            opCompileTermOrder.append(Int32(i))
        }

        for i in (start + firstSwap)..<(start + termCount - 1)
        where swapsWithNextTerm(alternativeIndex, Int(opCompileTermOrder[i]), Int(opCompileTermOrder[i + 1])) {
            let swapped = opCompileTermOrder[i]
            opCompileTermOrder[i] = opCompileTermOrder[i + 1]
            opCompileTermOrder[i + 1] = swapped
        }
        return (start, termCount)
    }

    // optimizeAlternative's swaps, written into the model after a failed compile, in each alternative
    // opCompileAlternative reached: an alternative is reached when the op list holds a term of it, and one with no
    // term has nothing to swap.
    mutating func swapTermsOfReachedAlternatives() {
        // Keyed as an Int64, not a PatternAlternativeIndex: Set<Int64> then shares its code with the byte compiler's
        // Set<Int> (ByteCompiledClasses).
        var reached = Set<Int64>()
        for opIndex in 0..<ops.count {
            guard let alternativeIndex = ops[opIndex].term?.alternative,
                reached.insert(Int64(alternativeIndex.disjunction) << 32 | Int64(alternativeIndex.alternative)).inserted,
                case (let start?, let count) = pushOptimizedTermOrder(alternativeIndex)
            else {
                continue
            }
            let terms = (0..<count).map { pattern[term: alternativeIndex, Int(opCompileTermOrder[start + $0])] }
            for (index, term) in terms.enumerated() {
                pattern[term: alternativeIndex, index] = term
            }
            opCompileTermOrder.removeLast(count)
        }
    }

    private func swapsWithNextTerm(_ alternativeIndex: PatternAlternativeIndex, _ termIndex: Int, _ nextTermIndex: Int) -> Bool {
        let term = pattern[term: alternativeIndex, termIndex]
        let nextTerm = pattern[term: alternativeIndex, nextTermIndex]

        // We can move BMP only character classes after fixed character terms.
        // When not decoding surrogate pairs (Char8 mode), only swap if the character class
        // has no non-BMP characters and is not inverted. Otherwise the swapped pattern could
        // be passed to byteCodeCompilePattern (on JIT allocation failure) and then executed
        // against a Char16 string where the changed term order would cause misreads of
        // surrogate pairs. An inverted class like [^a] has BMP-only class data but can match
        // non-BMP characters (variable width in UTF-16), so it must not be swapped either.
        return term.type == .characterClass
            && term.quantityType == .fixedCount
            && !term.invert
            && ((!decodeSurrogatePairs && !characterClass(of: term).hasNonBMPCharacters) || characterClass(of: term).hasOneCharacterSize)
            && nextTerm.type == .patternCharacter
            && nextTerm.quantityType == .fixedCount
    }
}

// MARK: - DotStarEnclosure

extension YarrJITGenerator {
    private mutating func generateDotStarEnclosure(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let character = regs.regT0
        let matchPos = regs.regT1
        let scratch = regs.regT2
        let initialStart = regs.regT3
        usesT2 = true

        if term.dotAll {
            assert(pattern.saveInitialStartValue)
            assert(!pattern[disjunction: YarrPatternModel.body].hasFixedSize)
            loadFromFrame(&context, pattern.initialStartValueFrameLocation, matchPos)

            // In dotAll mode, .* can match line terminators. A non-multiline ^ matches only if the
            // search begins at the start of the input (offset 0). A multiline ^ needs to check
            // every line and is never optimized to a DotStarEnclosure.
            assert(!(term.bolAnchor && term.multiline))
            if !term.multiline && term.bolAnchor {
                let notAtStart = context.branchTest32(YarrJITResultCondition.nonZero, matchPos)
                context.append(op: opIndex, notAtStart)
            }

            setMatchStart(&context, matchPos)
            context.move(regs.length, regs.index)
            return
        }

        var foundBeginningNewLine = context.jumpList()
        var saveStartIndex = context.jumpList()
        var foundEndingNewLine = context.jumpList()

        assert(!pattern[disjunction: YarrPatternModel.body].hasFixedSize)
        getMatchStart(&context, matchPos)
        loadFromFrame(&context, pattern.initialStartValueFrameLocation, initialStart)

        saveStartIndex.append(context.branch32(Cond.belowOrEqual, matchPos, initialStart), &context)
        let findBOLLoop = context.label()
        context.sub32(1, matchPos)
        if charSize16 {
            context.load16(YarrJITBaseIndex(base: regs.input, index: matchPos, scale: YarrJITScale.timesTwo, offset: 0), character)
        } else {
            context.load8(YarrJITBaseIndex(base: regs.input, index: matchPos, scale: YarrJITScale.timesOne, offset: 0), character)
        }
        matchCharacterClass(&context, character, scratch, &foundBeginningNewLine, SharedCharacterClass.newline.characterClass)

        let notAtInitialStart = context.branch32(Cond.above, matchPos, initialStart)
        context.link(notAtInitialStart, to: findBOLLoop)
        saveStartIndex.append(context.jump(), &context)

        context.link(foundBeginningNewLine)
        context.add32(1, matchPos) // Advance past newline
        context.link(saveStartIndex)

        if !term.multiline && term.bolAnchor {
            let notAtStart = context.branchTest32(YarrJITResultCondition.nonZero, matchPos)
            context.append(op: opIndex, notAtStart)
        }

        assert(!pattern[disjunction: YarrPatternModel.body].hasFixedSize)
        setMatchStart(&context, matchPos)

        context.move(regs.index, matchPos)

        let findEOLLoop = context.label()
        foundEndingNewLine.append(context.branch32(Cond.equal, matchPos, regs.length), &context)
        if charSize16 {
            context.load16(YarrJITBaseIndex(base: regs.input, index: matchPos, scale: YarrJITScale.timesTwo, offset: 0), character)
        } else {
            context.load8(YarrJITBaseIndex(base: regs.input, index: matchPos, scale: YarrJITScale.timesOne, offset: 0), character)
        }
        matchCharacterClass(&context, character, scratch, &foundEndingNewLine, SharedCharacterClass.newline.characterClass)
        context.add32(1, matchPos)
        jump(&context, to: findEOLLoop)

        context.link(foundEndingNewLine)

        if !term.multiline && term.eolAnchor {
            let notAtEnd = context.branch32(Cond.notEqual, matchPos, regs.length)
            context.append(op: opIndex, notAtEnd)
        }

        context.move(matchPos, regs.index)
    }

    private mutating func backtrackDotStarEnclosure(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }
}

// MARK: - generate and backtrack of the terms

extension YarrJITGenerator {
    // Code generation/backtracking for simple terms
    // (pattern characters, character classes, and assertions).
    // These methods farm out work to the set of functions above.
    mutating func generateTerm(_ context: inout YarrJITContext, _ opIndex: Int, _ matchTargets: YarrJITMatchTargets) {
        let term = term(opIndex)

        switch term.type {
        case .patternCharacter:
            switch term.quantityType {
            case .fixedCount:
                if term.quantityMaxCount == 1 {
                    generatePatternCharacterOnce(&context, opIndex, matchTargets)
                } else {
                    generatePatternCharacterFixed(&context, opIndex)
                }
            case .greedy:
                generatePatternCharacterGreedy(&context, opIndex)
            case .nonGreedy:
                generatePatternCharacterNonGreedy(&context, opIndex)
            }

        case .characterClass:
            switch term.quantityType {
            case .fixedCount:
                if term.quantityMaxCount == 1 {
                    generateCharacterClassOnce(&context, opIndex)
                } else {
                    generateCharacterClassFixed(&context, opIndex)
                }
            case .greedy:
                generateCharacterClassGreedy(&context, opIndex)
            case .nonGreedy:
                generateCharacterClassNonGreedy(&context, opIndex)
            }

        case .assertionBOL:
            generateAssertionBOL(&context, opIndex)

        case .assertionEOL:
            generateAssertionEOL(&context, opIndex)

        case .assertionBOI:
            generateAssertionBOI(&context, opIndex)

        case .assertionEOI:
            generateAssertionEOI(&context, opIndex)

        case .assertionWordBoundary:
            generateAssertionWordBoundary(&context, opIndex)

        case .numberedForwardReference, .namedForwardReference:
            break

        case .parenthesesSubpattern, .parentheticalAssertion:
            preconditionFailure("a parentheses term as a term op")

        case .numberedBackReference, .namedBackReference:
            generateBackReference(&context, isNamed: term.type == .namedBackReference, opIndex)

        case .dotStarEnclosure:
            generateDotStarEnclosure(&context, opIndex)
        }
    }

    mutating func backtrackTerm(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        switch term.type {
        case .patternCharacter:
            switch term.quantityType {
            case .fixedCount:
                if term.quantityMaxCount == 1 {
                    backtrackPatternCharacterOnce(&context, opIndex)
                } else {
                    backtrackPatternCharacterFixed(&context, opIndex)
                }
            case .greedy:
                backtrackPatternCharacterGreedy(&context, opIndex)
            case .nonGreedy:
                backtrackPatternCharacterNonGreedy(&context, opIndex)
            }

        case .characterClass:
            switch term.quantityType {
            case .fixedCount:
                if term.quantityMaxCount == 1 {
                    var fallThroughToCharacterClassFixedCount = false
                    if opIndex != 0 && ops[opIndex - 1].op == .term {
                        let previousTerm = self.term(opIndex - 1)
                        if previousTerm.type == .characterClass && previousTerm.quantityType == .fixedCount {
                            fallThroughToCharacterClassFixedCount = true
                        }
                    }
                    backtrackCharacterClassOnce(&context, opIndex, fallThroughToCharacterClassFixedCount)
                } else {
                    backtrackCharacterClassFixed(&context, opIndex)
                }
            case .greedy:
                backtrackCharacterClassGreedy(&context, opIndex)
            case .nonGreedy:
                backtrackCharacterClassNonGreedy(&context, opIndex)
            }

        case .assertionBOL:
            backtrackAssertionBOL(&context, opIndex)

        case .assertionEOL:
            backtrackAssertionEOL(&context, opIndex)

        case .assertionBOI:
            backtrackAssertionBOI(&context, opIndex)

        case .assertionEOI:
            backtrackAssertionEOI(&context, opIndex)

        case .assertionWordBoundary:
            backtrackAssertionWordBoundary(&context, opIndex)

        case .numberedForwardReference, .namedForwardReference:
            break

        case .parenthesesSubpattern, .parentheticalAssertion:
            preconditionFailure("a parentheses term as a term op")

        case .numberedBackReference, .namedBackReference:
            backtrackBackReference(&context, opIndex)

        case .dotStarEnclosure:
            backtrackDotStarEnclosure(&context, opIndex)
        }
    }

    // MARK: PatternCharacter

    // The failure list of defaultMatchTargets: the caller's, or the op's own jumps.
    private func appendFailed(_ context: inout YarrJITContext, _ targets: YarrJITMatchTargets, _ jump: consuming YarrJITJump) {
        guard let failed = targets.failed else {
            preconditionFailure("a match target without its failure list")
        }
        context.append(op: failed, jump)
    }

    private func appendSucceeded(_ context: inout YarrJITContext, _ targets: YarrJITMatchTargets, _ jump: consuming YarrJITJump) {
        guard let succeeded = targets.succeeded else {
            preconditionFailure("a match target without its success list")
        }
        context.append(op: succeeded, jump)
    }

    mutating func generatePatternCharacterOnce(_ context: inout YarrJITContext, _ opIndex: Int, _ matchTargets: YarrJITMatchTargets) {
        if ops[opIndex].isDeadCode {
            return
        }

        let defaultMatchTargets = YarrJITMatchTargets(
            succeeded: nil,
            failed: matchTargets.failed ?? opIndex,
            preferredTarget: .matchSuccessFallThrough
        )
        let lastMatchTargets = YarrJITMatchTargets(
            succeeded: matchTargets.succeeded,
            failed: matchTargets.failed ?? opIndex,
            preferredTarget: matchTargets.preferredTarget
        )

        // ops always ends with a YarrOpCode::BodyAlternativeEnd or YarrOpCode::MatchFailed
        // node, so there must always be at least one more node.
        assert(opIndex + 1 < ops.count)

        let character = regs.regT0
        let maxCharactersAtOnce: Int = charSize16 ? 4 : 8

        let opTerm = term(opIndex)
        let firstChar = opTerm.patternCharacter

        // For case-insesitive compares, non-ascii characters that have different
        // upper & lower case representations are converted to a character class.
        assert(
            !opTerm.ignoreCase || isASCIIAlpha(firstChar)
                || CanonicalizationRange(for: firstChar, unicode: pattern.eitherUnicode).type == .unique
        )

        if direction == .backward || (decodeSurrogatePairs && (!isBMP(firstChar) || isSurrogate(firstChar))) {
            // The first term we are considering is Backward, or a non-BMP or dangling surrogate char in unicode
            // pattern. Just try matching it and be done.
            let charToMatch = firstChar

            let offset = ops[opIndex].checkedOffset - opTerm.inputPosition

            if !matchTargets.hasSucceedTarget || ops[opIndex + 1].op == .term {
                appendFailed(
                    &context,
                    defaultMatchTargets,
                    jumpIfCharNotEquals(&context, charToMatch, offset, character, opTerm.ignoreCase)
                )
            } else {
                appendSucceeded(&context, matchTargets, jumpIfCharEquals(&context, charToMatch, offset, character, opTerm.ignoreCase))
            }

            return
        }

        // One slot per position from firstPosition to lastPosition, holding the term op there, if any.
        // The generator's store, emptied and given back on every exit, so its capacity serves the next call.
        var opList = UniqueArray<PatternCharacterOnceSlot>()
        swap(&opList, &patternCharacterOnceSlots)
        defer {
            opList.removeAll()
            swap(&opList, &patternCharacterOnceSlots)
        }
        let slots = collectPatternCharacterOnceSlots(opIndex, into: &opList)
        let firstPosition = slots.firstPosition
        let opListBegin = slots.begin
        var opListEnd = slots.end

        if slots.has16BitCharacter && !charSize16 {
            // Have a 16 bit pattern character and an 8 bit string - short circuit
            appendFailed(&context, defaultMatchTargets, context.jump())
            return
        }

        // Remove all trailing character class terms.
        while opListEnd > opListBegin && !opList[opListEnd - 1].isPatternCharacter {
            opListEnd -= 1
        }

        // Checked in release builds too: the loads below index opList from opListBegin.
        precondition(opListEnd > opListBegin)

        let checkedOffset = ops[opList[opListBegin].opIndex].checkedOffset

        var startPosition = firstPosition + UInt32(opListBegin)
        var charsCheckedLastIter = 0

        var opListIdx = opListBegin
        while opListIdx < opListEnd {
            // Skip past leading non-Character terms.
            while opListIdx < opListEnd {
                if opList[opListIdx].isPatternCharacter {
                    break
                }
                opListIdx += 1
                startPosition += 1
            }

            if opListIdx == opListEnd {
                // The remaining term(s) are all character classes. Our work here is done.
                return
            }

            let load = Self.patternCharacterOnceLoad(
                remaining: opListEnd - opListIdx,
                maxCharactersAtOnce: maxCharactersAtOnce,
                charsCheckedLastIter: charsCheckedLastIter
            )
            let numCharsToCheck = load.count
            let negativeOffset = load.negativeOffset
            if negativeOffset != 0 {
                opListIdx -= negativeOffset
                startPosition -= UInt32(negativeOffset)
            }

            let matchTargetForFinalComparison =
                opListIdx + numCharsToCheck >= opListEnd && ops[opIndex + (opListEnd - opListBegin)].op != .term
                ? lastMatchTargets : defaultMatchTargets

            emitPatternCharacterOnceCheck(
                &context,
                opList,
                from: opListIdx,
                negativeOffset: negativeOffset,
                count: numCharsToCheck,
                offset: checkedOffset - startPosition,
                matchTargets: matchTargetForFinalComparison,
                defaultMatchTargets: defaultMatchTargets
            )

            opListIdx += numCharsToCheck
            startPosition += UInt32(numCharsToCheck)
            charsCheckedLastIter = numCharsToCheck
        }
    }

    // Fills opList with one slot per position the term ops grouped with opIndex cover, and marks the pattern characters
    // after the first as dead code. Returns the first slot's position, the pattern characters' bounds in opList, and
    // whether one of them needs 16 bits.
    private mutating func collectPatternCharacterOnceSlots(
        _ opIndex: Int,
        into opList: inout UniqueArray<PatternCharacterOnceSlot>
    ) -> (firstPosition: UInt32, begin: Int, end: Int, has16BitCharacter: Bool) {
        let opTerm = term(opIndex)
        var firstPosition = opTerm.inputPosition
        var lastPosition = firstPosition
        var have16BitCharacter = !isLatin1(opTerm.patternCharacter)

        var endOpIndex = opIndex + 1
        while endOpIndex < ops.count {
            if ops[endOpIndex].op != .term {
                break
            }

            let currTerm = term(endOpIndex)

            // YarrJIT handles decoded surrogate pair as one character if unicode flag is enabled. Note that the
            // numberCharacters become 1 while the width of the pattern character becomes 32bit in this case.
            if currTerm.quantityType != .fixedCount
                || currTerm.quantityMaxCount != 1
                || (currTerm.type != .patternCharacter && currTerm.type != .characterClass)
                || (decodeSurrogatePairs
                    && ((currTerm.type == .patternCharacter
                        && (!isBMP(currTerm.patternCharacter) || isSurrogate(currTerm.patternCharacter)))
                        || (currTerm.type == .characterClass && (characterClass(of: currTerm).hasNonBMPCharacters || currTerm.invert))))
            {
                break
            }

            let currPosition = currTerm.inputPosition

            let maxGroupingDistance: UInt32 = 16

            if currPosition > lastPosition {
                // If the next term is too far away, we'll handle it by itself
                if currPosition > lastPosition + maxGroupingDistance {
                    break
                }
                lastPosition = currPosition
            } else if currPosition < firstPosition {
                // If the next term is too far away, we'll handle it by itself
                // Wraps for a firstPosition below 16, so the term is handled by itself.
                if currPosition < firstPosition &- maxGroupingDistance {
                    break
                }
                firstPosition = currPosition
            }
            endOpIndex += 1
        }

        for _ in 0...Int(lastPosition - firstPosition) {
            opList.append(PatternCharacterOnceSlot())
        }
        for i in opIndex..<endOpIndex {
            let currTerm = term(i)
            let slotIndex = Int(currTerm.inputPosition - firstPosition)
            assert(opList[slotIndex].opIndex == PatternCharacterOnceSlot.hole)
            opList[slotIndex] = PatternCharacterOnceSlot(
                opIndex: i,
                isPatternCharacter: currTerm.type == .patternCharacter,
                character: currTerm.patternCharacter,
                ignoreCase: currTerm.ignoreCase
            )
        }

        // Prune list after first hole and check for 16 bit characters. Also mark "dead" terms that will be checked as
        // part of this term's processing.
        var opListBegin = 0
        var opListEnd = opList.count
        var foundFirstCharTerm = opList[0].isPatternCharacter
        var i = 1
        while i < opListEnd {
            let currSlot = opList[i]
            if currSlot.opIndex == PatternCharacterOnceSlot.hole {
                // If we have characters, break out
                if foundFirstCharTerm {
                    opListEnd = i
                    break
                }
                // Otherwise, we're still in the non-character prefix
                i += 1
                continue
            }

            if currSlot.isPatternCharacter {
                // For case-insesitive compares, non-ascii characters that have different
                // upper & lower case representations are converted to a character class.
                assert(
                    !currSlot.ignoreCase || isASCIIAlpha(currSlot.character)
                        || CanonicalizationRange(for: currSlot.character, unicode: pattern.eitherUnicode).type == .unique
                )
                if foundFirstCharTerm {
                    ops[currSlot.opIndex].isDeadCode = true
                } else {
                    foundFirstCharTerm = true
                    opListBegin = i
                }
                have16BitCharacter = have16BitCharacter || !isLatin1(currSlot.character)
            }
            i += 1
        }

        // We definitely should have a PatternCharacter, otherwise we shouldn't have gotten here
        assert(foundFirstCharTerm)

        return (firstPosition, opListBegin, opListEnd, have16BitCharacter)
    }

    // How many characters the next load checks, and how far it starts before the next character.
    private static func patternCharacterOnceLoad(
        remaining numCharsRemaining: Int,
        maxCharactersAtOnce: Int,
        charsCheckedLastIter: Int
    ) -> (count: Int, negativeOffset: Int) {
        var negativeOffset = 0
        var numCharsToCheck = min(numCharsRemaining, maxCharactersAtOnce)

        // We want to do the minimul number of load, compare and branch blocks.
        // This means that we want to do overlapping loads and masking if that is profitable.
        // For example, if we have 7 adjacent characters, we want to do two load32, compare and branch
        // groups with the second group offset by 1 byte. If that group of 7 adjacent characters
        // occurs after a group of 8, we want to do one load64, compare and branch offset by one byte.
        // The goal is to do as many larger loads first, followed by one smaller one.
        // After this adjustment, numCharsToCheck should be 1, 2, 4 or 8.
        switch numCharsToCheck {
        case 3:
            if charsCheckedLastIter >= 4 {
                numCharsToCheck = 4
                negativeOffset = 1
            } else {
                numCharsToCheck = 2
            }
        case 5:
            if charsCheckedLastIter == 8 {
                numCharsToCheck = 8
                negativeOffset = 3
            } else {
                numCharsToCheck = 4
            }
        case 6:
            if charsCheckedLastIter == 8 {
                numCharsToCheck = 8
                negativeOffset = 2
            } else {
                numCharsToCheck = 4
            }
        case 7:
            if charsCheckedLastIter == 8 {
                numCharsToCheck = 8
                negativeOffset = 1
            } else if charsCheckedLastIter == 4 {
                numCharsToCheck = 4
                negativeOffset = 1
            } else {
                numCharsToCheck = 4
            }
        default:
            break
        }

        assert(numCharsToCheck == 1 || numCharsToCheck == 2 || numCharsToCheck == 4 || numCharsToCheck == 8)
        return (numCharsToCheck, negativeOffset)
    }

    // The load of numCharsToCheck characters from opListIdx, masked, and its compare and branch.
    private mutating func emitPatternCharacterOnceCheck(
        _ context: inout YarrJITContext,
        _ opList: borrowing UniqueArray<PatternCharacterOnceSlot>,
        from opListIdx: Int,
        negativeOffset: Int,
        count numCharsToCheck: Int,
        offset: UInt32,
        matchTargets matchTargetForFinalComparison: YarrJITMatchTargets,
        defaultMatchTargets: YarrJITMatchTargets
    ) {
        let character = regs.regT0
        let charMask: UInt64 = charSize16 ? 0xffff : 0xff

        func calcShiftAmount(_ positionInLoad: Int) -> UInt64 {
            UInt64((charSize16 ? 16 : 8) * positionInLoad)
        }

        var allCharacters: UInt64 = 0
        var caseMask: UInt64 = 0
        var ignoredCharsMask: UInt64 = 0
        var positionInLoad = 0
        let firstCharInLoad = opListIdx + negativeOffset
        var lastCharInLoad = 0
        for _ in 0..<negativeOffset {
            ignoredCharsMask |= charMask << calcShiftAmount(positionInLoad)
            positionInLoad += 1
        }

        for index in (opListIdx + negativeOffset)..<(opListIdx + numCharsToCheck) {
            let currSlot = opList[index]

            let shiftAmount = calcShiftAmount(positionInLoad)

            if currSlot.isPatternCharacter {
                let currentCharacter = currSlot.character

                lastCharInLoad = index
                allCharacters |= UInt64(currentCharacter) << shiftAmount
                if currSlot.ignoreCase && isASCIIAlpha(currentCharacter) {
                    caseMask |= 32 << shiftAmount
                }
            } else {
                ignoredCharsMask |= charMask << shiftAmount
            }
            positionInLoad += 1
        }

        let span = lastCharInLoad - firstCharInLoad + 1
        let numRealCharsToCheck = span <= 1 ? 1 : 1 << (Int.bitWidth - (span - 1).leadingZeroBitCount)

        if !charSize16 {
            switch numRealCharsToCheck {
            case 1:
                let characters = UInt32(truncatingIfNeeded: allCharacters & 0xff)
                let mask = UInt32(truncatingIfNeeded: caseMask & 0xff)
                readCharacter(&context, offset, character)
                if mask != 0 {
                    context.or32BlindedImmReg(Int32(bitPattern: mask), character)
                }
                emitCharacterCompare32(&context, matchTargetForFinalComparison, defaultMatchTargets, character, characters | mask)
            case 2:
                let characters = UInt32(truncatingIfNeeded: allCharacters & 0xffff)
                let mask = UInt32(truncatingIfNeeded: caseMask & 0xffff)
                let address = negativeOffsetIndexedAddress(&context, offset, character)
                context.load16Unaligned(address, character)
                if mask != 0 {
                    context.or32BlindedImmReg(Int32(bitPattern: mask), character)
                }
                emitCharacterCompare32(&context, matchTargetForFinalComparison, defaultMatchTargets, character, characters | mask)
            case 4:
                let characters = UInt32(truncatingIfNeeded: allCharacters & 0xffff_ffff)
                let mask = UInt32(truncatingIfNeeded: caseMask & 0xffff_ffff)
                let address = negativeOffsetIndexedAddress(&context, offset, character)
                context.load32WithUnalignedHalfWords(address, character)
                if ignoredCharsMask != 0 {
                    context.and32BlindedImmReg(Int32(truncatingIfNeeded: ~ignoredCharsMask), character)
                }
                if mask != 0 {
                    context.or32BlindedImmReg(Int32(bitPattern: mask), character)
                }
                emitCharacterCompare32(&context, matchTargetForFinalComparison, defaultMatchTargets, character, characters | mask)
            case 8:
                emitCharacterCheck8(
                    &context,
                    matchTargetForFinalComparison,
                    defaultMatchTargets,
                    character,
                    offset,
                    allCharacters,
                    caseMask,
                    ignoredCharsMask
                )
            default:
                preconditionFailure()
            }
        } else {
            switch numRealCharsToCheck {
            case 1:
                let characters = UInt32(truncatingIfNeeded: allCharacters & 0xffff_ffff)
                let ignoreCase = caseMask & 0xffff != 0
                if !matchTargetForFinalComparison.hasSucceedTarget {
                    appendFailed(
                        &context,
                        defaultMatchTargets,
                        jumpIfCharNotEquals(&context, characters, offset, character, ignoreCase)
                    )
                } else {
                    appendSucceeded(
                        &context,
                        matchTargetForFinalComparison,
                        jumpIfCharEquals(&context, characters, offset, character, ignoreCase)
                    )
                }
            case 2:
                let characters = UInt32(truncatingIfNeeded: allCharacters & 0xffff_ffff)
                let mask = UInt32(truncatingIfNeeded: caseMask & 0xffff_ffff)
                let address = negativeOffsetIndexedAddress(&context, offset, character)
                context.load32WithUnalignedHalfWords(address, character)
                if mask != 0 {
                    context.or32BlindedImmReg(Int32(bitPattern: mask), character)
                }
                emitCharacterCompare32(&context, matchTargetForFinalComparison, defaultMatchTargets, character, characters | mask)
            case 4:
                emitCharacterCheck8(
                    &context,
                    matchTargetForFinalComparison,
                    defaultMatchTargets,
                    character,
                    offset,
                    allCharacters,
                    caseMask,
                    ignoredCharsMask
                )
            default:
                preconditionFailure()
            }
        }
    }

    // The compare and branch after a load of up to 32 bits.
    private func emitCharacterCompare32(
        _ context: inout YarrJITContext,
        _ matchTargets: YarrJITMatchTargets,
        _ defaultMatchTargets: YarrJITMatchTargets,
        _ character: YarrJITGPR,
        _ expected: UInt32
    ) {
        if !matchTargets.hasSucceedTarget {
            appendFailed(
                &context,
                defaultMatchTargets,
                context.branch32RegBlindedImm(Cond.notEqual, character, Int32(bitPattern: expected))
            )
        } else {
            appendSucceeded(&context, matchTargets, context.branch32RegBlindedImm(Cond.equal, character, Int32(bitPattern: expected)))
        }
    }

    // One 64-bit load, masked, and its compare and branch.
    private mutating func emitCharacterCheck8(
        _ context: inout YarrJITContext,
        _ matchTargets: YarrJITMatchTargets,
        _ defaultMatchTargets: YarrJITMatchTargets,
        _ character: YarrJITGPR,
        _ offset: UInt32,
        _ characters: UInt64,
        _ caseMask: UInt64,
        _ ignoredCharsMask: UInt64
    ) {
        let address = negativeOffsetIndexedAddress(&context, offset, character)
        context.load64(address, character)
        if ignoredCharsMask != 0 {
            context.and64(Int64(bitPattern: ~ignoredCharsMask), character)
        }
        if caseMask != 0 {
            context.or64(Int64(bitPattern: caseMask), character)
        }
        if !matchTargets.hasSucceedTarget {
            appendFailed(
                &context,
                defaultMatchTargets,
                context.branch64(Cond.notEqual, character, Int64(bitPattern: characters | caseMask))
            )
        } else {
            appendSucceeded(
                &context,
                matchTargets,
                context.branch64(Cond.equal, character, Int64(bitPattern: characters | caseMask))
            )
        }
    }

    private mutating func backtrackPatternCharacterOnce(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }

    private mutating func generatePatternCharacterFixed(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        var ch = term.patternCharacter

        let character = regs.regT0
        let countRegister = regs.regT1

        if decodeSurrogatePairs {
            context.append(op: opIndex, jumpIfNoAvailableInput(&context))
        }

        let scaledMaxCount = term.quantityMaxCount * (isBMP(ch) ? 1 : 2)
        positionFromIndex(&context, scaledMaxCount, countRegister)

        let loop = context.label()
        readCharacter(&context, ops[opIndex].checkedOffset - term.inputPosition - scaledMaxCount, character, countRegister)
        // For case-insesitive compares, non-ascii characters that have different
        // upper & lower case representations are converted to a character class.
        assert(
            !term.ignoreCase || isASCIIAlpha(ch)
                || CanonicalizationRange(for: ch, unicode: pattern.eitherUnicode).type == .unique
        )
        if term.ignoreCase && isASCIIAlpha(ch) {
            context.or32(0x20, character)
            ch |= 0x20
        }

        context.append(op: opIndex, context.branch32RegBlindedImm(Cond.notEqual, character, Int32(bitPattern: ch)))
        advance(&context, countRegister, trusted: decodeSurrogatePairs && !isBMP(ch) ? 2 : 1)
        context.link(context.branch32(Cond.notEqual, countRegister, regs.index), to: loop)
    }

    private mutating func backtrackPatternCharacterFixed(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }

    private mutating func generatePatternCharacterGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let ch = term.patternCharacter

        let character = regs.regT0
        let countRegister = regs.regT1

        context.move32Imm(0, countRegister)

        // Unless have a 16 bit pattern character and an 8 bit string - short circuit
        if !(!isLatin1(ch) && !charSize16) {
            var failures = context.jumpList()
            let loop = context.label()
            failures.append(atEndOfInput(&context), &context)
            failures.append(
                jumpIfCharNotEquals(&context, ch, ops[opIndex].checkedOffset - term.inputPosition, character, term.ignoreCase),
                &context
            )

            consumeIndex(&context, trusted: 1)
            if decodeSurrogatePairs && !isBMP(ch) {
                let surrogatePairOk = notAtEndOfInput(&context)
                rewindIndex(&context, trusted: 1)
                failures.append(context.jump(), &context)
                context.link(surrogatePairOk)
                consumeIndex(&context, trusted: 1)
            }
            context.add32(1, countRegister)

            if term.quantityMaxCount == YarrJITTermConstants.quantifyInfinite {
                jump(&context, to: loop)
            } else {
                context.link(
                    context.branch32RegBlindedImm(Cond.notEqual, countRegister, Int32(bitPattern: term.quantityMaxCount)),
                    to: loop
                )
            }

            context.link(failures)
        }
        defineReentryLabel(&context, opIndex)

        storeToFrame(&context, countRegister, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex)
    }

    private mutating func backtrackPatternCharacterGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let countRegister = regs.regT1

        backtrackingLink(&context, opIndex)

        if term.possessive {
            // When term is possessive, we do not need to do backtracking.
            // Just rewind index completely and falling through to the next backtracking.
            loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex, countRegister)
            if decodeSurrogatePairs && !isBMP(term.patternCharacter) {
                context.lshift32(1, countRegister)
            }
            rewindIndex(&context, register: countRegister)
            backtrackingFallthrough(&context)
            return
        }

        loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex, countRegister)
        backtrackingAppend(&context, context.branchTest32(YarrJITResultCondition.zero, countRegister))
        context.sub32(1, countRegister)
        rewindIndex(&context, trusted: decodeSurrogatePairs && !isBMP(term.patternCharacter) ? 2 : 1)
        let reentry = context.reentry(op: opIndex)
        jump(&context, to: reentry)
    }

    private mutating func generatePatternCharacterNonGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let countRegister = regs.regT1

        context.move32Imm(0, countRegister)
        defineReentryLabel(&context, opIndex)
        storeToFrame(&context, countRegister, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex)
    }

    private mutating func backtrackPatternCharacterNonGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let ch = term.patternCharacter

        let character = regs.regT0
        let countRegister = regs.regT1

        backtrackingLink(&context, opIndex)

        loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex, countRegister)

        // Unless have a 16 bit pattern character and an 8 bit string - short circuit
        if !(!isLatin1(ch) && !charSize16) {
            var nonGreedyFailures = context.jumpList()
            nonGreedyFailures.append(atEndOfInput(&context), &context)
            if term.quantityMaxCount != YarrJITTermConstants.quantifyInfinite {
                nonGreedyFailures.append(
                    context.branch32RegBlindedImm(Cond.equal, countRegister, Int32(bitPattern: term.quantityMaxCount)),
                    &context
                )
            }
            nonGreedyFailures.append(
                jumpIfCharNotEquals(&context, ch, ops[opIndex].checkedOffset - term.inputPosition, character, term.ignoreCase),
                &context
            )

            consumeIndex(&context, trusted: 1)
            if decodeSurrogatePairs && !isBMP(ch) {
                let surrogatePairOk = notAtEndOfInput(&context)
                rewindIndex(&context, trusted: 1)
                nonGreedyFailures.append(context.jump(), &context)
                context.link(surrogatePairOk)
                consumeIndex(&context, trusted: 1)
            }
            context.add32(1, countRegister)

            let reentry = context.reentry(op: opIndex)
            jump(&context, to: reentry)
            context.link(nonGreedyFailures)
        }

        if decodeSurrogatePairs && !isBMP(ch) {
            // subtract countRegister*2 for non-BMP characters
            context.lshift32(1, countRegister)
        }

        rewindIndex(&context, register: countRegister)
        backtrackingFallthrough(&context)
    }

    // MARK: CharacterClass

    private mutating func generateCharacterClassOnce(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let characterClass = characterClass(of: term)

        let character = regs.regT0
        let scratch = regs.regT1

        var jumps = context.jumpList()

        if decodeSurrogatePairs {
            jumps.append(jumpIfNoAvailableInput(&context), &context)
            storeToFrame(&context, regs.index, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex)
        }

        if decodeSurrogatePairs && !term.invert && direction == .forward {
            if let sharedLead = pattern.sharedLeadSurrogate(characterClass) {
                readSurrogatePairAndMatchTrail(
                    &context,
                    at: ops[opIndex].checkedOffset - term.inputPosition,
                    character: character,
                    scratch: scratch,
                    index: regs.index,
                    sharedLead: sharedLead,
                    of: characterClass,
                    failures: &jumps
                )
                context.append(op: opIndex, jumps)
                return
            }
        }

        readCharacterForCharacterClassTerm(&context, ops[opIndex].checkedOffset - term.inputPosition, character, regs.index, term)

        matchCharacterClassTermInner(&context, term, &jumps, character, scratch)

        if decodeSurrogatePairs && (!characterClass.hasOneCharacterSize || term.invert) {
            let isBMPChar = context.branch32(Cond.lessThan, character, 0x10000)
            jumps.append(atEndOfInput(&context), &context)
            consumeIndex(&context, trusted: 1)
            context.link(isBMPChar)
        }
        context.append(op: opIndex, jumps)
    }

    private mutating func backtrackCharacterClassOnce(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ fallThroughToCharacterClassFixedCount: Bool
    ) {
        if decodeSurrogatePairs {
            let term = term(opIndex)

            backtrackingLink(&context, opIndex)
            // If we fallthough to the same CharacterClassOnce, we will override this index register, so we do not need
            // to load here.
            if !fallThroughToCharacterClassFixedCount {
                loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex, regs.index)
            }
            backtrackingFallthrough(&context)
        }
        backtrackTermDefault(&context, opIndex)
    }

    private mutating func generateCharacterClassFixed(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let characterClass = characterClass(of: term)

        let character = regs.regT0
        let countRegister = regs.regT1
        let scratch = regs.regT2
        usesT2 = true

        var jumps = context.jumpList()

        if decodeSurrogatePairs {
            if !pattern.isFixedWidthCharacterClass(term) {
                storeToFrame(&context, regs.index, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex)
            }
            jumps.append(jumpIfNoAvailableInput(&context), &context)
        }

        var scaledMaxCount = term.quantityMaxCount

        let nonBMPOnly = decodeSurrogatePairs && !term.invert && characterClass.hasOnlyNonBMPCharacters
        if nonBMPOnly {
            scaledMaxCount *= 2
        }

        if nonBMPOnly && direction == .forward {
            if let sharedLead = pattern.sharedLeadSurrogate(characterClass) {
                // Replace tryReadUnicodeCharImpl + full-codepoint class match
                // with a single 32-bit pair load + lead check + trail-only class match.
                assert(pattern.isFixedWidthCharacterClass(term))
                context.sub32RegBlindedImmReg(regs.index, Int32(bitPattern: scaledMaxCount), countRegister)

                let sharedLoop = context.label()
                readSurrogatePairAndMatchTrail(
                    &context,
                    at: ops[opIndex].checkedOffset - term.inputPosition - scaledMaxCount,
                    character: character,
                    scratch: scratch,
                    index: countRegister,
                    sharedLead: sharedLead,
                    of: characterClass,
                    failures: &jumps
                )
                context.add32(2, countRegister)
                context.link(context.branch32(Cond.notEqual, countRegister, regs.index), to: sharedLoop)
                context.append(op: opIndex, jumps)
                return
            }
        }

        positionFromIndex(&context, scaledMaxCount, countRegister)

        let loop = context.label()
        readCharacterForCharacterClassTerm(
            &context,
            ops[opIndex].checkedOffset - term.inputPosition - scaledMaxCount,
            character,
            countRegister,
            term
        )

        matchCharacterClassTermInner(&context, term, &jumps, character, scratch)

        if decodeSurrogatePairs {
            if pattern.isFixedWidthCharacterClass(term) {
                advance(&context, countRegister, trusted: characterClass.hasNonBMPCharacters ? 2 : 1)
            } else {
                advance(&context, countRegister, trusted: 1)
                let isBMPChar = context.branch32(Cond.lessThan, character, 0x10000)
                jumps.append(atEndOfInput(&context), &context)
                advance(&context, countRegister, trusted: 1)
                consumeIndex(&context, trusted: 1)
                context.link(isBMPChar)
            }
        } else {
            advance(&context, countRegister, trusted: 1)
        }

        context.link(context.branch32(Cond.notEqual, countRegister, regs.index), to: loop)
        context.append(op: opIndex, jumps)
    }

    private mutating func backtrackCharacterClassFixed(_ context: inout YarrJITContext, _ opIndex: Int) {
        if decodeSurrogatePairs {
            let term = term(opIndex)
            if !pattern.isFixedWidthCharacterClass(term) {
                backtrackingLink(&context, opIndex)
                context.linkJumps(op: opIndex)
                loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex, regs.index)
                backtrackingFallthrough(&context)
                return
            }
        }
        backtrackTermDefault(&context, opIndex)
    }

    private mutating func generateCharacterClassGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let characterClass = characterClass(of: term)

        let character = regs.regT0
        let countRegister = regs.regT1
        let scratch = regs.regT2
        usesT2 = true

        if decodeSurrogatePairs && (!characterClass.hasOneCharacterSize || term.invert) {
            storeToFrame(&context, regs.index, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex)
        }
        context.move32Imm(0, countRegister)

        if decodeSurrogatePairs && !term.invert && direction == .forward {
            if let sharedLead = pattern.sharedLeadSurrogate(characterClass) {
                assert(pattern.isFixedWidthCharacterClass(term))
                var sharedFailures = context.jumpList()
                let sharedLoop = context.label()

                // Need at least 2 code units remaining: index + 2 <= length.
                context.add32(2, regs.index, scratch)
                sharedFailures.append(context.branch32(Cond.above, scratch, regs.length), &context)

                readSurrogatePairAndMatchTrail(
                    &context,
                    at: ops[opIndex].checkedOffset - term.inputPosition,
                    character: character,
                    scratch: scratch,
                    index: regs.index,
                    sharedLead: sharedLead,
                    of: characterClass,
                    failures: &sharedFailures
                )

                context.add32(2, regs.index)
                context.add32(1, countRegister)

                if term.quantityMaxCount == YarrJITTermConstants.quantifyInfinite {
                    jump(&context, to: sharedLoop)
                } else {
                    context.link(
                        context.branch32RegBlindedImm(Cond.notEqual, countRegister, Int32(bitPattern: term.quantityMaxCount)),
                        to: sharedLoop
                    )
                }

                context.link(sharedFailures)
                defineReentryLabel(&context, opIndex)
                storeToFrame(&context, countRegister, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex)
                return
            }
        }

        var failures = context.jumpList()
        var failuresDecrementIndex = context.jumpList()
        let loop = context.label()
        failures.append(atEndOfInput(&context), &context)

        readCharacterForCharacterClassTerm(&context, ops[opIndex].checkedOffset - term.inputPosition, character, regs.index, term)

        matchCharacterClassTermInner(&context, term, &failures, character, scratch)

        if decodeSurrogatePairs {
            advanceIndexAfterCharacterClassTermMatch(&context, term, &failuresDecrementIndex, character)
        } else {
            consumeIndex(&context, trusted: 1)
        }
        context.add32(1, countRegister)

        if term.quantityMaxCount == YarrJITTermConstants.quantifyInfinite {
            jump(&context, to: loop)
        } else {
            context.link(context.branch32RegBlindedImm(Cond.notEqual, countRegister, Int32(bitPattern: term.quantityMaxCount)), to: loop)
            if !failuresDecrementIndex.isEmpty {
                // Don't emit the superfluous jump to the next instruction if we don't have any failuresDecrementIndex
                // jumps to link.
                failures.append(context.jump(), &context)
            }
        }

        let rewindsAfterFailure = !failuresDecrementIndex.isEmpty
        context.link(failuresDecrementIndex)
        if rewindsAfterFailure {
            rewindIndex(&context, trusted: 1)
        }

        context.link(failures)
        defineReentryLabel(&context, opIndex)

        storeToFrame(&context, countRegister, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex)
    }

    private mutating func backtrackCharacterClassGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let characterClass = characterClass(of: term)

        let countRegister = regs.regT1

        backtrackingLink(&context, opIndex)

        // Leveraging possessive flag to optimize this backtracking by rewinding entire matching so far. Important thing
        // is possessive in YarrJIT is optional optimization flag: we can leverage this only when we can use it easily.
        // We can completely ignore this flag and still this is OK.
        if term.possessive && (!decodeSurrogatePairs || pattern.isFixedWidthCharacterClass(term)) {
            loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex, countRegister)
            if decodeSurrogatePairs && characterClass.hasNonBMPCharacters {
                context.lshift32(1, countRegister) // 2 code units per match.
            }
            rewindIndex(&context, register: countRegister)
            backtrackingFallthrough(&context)
            return
        }

        loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex, countRegister)
        backtrackingAppend(&context, context.branchTest32(YarrJITResultCondition.zero, countRegister))
        context.sub32(1, countRegister)

        if !decodeSurrogatePairs {
            rewindIndex(&context, trusted: 1)
        } else if pattern.isFixedWidthCharacterClass(term) {
            rewindIndex(&context, trusted: characterClass.hasNonBMPCharacters ? 2 : 1)
        } else {
            // The last matched character occupied two code units iff the two code units
            // preceding the current position (following it when matching backward) form a surrogate pair.
            let character = regs.regT0

            let backtrackToBegin = context.branchTest32(YarrJITResultCondition.zero, countRegister)

            let address = negativeOffsetIndexedAddress(
                &context,
                ops[opIndex].checkedOffset - term.inputPosition + (direction == .backward ? 1 : 2),
                character
            )
            context.load32WithUnalignedHalfWords(address, character)
            context.and32(YarrJITTermConstants.surrogateTagMask, character)
            context.compare32(Cond.equal, character, YarrJITTermConstants.surrogatePairTags, character)
            context.add32(1, character)
            rewindIndex(&context, register: character)
            let reentry = context.reentry(op: opIndex)
            jump(&context, to: reentry)

            context.link(backtrackToBegin)
            loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex, regs.index)
        }
        let reentry = context.reentry(op: opIndex)
        jump(&context, to: reentry)
    }

    private mutating func generateCharacterClassNonGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let countRegister = regs.regT1

        context.move32Imm(0, countRegister)

        if decodeSurrogatePairs {
            storeToFrame(&context, regs.index, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex)
        }

        defineReentryLabel(&context, opIndex)

        storeToFrame(&context, countRegister, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex)
    }

    private mutating func backtrackCharacterClassNonGreedy(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let character = regs.regT0
        let countRegister = regs.regT1
        let scratch = regs.regT2
        usesT2 = true

        var nonGreedyFailures = context.jumpList()
        var nonGreedyFailuresDecrementIndex = context.jumpList()

        backtrackingLink(&context, opIndex)

        loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoMatchAmountIndex, countRegister)

        nonGreedyFailures.append(atEndOfInput(&context), &context)
        nonGreedyFailures.append(
            context.branch32RegBlindedImm(Cond.equal, countRegister, Int32(bitPattern: term.quantityMaxCount)),
            &context
        )

        readCharacterForCharacterClassTerm(&context, ops[opIndex].checkedOffset - term.inputPosition, character, regs.index, term)

        matchCharacterClassTermInner(&context, term, &nonGreedyFailures, character, scratch)

        if decodeSurrogatePairs {
            advanceIndexAfterCharacterClassTermMatch(&context, term, &nonGreedyFailuresDecrementIndex, character)
        } else {
            consumeIndex(&context, trusted: 1)
        }
        context.add32(1, countRegister)

        let reentry = context.reentry(op: opIndex)
        jump(&context, to: reentry)

        let rewindsAfterFailure = !nonGreedyFailuresDecrementIndex.isEmpty
        context.link(nonGreedyFailuresDecrementIndex)
        if rewindsAfterFailure {
            rewindIndex(&context, trusted: 1)
        }
        context.link(nonGreedyFailures)

        if decodeSurrogatePairs {
            loadFromFrame(&context, term.frameLocation + YarrJITTermConstants.backTrackInfoBeginIndex, regs.index)
        } else {
            rewindIndex(&context, register: countRegister)
        }
        backtrackingFallthrough(&context)
    }
}
