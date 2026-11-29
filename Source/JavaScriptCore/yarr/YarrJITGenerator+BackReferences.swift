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

internal import JSCSwiftBoundary

// The generator's back references: generate and backtrack, numbered and named, in every quantifier form,
// case-sensitive and case-insensitive.

extension YarrJITBackTrackInfo {
    // BackTrackInfoBackReference
    fileprivate static let backReferenceBeginIndex: UInt32 = 0
    fileprivate static let backReferenceMatchAmountIndex: UInt32 = 1
    fileprivate static let backReferenceSizeIndex: UInt32 = 2
}

// MARK: - Subpattern addresses

extension YarrJITGenerator {
    private func internalSubpatternOutputAddress(_ byteOffset: Int32) -> (base: YarrJITGPR, offset: Int32) {
        assert(needsInternalSubpatternOutput)
        let frame = frameOffset(internalSubpatternOutputOffsetInFrame)
        return (frame.base, frame.offset + byteOffset)
    }

    func subpatternStartAddress(_ subpatternId: UInt32) -> (base: YarrJITGPR, offset: Int32) {
        if needsInternalSubpatternOutput {
            return internalSubpatternOutputAddress(subpatternStartOffset(subpatternId))
        }
        return (regs.output, subpatternStartOffset(subpatternId))
    }

    func subpatternEndAddress(_ subpatternId: UInt32) -> (base: YarrJITGPR, offset: Int32) {
        let address = subpatternStartAddress(subpatternId)
        return (address.base, address.offset + 4)
    }

    func duplicateNamedGroupAddress(_ duplicateNamedGroupId: UInt32) -> (base: YarrJITGPR, offset: Int32) {
        let byteOffset = Int32(pattern.offsetForDuplicateNamedGroupId(duplicateNamedGroupId) * 4)
        if needsInternalSubpatternOutput {
            return internalSubpatternOutputAddress(byteOffset)
        }
        return (regs.output, byteOffset)
    }

    private func loadSubPattern(
        _ context: inout YarrJITContext,
        _ subpatternId: UInt32,
        _ startIndexGPR: YarrJITGPR,
        _ endIndexOrLenGPR: YarrJITGPR
    ) {
        let address = subpatternStartAddress(subpatternId)
        context.loadPair32AddressRegReg(address.base, address.offset, startIndexGPR, endIndexOrLenGPR)
    }

    private func loadSubPatternIdForDuplicateNamedGroup(
        _ context: inout YarrJITContext,
        _ duplicateNamedGroupId: UInt32,
        _ subpatternIdGPR: YarrJITGPR
    ) {
        let address = duplicateNamedGroupAddress(duplicateNamedGroupId)
        context.load32(address.base, address.offset, subpatternIdGPR)
    }

    private func loadSubPatternAddress(_ context: inout YarrJITContext, _ subpatternIdGPR: YarrJITGPR, _ addressGPR: YarrJITGPR) {
        if needsInternalSubpatternOutput {
            let frame = frameOffset(internalSubpatternOutputOffsetInFrame)
            context.getEffectiveAddress(
                YarrJITBaseIndex(base: frame.base, index: subpatternIdGPR, scale: YarrJITScale.timesEight, offset: frame.offset),
                addressGPR
            )
        } else {
            context.getEffectiveAddress(
                YarrJITBaseIndex(base: regs.output, index: subpatternIdGPR, scale: YarrJITScale.timesEight, offset: 0),
                addressGPR
            )
        }
    }

    private func loadSubPattern(
        _ context: inout YarrJITContext,
        subpatternIdGPR: YarrJITGPR,
        _ startIndexGPR: YarrJITGPR,
        _ endIndexOrLenGPR: YarrJITGPR
    ) {
        loadSubPatternAddress(&context, subpatternIdGPR, endIndexOrLenGPR)
        context.loadPair32(endIndexOrLenGPR, startIndexGPR, endIndexOrLenGPR)
    }

    @_lifetime(copy context)
    private func checkNotEnoughInput(_ context: inout YarrJITContext, _ additionalAmount: YarrJITGPR) -> YarrJITJump {
        if direction == .backward {
            return context.branch32(Cond.lessThan, regs.index, additionalAmount)
        }
        context.add32(regs.index, additionalAmount)
        return context.branch32(Cond.above, additionalAmount, regs.length)
    }
}

// MARK: - generate and backtrack

extension YarrJITGenerator {
    mutating func matchBackreference(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ characterMatchFails: inout YarrJITJumpList,
        _ character: YarrJITGPR,
        _ patternIndex: YarrJITGPR,
        _ patternCharacter: YarrJITGPR,
        _ subpatternIdReg: YarrJITGPR?
    ) {
        let term = term(opIndex)
        let checkedOffset = ops[opIndex].checkedOffset
        let subpatternId = term.backReferenceSubpatternId
        let duplicateNamedGroupId =
            pattern.hasDuplicateNamedCaptureGroups ? pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)] : 0

        let loop = context.label()

        if !decodeSurrogatePairs {
            readCharacter(&context, 0, patternCharacter, patternIndex)
        } else {
            // For reading Unicode characters, use the standard resultReg so we can call the standard
            // tryReadUnicodeChar() helper instead of emitting an inlined version.
            readCharacter(&context, 0, character, patternIndex)
            context.move(character, patternCharacter)
        }
        readCharacter(&context, checkedOffset - term.inputPosition, character)

        if !term.ignoreCase {
            // When !decodeSurrogatePairs, readCharacter() emits load8/load16
            // (zero-extended), so the result is always in [0, 0xFFFF] and can
            // never equal errorCodePoint (-1). Only tryReadUnicodeChar() —
            // reached when decodeSurrogatePairs — can produce errorCodePoint.
            if decodeSurrogatePairs {
                characterMatchFails.append(context.branch32(Cond.equal, character, YarrJITTermConstants.errorCodePoint), &context)
            }
            characterMatchFails.append(context.branch32(Cond.notEqual, character, patternCharacter), &context)
        } else if !charSize16 {
            let charactersMatch = context.branch32(Cond.equal, character, patternCharacter)
            context.load16Latin1CanonicalizationTable(character, character)
            context.load16Latin1CanonicalizationTable(patternCharacter, patternCharacter)
            characterMatchFails.append(context.branch32(Cond.notEqual, character, patternCharacter), &context)
            context.link(charactersMatch)
        } else {
            // 16 Bit ignore case matching.
            // RELEASE_ASSERTs: the thunk reads its arguments from these registers.
            precondition(character == Regs.areCanonicallyEquivalentCharArgReg)
            precondition(patternCharacter == Regs.areCanonicallyEquivalentPattCharArgReg)
            precondition(regs.regUnicodeInputAndTrail == Regs.areCanonicallyEquivalentCanonicalModeArgReg)
            assert(decode16BitForBackreferencesWithCalls)

            // When !decodeSurrogatePairs, readCharacter() emits load8/load16
            // (zero-extended), so the result is always in [0, 0xFFFF] and can
            // never equal errorCodePoint (-1). Only tryReadUnicodeChar() —
            // reached when decodeSurrogatePairs — can produce errorCodePoint.
            if decodeSurrogatePairs {
                characterMatchFails.append(context.branch32(Cond.equal, character, YarrJITTermConstants.errorCodePoint), &context)
                characterMatchFails.append(context.branch32(Cond.equal, patternCharacter, YarrJITTermConstants.errorCodePoint), &context)
            }

            var charactersMatch = context.jumpList()
            charactersMatch.append(context.branch32(Cond.equal, character, patternCharacter), &context)
            // Both character and patternCharacter must be ASCII to use the latin1CanonicalizationTable
            // (which has only 256 entries). If either is non-ASCII, fall through to the slow path.
            let characterNotASCII = context.branch32(Cond.greaterThan, character, 127)
            let patternCharNotASCII = context.branch32(Cond.greaterThan, patternCharacter, 127)
            // The ASCII part of latin1CanonicalizationTable works for UCS2 and Unicode patterns.
            context.load16Latin1CanonicalizationTable(character, character)
            context.load16Latin1CanonicalizationTable(patternCharacter, patternCharacter)
            characterMatchFails.append(context.branch32(Cond.notEqual, character, patternCharacter), &context)
            charactersMatch.append(context.jump(), &context)

            context.link(characterNotASCII)
            context.link(patternCharNotASCII)
            // We are safe to use the regUnicodeInputAndTrail register as an argument since it
            // is only used when reading unicode characters.
            // CanonicalMode::Unicode and CanonicalMode::UCS2 (YarrCanonicalize.h), pinned in YarrJITSwiftAssembler.cpp.
            let canonicalMode: Int32 = decodeSurrogatePairs ? 1 : 0
            context.move32Imm(canonicalMode, Regs.areCanonicallyEquivalentCanonicalModeArgReg)

            flushVerboseCompilationLog(&context)
            context.nearCallAreCanonicallyEquivalentThunk()

            // Match return as a bool in character reg.
            characterMatchFails.append(context.branch32RegBlindedImm(Cond.equal, character, 0), &context)
            // Add code to compare non-ASCII Unicode codepoints.
            context.link(charactersMatch)
        }

        consumeIndex(&context, trusted: 1)
        advance(&context, patternIndex, trusted: 1)

        if decodeSurrogatePairs {
            let isBMPChar = context.branch32(Cond.lessThan, patternCharacter, 0x10000)
            consumeIndex(&context, trusted: 1)
            advance(&context, patternIndex, trusted: 1)
            context.link(isBMPChar)
        }

        if duplicateNamedGroupId != 0 {
            let subpatternAddress = character // We can reuse the character register here as we already matched.

            let idReg: YarrJITGPR
            if let subpatternIdReg {
                idReg = subpatternIdReg
            } else {
                idReg = regs.unicodeAndSubpatternIdTemp
                loadSubPatternIdForDuplicateNamedGroup(&context, duplicateNamedGroupId, idReg)
            }
            loadSubPatternAddress(&context, idReg, subpatternAddress)
            let again = context.branch32(Cond.notEqual, patternIndex, subpatternAddress, direction == .backward ? 0 : 4)
            context.link(again, to: loop)
        } else {
            let address = direction == .backward ? subpatternStartAddress(subpatternId) : subpatternEndAddress(subpatternId)
            let again = context.branch32(Cond.notEqual, patternIndex, address.base, address.offset)
            context.link(again, to: loop)
        }
    }

    private func computeBackReferenceSizeAndFirstPatternIndex(
        _ context: inout YarrJITContext,
        _ patternIndex: YarrJITGPR,
        _ patternTemp: YarrJITGPR
    ) {
        context.sub32(patternIndex, patternTemp)
        if direction == .backward {
            context.add32(patternTemp, patternIndex)
        }
    }

    mutating func generateBackReference(_ context: inout YarrJITContext, isNamed: Bool, _ opIndex: Int) {
        let term = term(opIndex)

        let subpatternId = term.backReferenceSubpatternId
        let duplicateNamedGroupId =
            isNamed && pattern.hasDuplicateNamedCaptureGroups ? pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)] : 0
        let parenthesesFrameLocation = term.frameLocation

        let characterOrTemp = regs.regT0
        let patternTemp = regs.regT1
        let patternIndex = regs.regT2
        usesT2 = true

        // InvalidGPRReg
        var subpatternIdReg: YarrJITGPR? = nil

        storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex)
        if term.quantityType != .fixedCount || term.quantityMaxCount != 1 {
            storeToFrame(&context, trusted: 0, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
        }

        var matches = context.jumpList()

        if term.quantityType != .nonGreedy {
            var zeroLengthMatches = context.jumpList()

            if duplicateNamedGroupId != 0 {
                let idReg = !decodeSurrogatePairs ? regs.unicodeAndSubpatternIdTemp : patternTemp
                subpatternIdReg = idReg

                loadSubPatternIdForDuplicateNamedGroup(&context, duplicateNamedGroupId, idReg)
                let emptySubpattern = context.branch32(Cond.equal, 0, idReg)
                if term.quantityType != .fixedCount || term.quantityMaxCount != 1 {
                    // This is an empty match, which is successful.
                    matches.append(emptySubpattern, &context)
                } else {
                    zeroLengthMatches.append(emptySubpattern, &context)
                }

                loadSubPattern(&context, subpatternIdGPR: idReg, patternIndex, patternTemp)
            } else {
                loadSubPattern(&context, subpatternId, patternIndex, patternTemp)
            }

            // An empty match is successful without consuming characters
            if term.quantityType != .fixedCount || term.quantityMaxCount != 1 {
                matches.append(context.branch32(Cond.equal, -1, patternTemp), &context)
                matches.append(context.branch32(Cond.equal, patternIndex, patternTemp), &context)
                context.link(zeroLengthMatches)
            } else {
                zeroLengthMatches.append(context.branch32(Cond.equal, -1, patternTemp), &context)
                let tryNonZeroMatch = context.branch32(Cond.notEqual, patternIndex, patternTemp)
                context.link(zeroLengthMatches)
                storeToFrame(&context, trusted: 1, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
                if term.quantityType == .greedy {
                    storeToFrame(&context, trusted: 0, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceSizeIndex)
                }
                matches.append(context.jump(), &context)
                context.link(tryNonZeroMatch)
            }
        }

        let matchSubpatternIdReg = subpatternIdReg == regs.unicodeAndSubpatternIdTemp ? subpatternIdReg : nil

        switch term.quantityType {
        case .fixedCount:
            let outerLoop = context.label()

            // PatternIndex and patternTemp should contain the pattern start and end index at this point.
            computeBackReferenceSizeAndFirstPatternIndex(&context, patternIndex, patternTemp)
            let notEnoughInput = checkNotEnoughInput(&context, patternTemp)
            context.append(op: opIndex, notEnoughInput)

            var failures = context.jumpList()
            matchBackreference(&context, opIndex, &failures, characterOrTemp, patternIndex, patternTemp, matchSubpatternIdReg)
            context.append(op: opIndex, failures)

            if term.quantityMaxCount != 1 {
                loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex, characterOrTemp)
                context.add32(1, characterOrTemp)
                storeToFrame(&context, characterOrTemp, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
                matches.append(
                    context.branch32BlindedImmReg(Cond.equal, Int32(bitPattern: term.quantityMaxCount), characterOrTemp),
                    &context
                )
                if duplicateNamedGroupId != 0, let idReg = subpatternIdReg {
                    if decodeSurrogatePairs {
                        loadSubPatternIdForDuplicateNamedGroup(&context, duplicateNamedGroupId, idReg)
                    }
                    // At this point, we have already checked that subpatternIdReg has a valid subpatternId.
                    loadSubPattern(&context, subpatternIdGPR: idReg, patternIndex, patternTemp)
                } else {
                    loadSubPattern(&context, subpatternId, patternIndex, patternTemp)
                }
                jump(&context, to: outerLoop)
            }
            context.link(matches)

            storeToFrame(&context, trusted: 1, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)

        case .greedy:
            var incompleteMatches = context.jumpList()

            let outerLoop = context.label()

            // PatternIndex and patternTemp should contain the pattern start and end index at this point.
            computeBackReferenceSizeAndFirstPatternIndex(&context, patternIndex, patternTemp)
            storeToFrame(&context, patternTemp, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceSizeIndex)

            matches.append(checkNotEnoughInput(&context, patternTemp), &context)

            matchBackreference(&context, opIndex, &incompleteMatches, characterOrTemp, patternIndex, patternTemp, matchSubpatternIdReg)

            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex, characterOrTemp)
            context.add32(1, characterOrTemp)
            storeToFrame(&context, characterOrTemp, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
            if term.quantityMaxCount != YarrJITTermConstants.quantifyInfinite {
                matches.append(
                    context.branch32BlindedImmReg(Cond.equal, Int32(bitPattern: term.quantityMaxCount), characterOrTemp),
                    &context
                )
            }
            if duplicateNamedGroupId != 0, let idReg = subpatternIdReg {
                if decodeSurrogatePairs {
                    loadSubPatternIdForDuplicateNamedGroup(&context, duplicateNamedGroupId, idReg)
                }
                // At this point, we have already checked that subpatternIdReg has a valid subpatternId.
                loadSubPattern(&context, subpatternIdGPR: idReg, patternIndex, patternTemp)
            } else {
                loadSubPattern(&context, subpatternId, patternIndex, patternTemp)
            }

            // Store current index in frame for restoring after a partial match
            storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex)
            jump(&context, to: outerLoop)

            context.link(incompleteMatches)
            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex, regs.index)

            context.link(matches)
            defineReentryLabel(&context, opIndex)

        case .nonGreedy:
            var incompleteMatches = context.jumpList()
            var zeroLengthMatches = context.jumpList()

            // Save the initial index before matching so we can restore it
            // if backtracking fails completely. We reuse the backReferenceSize
            // frame slot, which is only used by Greedy for storing match size.
            // beginIndex cannot be used here because it is overwritten on
            // each reentry iteration for partial match recovery.
            storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceSizeIndex)
            matches.append(context.jump(), &context)

            defineReentryLabel(&context, opIndex)

            var nonGreedySubpatternIdReg: YarrJITGPR? = nil
            if duplicateNamedGroupId != 0 {
                let idReg = !decodeSurrogatePairs ? regs.unicodeAndSubpatternIdTemp : patternTemp
                nonGreedySubpatternIdReg = idReg

                loadSubPatternIdForDuplicateNamedGroup(&context, duplicateNamedGroupId, idReg)
                zeroLengthMatches.append(context.branch32(Cond.equal, 0, idReg), &context)

                loadSubPattern(&context, subpatternIdGPR: idReg, patternIndex, patternTemp)
            } else {
                loadSubPattern(&context, subpatternId, patternIndex, patternTemp)
            }

            // An empty match is successful without consuming characters
            zeroLengthMatches.append(context.branch32(Cond.equal, -1, patternTemp), &context)
            let tryNonZeroMatch = context.branch32(Cond.notEqual, patternIndex, patternTemp)
            context.link(zeroLengthMatches)
            storeToFrame(&context, trusted: 1, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
            matches.append(context.jump(), &context)
            context.link(tryNonZeroMatch)

            // Check if we have input remaining to match.
            // Update beginIndex before the check so the backtrack code's
            // zero-width progress guard sees the current position even
            // when checkNotEnoughInput bails out early.
            storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex)
            computeBackReferenceSizeAndFirstPatternIndex(&context, patternIndex, patternTemp)
            matches.append(checkNotEnoughInput(&context, patternTemp), &context)

            let nonGreedyMatchSubpatternIdReg =
                nonGreedySubpatternIdReg == regs.unicodeAndSubpatternIdTemp ? nonGreedySubpatternIdReg : nil
            matchBackreference(
                &context,
                opIndex,
                &incompleteMatches,
                characterOrTemp,
                patternIndex,
                patternTemp,
                nonGreedyMatchSubpatternIdReg
            )

            matches.append(context.jump(), &context)

            context.link(incompleteMatches)
            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex, regs.index)

            context.link(matches)
        }
    }

    mutating func backtrackBackReference(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        context.linkJumps(op: opIndex)
        backtrackingLink(&context, opIndex)

        var failures = context.jumpList()

        let parenthesesFrameLocation = term.frameLocation
        switch term.quantityType {
        case .fixedCount:
            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex, regs.index)

        case .greedy:
            let matchAmount = regs.regT0
            let matchSize = regs.regT1

            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex, matchAmount)
            failures.append(context.branchTest32(YarrJITResultCondition.zero, matchAmount), &context)

            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceSizeIndex, matchSize)
            rewindIndex(&context, register: matchSize)

            context.sub32(1, matchAmount)
            storeToFrame(&context, matchAmount, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
            let reentry = context.reentry(op: opIndex)
            jump(&context, to: reentry)

        case .nonGreedy:
            let matchAmount = regs.regT0
            let beginIndex = regs.regT1

            var nonGreedyFailures = context.jumpList()
            nonGreedyFailures.append(atEndOfInput(&context), &context)
            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex, matchAmount)
            if term.quantityMaxCount != YarrJITTermConstants.quantifyInfinite {
                nonGreedyFailures.append(
                    context.branch32RegBlindedImm(Cond.aboveOrEqual, matchAmount, Int32(bitPattern: term.quantityMaxCount)),
                    &context
                )
            }

            // If the index hasn't advanced past beginIndex and matchAmount > 0,
            // the backreference matched zero-width (undefined or empty capture).
            // Repeating zero-width matches cannot make progress, so fail.
            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceBeginIndex, beginIndex)
            let indexAdvanced = context.branch32(Cond.notEqual, regs.index, beginIndex)
            nonGreedyFailures.append(context.branchTest32(YarrJITResultCondition.nonZero, matchAmount), &context)
            context.link(indexAdvanced)

            context.add32(1, matchAmount)
            storeToFrame(&context, matchAmount, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceMatchAmountIndex)
            let reentry = context.reentry(op: opIndex)
            jump(&context, to: reentry)

            context.link(nonGreedyFailures)
            // Restore the initial index saved before any NonGreedy matching.
            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.backReferenceSizeIndex, regs.index)
        }
        context.link(failures)
        backtrackingFallthrough(&context)
    }
}
