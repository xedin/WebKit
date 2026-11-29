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

// The generator's parenthesized subpatterns: their ops' construction, the nested alternatives, the Once, Terminal and
// FixedCount parentheses' generate and backtrack, and the ParenContext nodes (ParenContextSizes, ParenContext, its
// allocation, free list and save/restore, ParenthesesSubpatternBegin/End).

/// The frame slots of each term's backtracking information, as indices of uintptr_t slots.
enum YarrJITBackTrackInfo {
    fileprivate static let parenthesesOnceBeginIndex: UInt32 = 0
    private static let parenthesesOnceReturnAddressIndex: UInt32 = 1
    fileprivate static let parenthesesTerminalBeginIndex: UInt32 = 0
    fileprivate static let parenthesesTerminalEntryPositionIndex: UInt32 = 1
    fileprivate static let parenthesesBeginIndex: UInt32 = 0
    fileprivate static let parenthesesReturnAddressIndex: UInt32 = 1
    fileprivate static let parenthesesMatchAmountIndex: UInt32 = 2
    fileprivate static let parenthesesParenContextHeadIndex: UInt32 = 3
}

// MARK: - Op list construction

extension YarrJITGenerator {
    private static func disjunctionContainsBacktrackableContent(_ pattern: borrowing YarrPatternModel, _ disjunction: Int) -> Bool {
        let alternativeCount = pattern.alternativeCount(of: disjunction)
        // Multiple alternatives require backtracking to try the next alternative
        if alternativeCount > 1 {
            return true
        }
        for a in 0..<alternativeCount {
            let alternative = PatternAlternativeIndex(disjunction: disjunction, alternative: a)
            for t in 0..<pattern.termCount(of: alternative) {
                let term = pattern[term: alternative, t]
                // Non-fixed quantifiers can backtrack
                if term.quantityType != .fixedCount {
                    return true
                }
                // Back references can cause backtracking
                if term.type == .numberedBackReference || term.type == .namedBackReference {
                    return true
                }
                // ForwardReference always matches empty string - no backtracking needed.

                // Recursively check nested parentheses (use the full check for nested disjunctions)
                if term.type.isParentheses && disjunctionContainsBacktrackableContent(pattern, term.parentheses.disjunction) {
                    return true
                }
            }
        }
        return false
    }

    // opCompileParenthesesSubpattern
    // Appends the begin ops and returns the frame opCompileAlternative compiles the alternatives from.
    mutating func opCompileParenthesesSubpatternBegin(
        _ checkedOffset: UInt32,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) -> YarrOpCompileFrame {
        let opCodes = parenthesesSubpatternOpCodes(alternativeIndex, termIndex)
        let disjunctionIndex = pattern[term: alternativeIndex, termIndex].parentheses.disjunction
        let parenBegin = appendNestedBegin(opCodes.parenthesesBegin, opCodes.alternativeBegin, alternativeIndex, termIndex)
        var frame = YarrOpCompileFrame(
            group: .parentheses,
            checkedOffset: checkedOffset,
            alternativeIndex: alternativeIndex,
            termIndex: termIndex,
            disjunction: disjunctionIndex,
            parenBegin: parenBegin
        )
        frame.alternativeNext = opCodes.alternativeNext
        frame.alternativeEnd = opCodes.alternativeEnd
        frame.parenthesesEnd = opCodes.parenthesesEnd
        return frame
    }

    // opCompileParenthesesSubpattern's choice of nodes, with the flags it sets.
    mutating func parenthesesSubpatternOpCodes(
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) -> (
        parenthesesBegin: YarrOpCode, parenthesesEnd: YarrOpCode, alternativeBegin: YarrOpCode, alternativeNext: YarrOpCode,
        alternativeEnd: YarrOpCode
    ) {
        let term = pattern[term: alternativeIndex, termIndex]
        let parenthesesBeginOpCode: YarrOpCode
        let parenthesesEndOpCode: YarrOpCode
        var alternativeBeginOpCode = YarrOpCode.simpleNestedAlternativeBegin
        var alternativeNextOpCode = YarrOpCode.simpleNestedAlternativeNext
        var alternativeEndOpCode = YarrOpCode.simpleNestedAlternativeEnd

        let disjunctionIndex = term.parentheses.disjunction
        let alternativeCount = pattern.alternativeCount(of: disjunctionIndex)

        if term.quantityMaxCount == 1 && !term.parentheses.isCopy {
            // Select the 'Once' nodes.
            parenthesesBeginOpCode = .parenthesesSubpatternOnceBegin
            parenthesesEndOpCode = .parenthesesSubpatternOnceEnd

            if term.parentheses.isStringList {
                // This is an anchored non-capturing string list parenthesis that can't backtrack, we use the 'string
                // list' nodes. We may need to reorder these if we have an EOL after.
                if term.parentheses.isEOLStringList {
                    // A string list's alternatives hold no parentheses, so reordering them moves no disjunction's
                    // parent.
                    let lastIndex = alternativeCount - 1
                    let last = PatternAlternativeIndex(disjunction: disjunctionIndex, alternative: lastIndex)
                    pattern[alternative: last].isLastAlternative = false
                    pattern.sortAlternativesLongestFirst(of: disjunctionIndex)
                    pattern[alternative: last].isLastAlternative = true
                }
                alternativeBeginOpCode = .stringListAlternativeBegin
                alternativeNextOpCode = .stringListAlternativeNext
                alternativeEndOpCode = .stringListAlternativeEnd
            } else if alternativeCount != 1 {
                // Otherwise, check if there is more than one alternative. If so, we cannot use the 'simple' nodes.
                alternativeBeginOpCode = .nestedAlternativeBegin
                alternativeNextOpCode = .nestedAlternativeNext
                alternativeEndOpCode = .nestedAlternativeEnd
            }
        } else if term.parentheses.isTerminal {
            // Select the 'Terminal' nodes.
            parenthesesBeginOpCode = .parenthesesSubpatternTerminalBegin
            parenthesesEndOpCode = .parenthesesSubpatternTerminalEnd
        } else {
            if term.quantityType == .fixedCount {
                let hasMultipleAlternatives = alternativeCount != 1
                let hasBacktrackableContent =
                    term.quantityMaxCount > 1 && Self.disjunctionContainsBacktrackableContent(pattern, disjunctionIndex)

                if !hasBacktrackableContent && !hasMultipleAlternatives {
                    // Single-alt FixedCount whose body has nothing backtrackable —
                    // capture support is also legal here because no inner term can
                    // observe an intermediate capture value (see ParenthesesSubpattern-
                    // FixedCountBegin's header for the full argument).
                    parenthesesBeginOpCode = .parenthesesSubpatternFixedCountBegin
                    parenthesesEndOpCode = .parenthesesSubpatternFixedCountEnd
                } else {
                    // Multi-alt FixedCount (needs to remember which alternative each
                    // iteration took) or backtrackable inner content (needs to roll
                    // state back across iterations) — use the ParenContext path.
                    containsNestedSubpatterns = true
                    usesT2 = true
                    parenthesesBeginOpCode = .parenthesesSubpatternBegin
                    parenthesesEndOpCode = .parenthesesSubpatternEnd
                }

                // If there is more than one alternative we cannot use the 'simple' nodes.
                if hasMultipleAlternatives {
                    alternativeBeginOpCode = .nestedAlternativeBegin
                    alternativeNextOpCode = .nestedAlternativeNext
                    alternativeEndOpCode = .nestedAlternativeEnd
                }
            } else {
                // Greedy/NonGreedy quantifiers: use generic ParenContext-based nodes.
                containsNestedSubpatterns = true
                parenthesesBeginOpCode = .parenthesesSubpatternBegin
                parenthesesEndOpCode = .parenthesesSubpatternEnd

                // If there is more than one alternative we cannot use the 'simple' nodes.
                if alternativeCount != 1 {
                    alternativeBeginOpCode = .nestedAlternativeBegin
                    alternativeNextOpCode = .nestedAlternativeNext
                    alternativeEndOpCode = .nestedAlternativeEnd
                }
            }
        }

        return (parenthesesBeginOpCode, parenthesesEndOpCode, alternativeBeginOpCode, alternativeNextOpCode, alternativeEndOpCode)
    }

    // The parentheses' begin op and their first alternative's begin op (opCompileParenthesesSubpattern,
    // opCompileParentheticalAssertion); returns the begin op's index.
    private mutating func appendNestedBegin(
        _ parenthesesBeginOpCode: YarrOpCode,
        _ alternativeBeginOpCode: YarrOpCode,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) -> Int {
        let parenBegin = ops.count
        appendOp(YarrOp(parenthesesBeginOpCode))

        var begin = YarrOp(alternativeBeginOpCode)
        begin.previousOp = YarrOp.noLink
        begin.term = (alternative: alternativeIndex, index: termIndex)
        appendOp(begin)
        return parenBegin
    }

    // Calculate how much input we need to check for, and if non-zero check: the nested alternative's check, on the op
    // before it; nil when the checked offset overflows.
    mutating func setNestedCheck(
        _ checkedOffset: UInt32,
        _ lastOpIndex: Int,
        _ nestedAlternativeIndex: PatternAlternativeIndex,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) -> UInt32? {
        let checkAdjust = nestedCheckAdjust(pattern[term: alternativeIndex, termIndex], nestedAlternativeIndex)
        ops[lastOpIndex].checkAdjust = checkAdjust
        let (checkedOffsetResult, overflowed) = checkedOffset.addingReportingOverflow(checkAdjust)
        if overflowed {
            return nil
        }
        ops[lastOpIndex].checkedOffset = checkedOffsetResult
        return checkedOffsetResult
    }

    // The op after a nested alternative, linked to the op before it.
    mutating func appendNestedNext(
        _ alternativeNextOpCode: YarrOpCode,
        _ lastOpIndex: Int,
        _ nestedAlternativeIndex: PatternAlternativeIndex,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) {
        let thisOpIndex = ops.count
        appendOp(YarrOp(alternativeNextOpCode))

        ops[lastOpIndex].alternative = nestedAlternativeIndex
        ops[lastOpIndex].nextOp = thisOpIndex
        ops[thisOpIndex].previousOp = lastOpIndex
        ops[thisOpIndex].term = (alternative: alternativeIndex, index: termIndex)
    }

    // The last alternative's next op becomes the end op, then the parentheses' end op, linked to their begin op.
    mutating func appendNestedEnd(
        _ parenBegin: Int,
        _ alternativeNextOpCode: YarrOpCode,
        _ alternativeEndOpCode: YarrOpCode,
        _ parenthesesEndOpCode: YarrOpCode,
        _ checkedOffset: UInt32,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) {
        let termReference = (alternative: alternativeIndex, index: termIndex)
        let last = ops.count - 1
        assert(ops[last].op == alternativeNextOpCode)
        ops[last].op = alternativeEndOpCode
        ops[last].alternative = nil
        ops[last].nextOp = YarrOp.noLink
        ops[last].checkedOffset = checkedOffset
        setNestedAlternativeEnd(begin: parenBegin + 1, end: last)

        let parenEnd = ops.count
        appendOp(YarrOp(parenthesesEndOpCode))

        ops[parenBegin].term = termReference
        ops[parenBegin].previousOp = YarrOp.noLink
        ops[parenBegin].nextOp = parenEnd
        ops[parenBegin].checkedOffset = checkedOffset
        ops[parenEnd].term = termReference
        ops[parenEnd].previousOp = parenBegin
        ops[parenEnd].nextOp = YarrOp.noLink
        ops[parenEnd].checkedOffset = checkedOffset
    }

    // Gives the begin op of a group's first alternative and each of its next ops the group's end op.
    mutating func setNestedAlternativeEnd(begin: Int, end: Int) {
        var opIndex = begin
        while opIndex != end {
            ops[opIndex].endOp = end
            opIndex = ops[opIndex].nextOp
        }
    }
}

// MARK: - Frame and captures

extension YarrJITGenerator {
    func storeToFrame(_ context: inout YarrJITContext, trusted imm: Int32, _ frameLocation: UInt32) {
        let address = frameOffset(frameLocation)
        context.storePtrImmAddress(imm, address.base, address.offset)
    }

    @_lifetime(copy context)
    private func storeToFrameWithPatch(_ context: inout YarrJITContext, _ frameLocation: UInt32) -> YarrJITDataLabelPtr {
        let address = frameOffset(frameLocation)
        return context.storePtrWithPatch(0, address.base, address.offset)
    }

    private func loadFromFrameAndJump(_ context: inout YarrJITContext, _ frameLocation: UInt32) {
        let address = frameOffset(frameLocation)
        context.farJump(address.base, address.offset)
    }

    // branch32(cond, index, frameAddress().withOffset(frameLocation * sizeof(void*)))
    @_lifetime(copy context)
    private func branchIndexToFrame(
        _ context: inout YarrJITContext,
        _ condition: YarrJITRelationalCondition,
        _ frameLocation: UInt32
    ) -> YarrJITJump {
        let address = frameOffset(frameLocation)
        return context.branch32(condition, regs.index, address.base, address.offset)
    }

    // Used to record subpatterns, should be called in ExecutionMode::IncludeSubpatterns or when
    // needsInternalSubpatternOutput is true (MatchOnly with backreferences).
    private func setSubpatternStart(_ context: inout YarrJITContext, _ reg: YarrJITGPR, _ subpattern: UInt32) {
        assert(subpattern != 0)
        let address = subpatternStartAddress(subpattern)
        context.store32(reg, address.base, address.offset)
    }

    private func setSubpatternEnd(_ context: inout YarrJITContext, _ reg: YarrJITGPR, _ subpattern: UInt32) {
        assert(subpattern != 0)
        let address = subpatternEndAddress(subpattern)
        context.store32(reg, address.base, address.offset)
    }

    mutating func emitClearCapturesForTerm(_ context: inout YarrJITContext, _ term: PatternTerm) {
        if !shouldRecordSubpatterns || !term.containsAnyCaptures {
            return
        }
        var subpattern = term.parentheses.subpatternId
        while subpattern <= term.parentheses.lastSubpatternId {
            clearSubpattern(&context, subpattern)
            subpattern += 1
        }
    }

    private func emitCaptureStart(
        _ context: inout YarrJITContext,
        _ term: PatternTerm,
        _ checkedOffset: UInt32,
        _ indexTemporary: YarrJITGPR,
        _ extraOffset: UInt32 = 0
    ) {
        // FIXME: could avoid offsetting this value in JIT code, apply offsets only afterwards, at the point the results
        // array is being accessed.
        assert(term.capture && shouldRecordSubpatterns)
        let inputOffset = checkedOffset - term.inputPosition + extraOffset
        var positionReg = regs.index
        if inputOffset != 0 {
            positionFromIndex(&context, inputOffset, indexTemporary)
            positionReg = indexTemporary
        }
        if direction == .backward {
            setSubpatternEnd(&context, positionReg, term.parentheses.subpatternId)
        } else {
            setSubpatternStart(&context, positionReg, term.parentheses.subpatternId)
        }
    }

    private mutating func emitCaptureEnd(
        _ context: inout YarrJITContext,
        _ term: PatternTerm,
        _ checkedOffset: UInt32,
        _ indexTemporary: YarrJITGPR
    ) {
        // FIXME: could avoid offsetting this value in JIT code, apply offsets only afterwards, at the point the results
        // array is being accessed.
        assert(term.capture && shouldRecordSubpatterns)
        let subpatternId = term.parentheses.subpatternId
        let inputOffset = checkedOffset - term.inputPosition
        var positionReg = regs.index
        if inputOffset != 0 {
            positionFromIndex(&context, inputOffset, indexTemporary)
            positionReg = indexTemporary
        }
        if direction == .backward {
            setSubpatternStart(&context, positionReg, subpatternId)
        } else {
            setSubpatternEnd(&context, positionReg, subpatternId)
        }
        if pattern.numDuplicateNamedCaptureGroups != 0 {
            let duplicateNamedGroupId = pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)]
            if duplicateNamedGroupId != 0 {
                storeDuplicateNamedGroupSubpatternId(&context, duplicateNamedGroupId, subpatternId)
            }
        }
    }

    private mutating func storeDuplicateNamedGroupSubpatternId(
        _ context: inout YarrJITContext,
        _ duplicateNamedGroupId: UInt32,
        _ subpatternId: UInt32
    ) {
        let address = duplicateNamedGroupAddress(duplicateNamedGroupId)
        context.store32(Int32(bitPattern: subpatternId), address.base, address.offset)
    }

    private func nestedCheckAdjust(_ term: PatternTerm, _ alternativeIndex: PatternAlternativeIndex) -> UInt32 {
        var checkAdjust = alternative(alternativeIndex).minimumSize
        if term.quantityType == .fixedCount && term.quantityMaxCount == 1 && term.type != .parentheticalAssertion {
            checkAdjust -= pattern[disjunction: term.parentheses.disjunction].minimumSize
        }
        return checkAdjust
    }
}

// MARK: - String lists

extension YarrJITGenerator {
    // isEOLStringListAlternative
    private func isEOLStringListAlternative(_ opIndex: Int) -> Bool {
        let op = ops[opIndex]
        if op.op != .stringListAlternativeBegin && op.op != .stringListAlternativeNext {
            return false
        }
        if !term(opIndex).parentheses.isEOLStringList {
            return false
        }
        assert(direction == .forward)
        return true
    }

    // The term's match targets of a string list alternative: the group's end op's jumps and this op's, or a fall
    // through to success on the last alternative.
    private func setStringListMatchTargets(
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>,
        _ opIndex: Int,
        _ alternativeIndex: PatternAlternativeIndex
    ) {
        let targets: YarrJITMatchTargets
        if alternative(alternativeIndex).isLastAlternative {
            targets = YarrJITMatchTargets(preferredTarget: .matchSuccessFallThrough)
        } else {
            targets = YarrJITMatchTargets(succeeded: ops[opIndex].endOp, failed: opIndex, preferredTarget: .matchFailFallThrough)
        }
        termMatchTargets[termMatchTargets.count - 1] = targets
    }

    // StringListAlternativeNext's input check, after its entry point.
    private mutating func generateStringListNext(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ term: PatternTerm,
        _ alternativeIndex: PatternAlternativeIndex,
        _ checkAdjust: UInt32
    ) {
        let prevOpIndex = ops[opIndex].previousOp

        context.linkJumps(op: prevOpIndex)
        context.linkJumps(op: opIndex)
        let lastCheckAdjust = ops[prevOpIndex].checkAdjust
        if isEOLStringListAlternative(opIndex) {
            // Alternatives of an EOL string list are sorted by length, so a length check passed by the previous
            // alternative also holds here. A failed length check skips to the next group of a different length.
            if lastCheckAdjust != checkAdjust {
                assert(lastCheckAdjust > checkAdjust)
                // Reaching here without a length mismatch means the previous group had exactly the remaining
                // length and none of its strings matched, so no shorter group can match either. Fail the
                // whole list, adjusting the index to what the last alternative's failure path expects.
                let lastAlternative = PatternAlternativeIndex(
                    disjunction: term.parentheses.disjunction,
                    alternative: pattern.alternativeCount(of: term.parentheses.disjunction) - 1
                )
                var lastAlternativeCheckAdjust = pattern[alternative: lastAlternative].minimumSize
                if term.quantityType == .fixedCount && term.quantityMaxCount == 1 && term.type != .parentheticalAssertion {
                    lastAlternativeCheckAdjust -= pattern[disjunction: term.parentheses.disjunction].minimumSize
                }
                assert(lastCheckAdjust > lastAlternativeCheckAdjust)
                context.sub32BlindedImmReg(Int32(bitPattern: lastCheckAdjust - lastAlternativeCheckAdjust), regs.index)
                let groupFailure = context.jump()
                context.appendStringListGroupFailure(groupFailure)

                context.linkStringListLengthMismatches()
                context.sub32BlindedImmReg(Int32(bitPattern: lastCheckAdjust - checkAdjust), regs.index)
                let lengthMismatch = context.branch32(Cond.notEqual, regs.index, regs.length)
                context.appendStringListLengthMismatch(lengthMismatch)
            }
            if alternative(alternativeIndex).isLastAlternative {
                context.moveStringListLengthMismatches(intoOp: opIndex)
                context.moveStringListGroupFailures(intoOp: opIndex)
            }
        } else {
            if lastCheckAdjust > checkAdjust {
                context.sub32BlindedImmReg(Int32(bitPattern: lastCheckAdjust - checkAdjust), regs.index)
            } else if checkAdjust > lastCheckAdjust {
                context.add32BlindedImmReg(Int32(bitPattern: checkAdjust - lastCheckAdjust), regs.index)
            }

            let noInput = jumpIfNoAvailableInput(&context)
            context.append(op: opIndex, noInput)
        }
    }
}

// MARK: - generate

extension YarrJITGenerator {
    mutating func generateNestedAlternativeBegin(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)
        let alternativeIndex = op.requiredAlternative
        if op.op == .stringListAlternativeBegin {
            setStringListMatchTargets(&termMatchTargets, opIndex, alternativeIndex)
        }
        // Calculate how much input we need to check for, and if non-zero check.
        let checkAdjust = nestedCheckAdjust(term, alternativeIndex)
        ops[opIndex].checkAdjust = checkAdjust
        if isEOLStringListAlternative(opIndex) {
            assert(!context.hasStringListLengthMismatches)
            assert(!context.hasStringListGroupFailures)
            if checkAdjust != 0 {
                consumeIndex(&context, blinded: Int32(bitPattern: checkAdjust))
            }
            let lengthMismatch = context.branch32(Cond.notEqual, regs.index, regs.length)
            context.appendStringListLengthMismatch(lengthMismatch)
            if alternative(alternativeIndex).isLastAlternative {
                context.moveStringListLengthMismatches(intoOp: opIndex)
            }
        } else if checkAdjust != 0 {
            let noInput = jumpIfNoAvailableInput(&context, checkAdjust)
            context.append(op: opIndex, noInput)
        }
    }

    mutating func generateNestedAlternativeNext(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)
        let alternativeIndex = op.requiredAlternative
        let previousAlternative = ops[op.previousOp].requiredAlternative
        let endOp = op.endOp

        if op.op == .stringListAlternativeNext {
            setStringListMatchTargets(&termMatchTargets, opIndex, alternativeIndex)
        }

        // In the non-simple case, store a 'return address' so we can backtrack correctly.
        if op.op == .nestedAlternativeNext {
            let parenthesesFrameLocation = term.frameLocation
            let returnAddress = storeToFrameWithPatch(
                &context,
                parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex
            )
            context.setReturnAddress(op: opIndex, returnAddress)
        }

        if term.quantityType != .fixedCount && term.quantityMinCount == 0 && alternative(previousAlternative).minimumSize == 0 {
            // If the previous alternative matched without consuming characters then
            // backtrack to try to match while consumming some input.
            // For VariableMin (min > 0) we skip this check; the abort-to-interpreter
            // branch at ParenthesesSubpatternEnd handles forced empty iterations.
            let zeroLengthMatch = branchIndexToFrame(&context, Cond.equal, term.frameLocation)
            context.setJump(op: opIndex, zeroLengthMatch)
        }

        // If we reach here then the last alternative has matched - jump to the
        // End node, to skip over any further alternatives.
        //
        // FIXME: this is logically O(N^2) (though N can be expected to be very
        // small). We could avoid this either by adding an extra jump to the JIT
        // data structures, or by making backtracking code that jumps to Next
        // alternatives are responsible for checking that input is available (if
        // we didn't need to plant the input checks, then jumps would be free).
        if op.op != .stringListAlternativeNext {
            let toEnd = context.jump()
            context.append(op: endOp, toEnd)
        }

        // This is the entry point for the next alternative.
        defineReentryLabel(&context, opIndex)

        // Calculate how much input we need to check for, and if non-zero check.
        let checkAdjust = nestedCheckAdjust(term, alternativeIndex)
        ops[opIndex].checkAdjust = checkAdjust
        if op.op == .stringListAlternativeNext {
            generateStringListNext(&context, opIndex, term, alternativeIndex, checkAdjust)
        } else if checkAdjust != 0 {
            let noInput = jumpIfNoAvailableInput(&context, checkAdjust)
            context.append(op: opIndex, noInput)
        }
    }

    mutating func generateNestedAlternativeEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)
        let previousAlternative = ops[op.previousOp].requiredAlternative

        // In the non-simple case, store a 'return address' so we can backtrack correctly.
        if op.op == .nestedAlternativeEnd {
            let parenthesesFrameLocation = term.frameLocation
            let returnAddress = storeToFrameWithPatch(
                &context,
                parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex
            )
            context.setReturnAddress(op: opIndex, returnAddress)
        }

        // Zero-length match check: only for non-FixedCount with min == 0.
        // FixedCount has its own backtracking handling. For VariableMin
        // (Greedy/NonGreedy with min > 0) we want forced empty iterations
        // to satisfy quantityMinCount; that's handled by the abort-to-interpreter
        // branch in ParenthesesSubpatternEnd's forward emission.
        if term.quantityType != .fixedCount && term.quantityMinCount == 0 && alternative(previousAlternative).minimumSize == 0 {
            // If the previous alternative matched without consuming characters then
            // backtrack to try to match while consumming some input.
            let zeroLengthMatch = branchIndexToFrame(&context, Cond.equal, term.frameLocation)
            context.setJump(op: opIndex, zeroLengthMatch)
        }

        // If this set of alternatives contains more than one alternative,
        // then the Next nodes will have planted jumps to the End, and added
        // them to this node's jumps list.
        context.linkJumps(op: opIndex)
    }

    // YarrOpCode::ParenthesesSubpatternOnceBegin/End
    //
    // These nodes support (optionally) capturing subpatterns, that have a
    // quantity count of 1 (this covers fixed once, and ?/?? quantifiers).
    mutating func generateParenthesesSubpatternOnceBegin(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)

        termMatchTargets.append(YarrJITMatchTargets())

        let parenthesesFrameLocation = term.frameLocation
        assert(term.quantityMaxCount == 1)

        // Upon entry to a Greedy quantified set of parenthese store the index.
        // We'll use this for two purposes:
        //  - To indicate which iteration we are on of matching the remainder of
        //    the expression after the parentheses - the first, including the
        //    match within the parentheses, or the second having skipped over them.
        //  - To check for empty matches, which must be rejected.
        //
        // At the head of a NonGreedy set of parentheses we'll immediately set the
        // value on the stack to -1 (indicating a match skipping the subpattern),
        // and plant a jump to the end. We'll also plant a label to backtrack to
        // to reenter the subpattern later, with a store to set up index on the
        // second iteration.
        //
        // FIXME: for capturing parens, could use the index in the capture array?
        if term.quantityType == .greedy {
            storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesOnceBeginIndex)
        } else if term.quantityType == .nonGreedy {
            storeToFrame(&context, trusted: -1, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesOnceBeginIndex)
            let skip = context.jump()
            context.append(op: opIndex, skip)
            defineReentryLabel(&context, opIndex)
            storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesOnceBeginIndex)
        }

        // If the parenthese are capturing, store the starting index value to the captures array.
        if term.capture && shouldRecordSubpatterns {
            let extraOffset = term.quantityType == .fixedCount ? pattern[disjunction: term.parentheses.disjunction].minimumSize : 0
            emitCaptureStart(&context, term, op.checkedOffset, regs.regT0, extraOffset)
        }
    }

    mutating func generateParenthesesSubpatternOnceEnd(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)
        assert(term.quantityMaxCount == 1)

        termMatchTargets.removeLast()

        // If the nested alternative matched without consuming any characters, punt this back to the interpreter.
        // FIXME: <https://bugs.webkit.org/show_bug.cgi?id=200786> Add ability for the YARR JIT to properly
        // handle nested expressions that can match without consuming characters
        if term.quantityType != .fixedCount && pattern[disjunction: term.parentheses.disjunction].minimumSize == 0 {
            let abort = branchIndexToFrame(&context, Cond.equal, term.frameLocation)
            context.appendAbortExecution(abort)
        }

        // If the parenthese are capturing, store the ending index value to the captures array.
        if term.capture && shouldRecordSubpatterns {
            emitCaptureEnd(&context, term, op.checkedOffset, regs.regT0)
        }

        // If the parentheses are quantified Greedy then add a label to jump back
        // to if we get a failed match from after the parentheses. For NonGreedy
        // parentheses, link the jump from before the subpattern to here.
        if term.quantityType == .greedy {
            defineReentryLabel(&context, opIndex)
        } else if term.quantityType == .nonGreedy {
            context.linkJumps(op: op.previousOp)
        }
    }

    // YarrOpCode::ParenthesesSubpatternTerminalBegin/End
    mutating func generateParenthesesSubpatternTerminalBegin(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)
        assert(!term.capture)
        assert(term.quantityType == .greedy)
        assert(term.quantityMaxCount == YarrJITTermConstants.quantifyInfinite)
        assert(term.quantityMinCount == 0 || term.quantityMinCount == 1)

        termMatchTargets.append(YarrJITMatchTargets())

        // A minimum of one has to tell a failed first iteration from a failed later one
        // when the group backtracks. Every iteration the JIT completes consumes at least
        // one character, because a group whose body can match emptily is diverted to the
        // interpreter at ParenthesesSubpatternTerminalEnd below, so the index the group was
        // entered at is enough: it differs from the current index exactly when an iteration
        // has completed. Recording it here, above the loop, keeps the iteration itself free
        // of bookkeeping.
        if term.quantityMinCount != 0 {
            storeToFrame(&context, regs.index, term.frameLocation + YarrJITBackTrackInfo.parenthesesTerminalEntryPositionIndex)
        }

        // Upon entry set a label to loop back to.
        defineReentryLabel(&context, opIndex)

        // Store the start index of the current match; we need to reject zero
        // length matches.
        storeToFrame(&context, regs.index, term.frameLocation + YarrJITBackTrackInfo.parenthesesTerminalBeginIndex)
    }

    mutating func generateParenthesesSubpatternTerminalEnd(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)
        assert(term.quantityType == .greedy)
        assert(term.quantityMaxCount == YarrJITTermConstants.quantifyInfinite)
        assert(term.quantityMinCount == 0 || term.quantityMinCount == 1)

        termMatchTargets.removeLast()

        // If the nested alternative matched without consuming any characters, punt this back to the interpreter.
        // FIXME: <https://bugs.webkit.org/show_bug.cgi?id=200786> Add ability for the YARR JIT to properly
        // handle nested expressions that can match without consuming characters
        if pattern[disjunction: term.parentheses.disjunction].minimumSize == 0 {
            let abort = branchIndexToFrame(
                &context,
                Cond.equal,
                term.frameLocation + YarrJITBackTrackInfo.parenthesesTerminalBeginIndex
            )
            context.appendAbortExecution(abort)
        }

        // We know that the match is non-zero, we can accept it and
        // loop back up to the head of the subpattern.
        let beginReentry = context.reentry(op: op.previousOp)
        jump(&context, to: beginReentry)

        // This is the entry point to jump to when we stop matching - we will
        // do so once the subpattern cannot match any more.
        defineReentryLabel(&context, opIndex)
    }

    // YarrOpCode::ParenthesesSubpatternFixedCountBegin/End
    //
    // Used to wrap FixedCount parentheses (capturing or non-capturing) whose
    // content has a single alternative and contains nothing backtrackable
    // (no backreferences, no variable quantifiers, no multi-alt). Examples:
    //   (?:abc){3,3}, (?:x){5,5}, ([0-9a-fA-F]){12}, ([0-9]{4}\.){2}
    //
    // The semantics are: match exactly N times. Any failure = total failure.
    // For capturing parens, the body cannot observe intermediate capture
    // values (the safety check above rejects any inner backref), so we only
    // need to set the capture to the last iteration's positions; per-iteration
    // bookkeeping in a ParenContext is not required.
    //
    // Note: We reuse BackTrackInfoParentheses offsets for frame layout
    // compatibility with the interpreter fallback path.
    mutating func generateParenthesesSubpatternFixedCountBegin(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        termMatchTargets.append(YarrJITMatchTargets())

        let term = term(of: op)
        let parenthesesFrameLocation = term.frameLocation

        // Save the initial index so we can restore it on backtrack.
        // The beginIndex slot is reused per-iteration for empty match detection,
        // so we use returnAddressIndex (unused in this single-alt, non-ParenContext path).
        storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex)

        // Initialize the match count to 0.
        storeToFrame(&context, trusted: 0, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex)

        // Set the reentry label for looping.
        defineReentryLabel(&context, opIndex)

        // Clear nested captures at the start of each iteration. ECMAScript
        // requires capture groups to be reset to undefined at the start of
        // each iteration of a quantified group. For a capturing outer, we
        // skip its own id here because BEGIN's setSubpatternStart and END's
        // setSubpatternEnd unconditionally overwrite both halves.
        let firstClear = term.parentheses.subpatternId + (term.capture ? 1 : 0)
        if shouldRecordSubpatterns && firstClear <= term.parentheses.lastSubpatternId {
            var subpattern = firstClear
            while subpattern <= term.parentheses.lastSubpatternId {
                clearSubpattern(&context, subpattern)
                subpattern += 1
            }
        }

        // For capturing parens, record this iteration's starting index.
        if term.capture && shouldRecordSubpatterns {
            emitCaptureStart(&context, term, op.checkedOffset, regs.regT0)
        }

        // Store the current index for empty match detection.
        storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)
    }

    mutating func generateParenthesesSubpatternFixedCountEnd(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(of: op)
        let parenthesesFrameLocation = term.frameLocation

        termMatchTargets.removeLast()

        // If the nested alternative matched without consuming any characters, punt to interpreter.
        // FIXME: <https://bugs.webkit.org/show_bug.cgi?id=200786>
        if pattern[disjunction: term.parentheses.disjunction].minimumSize == 0 {
            let abort = branchIndexToFrame(&context, Cond.equal, parenthesesFrameLocation)
            context.appendAbortExecution(abort)
        }

        // For capturing parens, record this iteration's ending index. After
        // the loop exits with success the surviving values are exactly the
        // last iteration's positions, which is what ECMA requires.
        if term.capture && shouldRecordSubpatterns {
            emitCaptureEnd(&context, term, op.checkedOffset, regs.regT0)
        }

        // Increment the match count.
        let countTemporary = regs.regT0
        loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex, countTemporary)
        context.add32(1, countTemporary)
        storeToFrame(&context, countTemporary, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex)

        // If we haven't matched enough times yet, loop back.
        let again = context.branch32(Cond.below, countTemporary, Int32(bitPattern: term.quantityMaxCount))
        let beginReentry = context.reentry(op: op.previousOp)
        context.link(again, to: beginReentry)

        // We've matched the required number of times, continue to next opcode.
        // Set the reentry point for backtracking to propagate failure upward.
        defineReentryLabel(&context, opIndex)
    }
}

// MARK: - backtrack

extension YarrJITGenerator {
    mutating func backtrackNestedAlternativeBeginOrNext(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let nextOpIndex = op.nextOp
        let isBegin = op.previousOp == YarrOp.noLink
        let isLastAlternative = ops[nextOpIndex].nextOp == YarrOp.noLink
        assert(
            isBegin
                == (op.op == .simpleNestedAlternativeBegin || op.op == .stringListAlternativeBegin
                    || op.op == .nestedAlternativeBegin)
        )
        assert(
            isLastAlternative
                == (ops[nextOpIndex].op == .simpleNestedAlternativeEnd || ops[nextOpIndex].op == .stringListAlternativeEnd
                    || ops[nextOpIndex].op == .nestedAlternativeEnd)
        )

        // Treat an input check failure the same as a failed match.
        backtrackingAppend(&context, jumpsOf: opIndex)

        // Set the backtracks to jump to the appropriate place. We may need
        // to link the backtracks in one of three different way depending on
        // the type of alternative we are dealing with:
        //  - A single alternative, with no siblings.
        //  - The last alternative of a set of two or more.
        //  - An alternative other than the last of a set of two or more.
        //
        // In the case of a single alternative on its own, we don't need to
        // jump anywhere - if the alternative fails to match we can just
        // continue to backtrack out of the parentheses without jumping.
        //
        // In the case of the last alternative in a set of more than one, we
        // need to jump to return back out to the beginning. We'll do so by
        // adding a jump to the End node's jumps list, and linking this
        // when we come to generate the Begin node. For alternatives other
        // than the last, we need to jump to the next alternative.
        //
        // If the alternative had adjusted the input position we must link
        // backtracking to here, correct, and then jump on. If not we can
        // link the backtracks directly to their destination.
        if op.checkAdjust != 0 {
            if !backtrackingIsEmpty(&context) {
                // Handle the cases where we need to link the backtracks here.
                backtrackingLink(&context, opIndex)
                rewindIndex(&context, blinded: Int32(bitPattern: op.checkAdjust))
                if !isLastAlternative {
                    // An alternative that is not the last should jump to its successor.
                    let nextReentry = context.reentry(op: nextOpIndex)
                    jump(&context, to: nextReentry)
                } else if !isBegin {
                    // The last of more than one alternatives must jump back to the beginning.
                    let toBegin = context.jump()
                    context.append(op: nextOpIndex, toBegin)
                } else {
                    // A single alternative on its own can fall through.
                    backtrackingFallthrough(&context)
                }
            }
        } else {
            // Handle the cases where we can link the backtracks directly to their destinations.
            if !isLastAlternative {
                // An alternative that is not the last should jump to its successor.
                let nextReentry = context.reentry(op: nextOpIndex)
                backtrackingLink(&context, to: nextReentry)
            } else if !isBegin {
                // The last of more than one alternatives must jump back to the beginning.
                var jumps = context.jumpList()
                backtrackingTake(&context, into: &jumps)
                context.append(op: nextOpIndex, jumps)
            }
            // In the case of a single alternative on its own do nothing - it can fall through.
        }

        // If there is a backtrack jump from a zero length match link it here.
        if context.hasJump(op: opIndex) {
            backtrackingAppend(&context, context.takeJump(op: opIndex))
        }

        // At this point we've handled the backtracking back into this node.
        // Now link any backtracks that need to jump to here.

        // For non-simple alternatives, link the alternative's 'return address'
        // so that we backtrack back out into the previous alternative.
        if op.op == .nestedAlternativeNext {
            context.appendPendingReturn(op: opIndex)
        }

        // If there is more than one alternative, then the last alternative will
        // have planted a jump to be linked to the end. This jump was added to the
        // End node's jumps list. If we are back at the beginning, link it here.
        if isBegin {
            backtrackingAppend(&context, jumpsOf: op.endOp)
        }
        let contentBacktrackEntry = context.label()
        context.setContentBacktrackEntryLabel(op: opIndex, contentBacktrackEntry)
    }

    mutating func backtrackNestedAlternativeEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)

        // If there is a backtrack jump from a zero length match link it here.
        if context.hasJump(op: opIndex) {
            backtrackingAppend(&context, context.takeJump(op: opIndex))
        }

        // If we backtrack into the end of a simple subpattern do nothing;
        // just continue through into the last alternative. If we backtrack
        // into the end of a non-simple set of alterntives we need to jump
        // to the backtracking return address set up during generation.
        if op.op == .nestedAlternativeEnd {
            backtrackingLink(&context, opIndex)

            // Jump to the return address stored by whichever alternative was taken
            // (stored during forward generation by NestedAlternativeNext/End, and
            // carried across iterations via the ParenContext save/restore).
            let parenthesesFrameLocation = term.frameLocation
            loadFromFrameAndJump(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex)

            // Link the DataLabelPtr associated with the end of the last alternative to this point.
            context.appendPendingReturn(op: opIndex)
        }
        let contentBacktrackEntry = context.label()
        context.setContentBacktrackEntryLabel(op: opIndex, contentBacktrackEntry)
    }

    // YarrOpCode::ParenthesesSubpatternOnceBegin/End
    //
    // When we are backtracking back out of a capturing subpattern we need
    // to clear the start index in the matches output array, to record that
    // this subpattern has not been captured.
    //
    // When backtracking back out of a Greedy quantified subpattern we need
    // to catch this, and try running the remainder of the alternative after
    // the subpattern again, skipping the parentheses.
    //
    // Upon backtracking back into a quantified set of parentheses we need to
    // check whether we were currently skipping the subpattern. If not, we
    // can backtrack into them, if we were we need to either backtrack back
    // out of the start of the parentheses, or jump back to the forwards
    // matching start, depending of whether the match is Greedy or NonGreedy.
    mutating func backtrackParenthesesSubpatternOnceBegin(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)
        assert(term.quantityMaxCount == 1)

        // We only need to backtrack to this point if capturing or greedy.
        if (term.capture && shouldRecordSubpatterns) || term.quantityType == .greedy {
            backtrackingLink(&context, opIndex)

            // If capturing, clear the capture (both start and end).
            if term.capture && shouldRecordSubpatterns {
                let subpatternId = term.parentheses.subpatternId
                clearSubpattern(&context, subpatternId)
                if pattern.numDuplicateNamedCaptureGroups != 0 {
                    let duplicateNamedGroupId = pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)]
                    if duplicateNamedGroupId != 0 {
                        storeDuplicateNamedGroupSubpatternId(&context, duplicateNamedGroupId, 0)
                    }
                }
            }

            // If Greedy, jump to the end.
            if term.quantityType == .greedy {
                // Clear the flag in the stackframe indicating we ran through the subpattern.
                let parenthesesFrameLocation = term.frameLocation
                storeToFrame(&context, trusted: -1, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesOnceBeginIndex)

                // Clear out any nested captures.
                if shouldRecordSubpatterns && term.containsAnyCaptures {
                    var firstPatternId = term.parentheses.subpatternId
                    if term.capture {
                        firstPatternId += 1
                    }
                    var subpattern = firstPatternId
                    while subpattern <= term.parentheses.lastSubpatternId {
                        clearSubpattern(&context, subpattern)

                        if pattern.numDuplicateNamedCaptureGroups != 0 {
                            let duplicateNamedGroupId = pattern.duplicateNamedGroupForSubpatternId[Int(subpattern)]
                            if duplicateNamedGroupId != 0 {
                                storeDuplicateNamedGroupSubpatternId(&context, duplicateNamedGroupId, 0)
                            }
                        }
                        subpattern += 1
                    }
                }

                // Jump to after the parentheses, skipping the subpattern.
                let endReentry = context.reentry(op: op.nextOp)
                jump(&context, to: endReentry)
                // A backtrack from after the parentheses, when skipping the subpattern,
                // will jump back to here.
                context.linkJumps(op: opIndex)
            }

            backtrackingFallthrough(&context)
        }
    }

    mutating func backtrackParenthesesSubpatternOnceEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)

        if term.quantityType != .fixedCount {
            backtrackingLink(&context, opIndex)

            // Check whether we should backtrack back into the parentheses, or if we
            // are currently in a state where we had skipped over the subpattern
            // (in which case the flag value on the stack will be -1).
            let parenthesesFrameLocation = term.frameLocation
            let address = frameOffset(parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesOnceBeginIndex)
            let hadSkipped = context.branch32(Cond.equal, address.base, address.offset, -1)

            if term.quantityType == .greedy {
                // For Greedy parentheses, we skip after having already tried going
                // through the subpattern, so if we get here we're done.
                context.append(op: op.previousOp, hadSkipped)
            } else {
                // For NonGreedy parentheses, we try skipping the subpattern first,
                // so if we get here we need to try running through the subpattern
                // next. Jump back to the start of the parentheses in the forwards
                // matching path.
                assert(term.quantityType == .nonGreedy)
                let beginReentry = context.reentry(op: op.previousOp)
                context.link(hadSkipped, to: beginReentry)
            }

            backtrackingFallthrough(&context)
        }

        backtrackingAppend(&context, jumpsOf: opIndex)
    }

    // YarrOpCode::ParenthesesSubpatternTerminalBegin/End
    //
    // Terminal subpatterns have nothing after them (since it is terminal) to force a backtrack
    // into the previous iteration, so the only backtrack they ever see is their own inner-iteration's
    // content-backtracking. Once the minimum count is met, they can simply accept the iterations.
    mutating func backtrackParenthesesSubpatternTerminalBegin(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)
        let endOpIndex = op.nextOp
        if term.quantityMinCount == 0 {
            // With a minimum of zero, any number of iterations is accepted.
            // Just accepting and returning back to the forward matching path.
            let endReentry = context.reentry(op: endOpIndex)
            backtrackingLink(&context, to: endReentry)
            return
        }

        // If we succeed the iteration at least once, then the group's entry index differs
        // from the current one, and the iterations can be accepted by returning back to the
        // forward matching path. Otherwise, fallthrough.
        assert(term.quantityMinCount == 1)
        backtrackingLink(&context, opIndex)
        let iterated = branchIndexToFrame(
            &context,
            Cond.notEqual,
            term.frameLocation + YarrJITBackTrackInfo.parenthesesTerminalEntryPositionIndex
        )
        let endReentry = context.reentry(op: endOpIndex)
        context.link(iterated, to: endReentry)
        backtrackingFallthrough(&context)
    }

    mutating func backtrackParenthesesSubpatternTerminalEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        // We should never be backtracking to here (hence the 'terminal' in the name).
        assert(backtrackingIsEmpty(&context))
        backtrackingAppend(&context, jumpsOf: opIndex)
    }

    // YarrOpCode::ParenthesesSubpatternFixedCountBegin/End
    //
    // For FixedCount parentheses (capturing or non-capturing) on the fast
    // path, any failure means the entire pattern fails. There's no partial
    // backtracking - we either match exactly N times or we fail completely.
    mutating func backtrackParenthesesSubpatternFixedCountBegin(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        // Any backtrack to Begin means we failed to match the required count.
        // Link any pending backtrack state from the content inside, restore
        // the index to the position when we entered the group (since one or
        // more iterations may have advanced it), clear this paren's capture
        // and any nested captures, then propagate the failure upward.
        let term = term(of: op)
        let parenthesesFrameLocation = term.frameLocation

        backtrackingLink(&context, opIndex)

        loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex, regs.index)

        emitClearCapturesForTerm(&context, term)

        backtrackingFallthrough(&context)
    }

    mutating func backtrackParenthesesSubpatternFixedCountEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        // Backtracking into the End means something after the parentheses failed.
        // For FixedCount, we don't try alternative counts, so just fail.
        backtrackingAppend(&context, jumpsOf: opIndex)
    }

    mutating func backtrackingIsEmpty(_ context: inout YarrJITContext) -> Bool {
        !context.hasLaterFailures && !context.hasPendingReturns && !context.pendingFallthrough
    }
}

// MARK: - ParenContext

/// The sizes a ParenContext's trailing arrays take.
struct YarrJITParenContextSizes {
    let numSubpatterns: UInt32
    fileprivate let numDuplicateNamedCaptures: UInt32
    fileprivate let frameSlots: UInt32
}

/// A ParenContext's layout: next, beginAndMatchAmount (begin, matchAmount) and returnAddress, then, from
/// sizeof(ParenContext), the subpatterns (start, end), the duplicate named captures and the frame slots, end to end.
enum YarrJITParenContext {
    private static let sizeOfParenContext = 24
    fileprivate static let nextOffset: Int32 = 0
    fileprivate static let beginOffset: Int32 = 8
    fileprivate static let matchAmountOffset: Int32 = 12
    fileprivate static let returnAddressOffset: Int32 = 16
    private static let subpatternsOffset = 24

    fileprivate static func sizeFor(_ parenContextSizes: YarrJITParenContextSizes) -> Int {
        sizeOfParenContext + 8 * Int(parenContextSizes.numSubpatterns) + 4 * Int(parenContextSizes.numDuplicateNamedCaptures)
            + 8 * Int(parenContextSizes.frameSlots)
    }

    // An Address offset is an int32_t.
    fileprivate static func subpatternOffset(_ subpattern: UInt32) -> Int32 {
        Int32(truncatingIfNeeded: subpatternsOffset + (Int(subpattern) - 1) * 8)
    }

    fileprivate static func duplicateNamedCaptureOffset(_ parenContextSizes: YarrJITParenContextSizes, _ namedCapture: UInt32) -> Int32 {
        Int32(truncatingIfNeeded: subpatternsOffset + Int(parenContextSizes.numSubpatterns) * 8 + (Int(namedCapture) - 1) * 4)
    }

    fileprivate static func savedFrameOffset(_ parenContextSizes: YarrJITParenContextSizes) -> Int {
        subpatternsOffset + Int(parenContextSizes.numSubpatterns) * 8 + Int(parenContextSizes.numDuplicateNamedCaptures) * 4
    }
}

extension YarrJITGenerator {
    private var parenContextSizes: YarrJITParenContextSizes {
        let recording = shouldRecordSubpatterns
        return YarrJITParenContextSizes(
            numSubpatterns: recording ? pattern.numSubpatterns : 0,
            numDuplicateNamedCaptures: recording ? pattern.numDuplicateNamedCaptureGroups : 0,
            frameSlots: pattern.maxParenContextFrameSize
        )
    }

    func allocateParenContext(_ context: inout YarrJITContext, _ result: YarrJITGPR) {
        context.appendHitMatchLimit(context.branchSub32(YarrJITResultCondition.zero, 1, regs.remainingMatchCount))

        // Try to allocate from freelist first.
        #if arch(arm64)
        let allocateFromStack = context.branchTestPtr(YarrJITResultCondition.zero, regs.freelistRegister)
        context.move(regs.freelistRegister, result)
        context.loadPtr(regs.freelistRegister, YarrJITParenContext.nextOffset, regs.freelistRegister)
        #else
        context.loadPtr(regs.matchingContext, YarrJITGeneratorConstants.matchingContextHolderOffsetOfFreeList, result)
        let allocateFromStack = context.branchTestPtr(YarrJITResultCondition.zero, result)
        context.transferPtr(
            result,
            YarrJITParenContext.nextOffset,
            regs.matchingContext,
            YarrJITGeneratorConstants.matchingContextHolderOffsetOfFreeList
        )
        #endif
        let done = context.jump()

        // Freelist is null, allocate from stack.
        context.link(allocateFromStack)
        let alignment = Int(YarrJITGeneratorConstants.stackAlignmentBytes)
        let parenContextSize = (YarrJITParenContext.sizeFor(parenContextSizes) + alignment - 1) / alignment * alignment
        context.subPtr(Regs.stackPointerRegister, Int32(truncatingIfNeeded: parenContextSize), result)

        context.appendAbortExecution(
            context.branchPtr(
                Cond.above,
                regs.matchingContext,
                YarrJITGeneratorConstants.matchingContextHolderOffsetOfStackLimit,
                result
            )
        )
        context.move(result, Regs.stackPointerRegister)

        context.link(done)
    }

    private func freeParenContext(_ context: inout YarrJITContext, _ headPtrRegister: YarrJITGPR) {
        #if arch(arm64)
        context.storePtr(regs.freelistRegister, headPtrRegister, YarrJITParenContext.nextOffset)
        context.move(headPtrRegister, regs.freelistRegister)
        #else
        context.transferPtr(
            regs.matchingContext,
            YarrJITGeneratorConstants.matchingContextHolderOffsetOfFreeList,
            headPtrRegister,
            YarrJITParenContext.nextOffset
        )
        context.storePtr(headPtrRegister, regs.matchingContext, YarrJITGeneratorConstants.matchingContextHolderOffsetOfFreeList)
        #endif
    }

    private func storeBeginAndMatchAmountToParenContext(
        _ context: inout YarrJITContext,
        _ beginGPR: YarrJITGPR,
        _ matchAmountGPR: YarrJITGPR,
        _ parenContextGPR: YarrJITGPR
    ) {
        assert(YarrJITParenContext.beginOffset + 4 == YarrJITParenContext.matchAmountOffset)
        context.storePair32RegRegRegImm(beginGPR, matchAmountGPR, parenContextGPR, YarrJITParenContext.beginOffset)
    }

    private func loadBeginAndMatchAmountFromParenContext(
        _ context: inout YarrJITContext,
        _ parenContextGPR: YarrJITGPR,
        _ beginGPR: YarrJITGPR,
        _ matchAmountGPR: YarrJITGPR
    ) {
        assert(YarrJITParenContext.beginOffset + 4 == YarrJITParenContext.matchAmountOffset)
        context.loadPair32RegImmRegReg(parenContextGPR, YarrJITParenContext.beginOffset, beginGPR, matchAmountGPR)
    }

    // Frame slots are copied to/from the ParenContext save area by unrolling (small
    // counts) or by walking a pointer (large counts, to bound generated code size).
    #if arch(arm64)
    private static let directCopySlotThreshold: UInt32 = 5

    // Walking copies 16-byte ldp/stp pairs, emitting a runtime loop only once there are
    // enough pairs to amortize its setup; smaller counts are unrolled.
    private static let pairsPerLoopIteration: UInt32 = 4
    private static let minLoopIterations: UInt32 = 2
    #else
    private static let directCopySlotThreshold: UInt32 = 16
    private static let slotsPerLoopIteration: UInt32 = 8
    #endif

    // emitFrameSlotsTransfer's emitUnrolledCopy: `slots` pointer slots from each address on.
    private func emitUnrolledCopy(
        _ context: inout YarrJITContext,
        _ isSave: Bool,
        _ frame: (base: YarrJITGPR, offset: Int32),
        _ parenContext: (base: YarrJITGPR, offset: Int32),
        _ slots: UInt32
    ) {
        var index: UInt32 = 0
        while index < slots {
            let frameSlotOffset = frame.offset &+ Int32(truncatingIfNeeded: index * 8)
            let contextSlotOffset = parenContext.offset &+ Int32(truncatingIfNeeded: index * 8)
            if isSave {
                context.transferPtr(frame.base, frameSlotOffset, parenContext.base, contextSlotOffset)
            } else {
                context.transferPtr(parenContext.base, contextSlotOffset, frame.base, frameSlotOffset)
            }
            index += 1
        }
    }

    // Copy frame slots [firstSlot, lastSlot) between the frame and the ParenContext save area. The
    // save area is indexed relative to firstSlot (i.e. frame slot firstSlot maps to save-area slot
    // 0), so the area only needs to hold maxParenContextFrameSize slots. A group's
    // sibling/ancestor slots do not need to be saved.
    //
    // contextGPR is preserved. framePointerGPR and scratchGPR are clobbered in the walking path.
    private func emitFrameSlotsTransfer(
        _ context: inout YarrJITContext,
        save isSave: Bool,
        _ contextGPR: YarrJITGPR,
        _ framePointerGPR: YarrJITGPR,
        _ scratchGPR: YarrJITGPR,
        _ firstSlot: UInt32,
        _ lastSlot: UInt32
    ) {
        if firstSlot >= lastSlot {
            return
        }

        let count = lastSlot - firstSlot
        let contextSaveAreaOffset = YarrJITParenContext.savedFrameOffset(parenContextSizes)

        // Copy each slot directly if count is less than the threshold.
        if count < Self.directCopySlotThreshold {
            emitUnrolledCopy(
                &context,
                isSave,
                frameOffset(firstSlot),
                (contextGPR, Int32(truncatingIfNeeded: contextSaveAreaOffset)),
                count
            )
            return
        }

        let framePointerBias = Int(frameOffset(0).offset) + Int(firstSlot) * 8
        // The save area is base-relative (frame slot firstSlot -> save-area slot 0), so the context
        // pointer starts at the save-area base regardless of firstSlot.
        let contextPointerBias = contextSaveAreaOffset

        context.addPtrImmPtrRegReg(UInt(bitPattern: framePointerBias), Regs.callFrameRegister, framePointerGPR)
        context.addPtrImmPtrReg(UInt(bitPattern: contextPointerBias), contextGPR)
        var walkedSlots = count

        #if arch(arm64)
        let pairCount = count / 2
        let hasOddSlot = count & 1 != 0

        var loopIterations: UInt32 = 0
        var tailPairs = pairCount
        if pairCount >= Self.pairsPerLoopIteration * Self.minLoopIterations {
            loopIterations = pairCount / Self.pairsPerLoopIteration
            tailPairs = pairCount % Self.pairsPerLoopIteration
        }

        if loopIterations != 0 {
            context.move32Imm(Int32(bitPattern: loopIterations), scratchGPR)
            let loopHead = context.label()
            for _ in 0..<Self.pairsPerLoopIteration {
                emitFrameSlotsCopy(&context, isSave, framePointerGPR, contextGPR, 2)
            }
            context.link(context.branchSub32(YarrJITResultCondition.nonZero, 1, scratchGPR), to: loopHead)
        }
        for _ in 0..<tailPairs {
            emitFrameSlotsCopy(&context, isSave, framePointerGPR, contextGPR, 2)
        }
        if hasOddSlot {
            emitFrameSlotsCopy(&context, isSave, framePointerGPR, contextGPR, 1)
        }
        #else
        // The loop runs count / slotsPerLoopIteration times, so that must be at least 1. Both are
        // constants, so -O folds this away.
        precondition(Self.directCopySlotThreshold >= Self.slotsPerLoopIteration)
        let tailSlots = count % Self.slotsPerLoopIteration
        context.move32Imm(Int32(bitPattern: count / Self.slotsPerLoopIteration), scratchGPR)
        let loopHead = context.label()
        emitUnrolledCopy(&context, isSave, (framePointerGPR, 0), (contextGPR, 0), Self.slotsPerLoopIteration)
        context.addPtrImmReg(Int32(Self.slotsPerLoopIteration * 8), framePointerGPR)
        context.addPtrImmReg(Int32(Self.slotsPerLoopIteration * 8), contextGPR)
        context.link(context.branchSub32(YarrJITResultCondition.nonZero, 1, scratchGPR), to: loopHead)
        emitUnrolledCopy(&context, isSave, (framePointerGPR, 0), (contextGPR, 0), tailSlots)
        walkedSlots -= tailSlots
        #endif

        // Wind contextGPR back to its incoming value.
        context.subPtrImmPtrReg(UInt(bitPattern: contextPointerBias + Int(walkedSlots) * 8), contextGPR)
    }

    #if arch(arm64)
    // emitFrameSlotsTransfer's emitCopy: one slot, or a pair, through post-indexed addresses.
    private func emitFrameSlotsCopy(
        _ context: inout YarrJITContext,
        _ isSave: Bool,
        _ framePointerGPR: YarrJITGPR,
        _ contextGPR: YarrJITGPR,
        _ slots: UInt32
    ) {
        let step = Int32(slots * 8)
        let source = isSave ? framePointerGPR : contextGPR
        let destination = isSave ? contextGPR : framePointerGPR
        if slots == 2 {
            context.transferPair64(source, step, destination, step)
        } else {
            context.transfer64PostIndexPostIndex(source, step, destination, step)
        }
    }
    #endif

    // The duplicate named groups of subpatterns [firstSubpattern, lastSubpattern], ascending.
    private func duplicateNamedCaptureGroups(_ firstSubpattern: UInt32, _ lastSubpattern: UInt32) -> [UInt32] {
        var isSet = [Bool](repeating: false, count: Int(pattern.numDuplicateNamedCaptureGroups) + 1)
        var subpattern = firstSubpattern
        while subpattern <= lastSubpattern {
            let duplicateNamedGroup = pattern.duplicateNamedGroupForSubpatternId[Int(subpattern)]
            if duplicateNamedGroup != 0 {
                isSet[Int(duplicateNamedGroup)] = true
            }
            subpattern += 1
        }
        var groups: [UInt32] = []
        for (group, set) in isSet.enumerated() where set {
            groups.append(UInt32(group))
        }
        return groups
    }

    // On return matchAmountGPR holds the pre-iteration matchAmount for the caller to increment.
    private mutating func saveParenContext(
        _ context: inout YarrJITContext,
        _ parenContextReg: YarrJITGPR,
        matchAmountGPR: YarrJITGPR,
        scratchGPR: YarrJITGPR,
        _ firstSubpattern: UInt32,
        _ lastSubpattern: UInt32,
        _ subpatternBaseFrameLocation: UInt32,
        _ savesReturnAddress: Bool,
        _ lastSlot: UInt32
    ) {
        let hasNamedCaptures = pattern.hasDuplicateNamedCaptureGroups

        // Save only this group's own interior slots [base+4, lastSlot); a group's
        // sibling/ancestor slots are never touched by its iterations, so they do not need to be
        // snapshotted.
        emitFrameSlotsTransfer(
            &context,
            save: true,
            parenContextReg,
            matchAmountGPR,
            scratchGPR,
            subpatternBaseFrameLocation + YarrStackSpaceForBackTrackInfo.parentheses,
            lastSlot
        )

        // Save-at-BEGIN: snapshot the pre-iteration index and matchAmount.
        loadFromFrame(&context, subpatternBaseFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex, matchAmountGPR)
        storeBeginAndMatchAmountToParenContext(&context, regs.index, matchAmountGPR, parenContextReg)
        // returnAddress is only written by multi-alt parens; skip the round-trip otherwise.
        if savesReturnAddress {
            let returnAddress = frameOffset(subpatternBaseFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex)
            context.transferPtr(
                returnAddress.base,
                returnAddress.offset,
                parenContextReg,
                YarrJITParenContext.returnAddressOffset
            )
        }
        if shouldRecordSubpatterns {
            var subpattern = firstSubpattern
            while subpattern <= lastSubpattern {
                let start = subpatternStartAddress(subpattern)
                context.transfer64AddressAddress(
                    start.base,
                    start.offset,
                    parenContextReg,
                    YarrJITParenContext.subpatternOffset(subpattern)
                )
                // Reset nested captures per ECMAScript spec.
                clearSubpattern(&context, subpattern)
                subpattern += 1
            }
            if hasNamedCaptures {
                for duplicateNamedGroupId in duplicateNamedCaptureGroups(firstSubpattern, lastSubpattern) {
                    let address = duplicateNamedGroupAddress(duplicateNamedGroupId)
                    context.transfer32(
                        address.base,
                        address.offset,
                        parenContextReg,
                        YarrJITParenContext.duplicateNamedCaptureOffset(parenContextSizes, duplicateNamedGroupId)
                    )
                    storeDuplicateNamedGroupSubpatternId(&context, duplicateNamedGroupId, 0)
                }
            }
        }
    }

    // On return matchAmountGPR holds the restored matchAmount, so the caller can use it without reloading from the
    // frame.
    private func restoreParenContext(
        _ context: inout YarrJITContext,
        _ parenContextReg: YarrJITGPR,
        matchAmountGPR: YarrJITGPR,
        scratchGPR: YarrJITGPR,
        _ firstSubpattern: UInt32,
        _ lastSubpattern: UInt32,
        _ subpatternBaseFrameLocation: UInt32,
        _ savesReturnAddress: Bool,
        _ lastSlot: UInt32
    ) {
        let hasNamedCaptures = pattern.hasDuplicateNamedCaptureGroups

        // Copy this group's own interior slots back first (this clobbers matchAmountGPR), then load
        // matchAmount into matchAmountGPR so it stays live for the caller.
        emitFrameSlotsTransfer(
            &context,
            save: false,
            parenContextReg,
            matchAmountGPR,
            scratchGPR,
            subpatternBaseFrameLocation + YarrStackSpaceForBackTrackInfo.parentheses,
            lastSlot
        )

        loadBeginAndMatchAmountFromParenContext(&context, parenContextReg, regs.index, matchAmountGPR)
        storeToFrame(&context, regs.index, subpatternBaseFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)
        storeToFrame(&context, matchAmountGPR, subpatternBaseFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex)
        if savesReturnAddress {
            let returnAddress = frameOffset(subpatternBaseFrameLocation + YarrJITBackTrackInfo.parenthesesReturnAddressIndex)
            context.transferPtr(
                parenContextReg,
                YarrJITParenContext.returnAddressOffset,
                returnAddress.base,
                returnAddress.offset
            )
        }
        if shouldRecordSubpatterns {
            var subpattern = firstSubpattern
            while subpattern <= lastSubpattern {
                let start = subpatternStartAddress(subpattern)
                context.transfer64AddressAddress(
                    parenContextReg,
                    YarrJITParenContext.subpatternOffset(subpattern),
                    start.base,
                    start.offset
                )
                subpattern += 1
            }
            if hasNamedCaptures {
                for duplicateNamedGroupId in duplicateNamedCaptureGroups(firstSubpattern, lastSubpattern) {
                    let address = duplicateNamedGroupAddress(duplicateNamedGroupId)
                    context.transfer32(
                        parenContextReg,
                        YarrJITParenContext.duplicateNamedCaptureOffset(parenContextSizes, duplicateNamedGroupId),
                        address.base,
                        address.offset
                    )
                }
            }
        }
    }
}

// MARK: - ParenthesesSubpatternBegin/End

extension YarrJITGenerator {
    // YarrOpCode::ParenthesesSubpatternBegin/End
    //
    // These nodes handle capturing subpatterns and non-capturing subpatterns
    // that need ParenContext for inter-iteration state management. All three
    // quantifier types (FixedCount, Greedy, NonGreedy) share one model:
    //
    //   - matchAmount counts the ParenContexts currently on the stack, exactly
    //     like the interpreter (++ on push, -- on pop; see
    //     append/popParenthesesDisjunctionContext in YarrInterpreter.cpp).
    //   - BEGIN.forward pushes a ParenContext snapshotting the pre-iteration
    //     state (save-at-BEGIN), increments matchAmount, and clears nested
    //     captures for the new iteration.
    //   - END.forward decides whether to loop back for another iteration. It
    //     does NOT touch matchAmount (the push already counted this iteration).
    //   - On backtrack, BEGIN.bt pops the most recent iteration's context; the
    //     pop's decrement is performed by restoreParenContext (which restores
    //     the pre-push count saved in the popped context). It then either accepts
    //     fewer iterations (Greedy) or re-drives an earlier iteration's content
    //     (FixedCount / below-min). Re-driving passes through no increment, so
    //     the count stays correct without any compensating arithmetic.
    //
    // FixedCount is just the case where min == max == N: it loops to exactly N
    // and never accepts fewer, so it always re-drives earlier content on backtrack.
    mutating func generateParenthesesSubpatternBegin(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        termMatchTargets.append(YarrJITMatchTargets())

        let op = ops[opIndex]
        let term = term(of: op)
        let parenthesesFrameLocation = term.frameLocation

        storeToFrame(&context, trusted: 0, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex)
        let head = frameOffset(parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesParenContextHeadIndex)
        context.storePtrImmPtrAddress(0, head.base, head.offset)

        // NonGreedy with min == 0: initially skip the subpattern (set beginIndex = -1
        // and jump to end); on backtrack we re-enter here to try matching it. With
        // min > 0 we fall through to run the mandatory iterations first.
        if term.quantityType == .nonGreedy && term.quantityMinCount == 0 {
            storeToFrame(&context, trusted: -1, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)
            context.append(op: opIndex, context.jump())
        }

        defineReentryLabel(&context, opIndex)
        let currParenContextReg = regs.regT0
        let newParenContextReg = regs.regT1
        let countTemporary = regs.regT2

        loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesParenContextHeadIndex, currParenContextReg)
        allocateParenContext(&context, newParenContextReg)
        context.storePtr(currParenContextReg, newParenContextReg, YarrJITParenContext.nextOffset)
        storeToFrame(&context, newParenContextReg, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesParenContextHeadIndex)

        // Save-at-BEGIN. saveParenContext leaves the pre-iteration matchAmount
        // in regT2 (countTemporary) for the increment below.
        let savesReturnAddress = pattern.alternativeCount(of: term.parentheses.disjunction) > 1
        saveParenContext(
            &context,
            newParenContextReg,
            matchAmountGPR: countTemporary,
            scratchGPR: regs.regT3,
            term.parentheses.subpatternId,
            term.parentheses.lastSubpatternId,
            parenthesesFrameLocation,
            savesReturnAddress,
            pattern[disjunction: term.parentheses.disjunction].callFrameSize
        )

        // Bump matchAmount: the just-pushed context captured the pre-increment value.
        context.add32(1, countTemporary)
        storeToFrame(&context, countTemporary, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex)
        storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)

        // If the parenthese are capturing, store the starting index value to the captures array.
        if term.capture && shouldRecordSubpatterns {
            emitCaptureStart(&context, term, op.checkedOffset, regs.regT0)
        }
    }

    mutating func generateParenthesesSubpatternEnd(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        termMatchTargets.removeLast()

        let op = ops[opIndex]
        let term = term(of: op)
        let beginOpIndex = op.previousOp
        let parenthesesFrameLocation = term.frameLocation

        // If the nested alternative matched without consuming any characters, punt this back to the interpreter.
        // FIXME: <https://bugs.webkit.org/show_bug.cgi?id=200786> Add ability for the YARR JIT to properly
        // handle nested expressions that can match without consuming characters
        if pattern[disjunction: term.parentheses.disjunction].minimumSize == 0 {
            context.appendAbortExecution(branchIndexToFrame(&context, Cond.equal, parenthesesFrameLocation))
        }

        // matchAmount was already incremented at this iteration's BEGIN (on
        // push), so after iteration k it equals k. We only need to read it here
        // for the loop-back comparison below.
        let countTemporary = regs.regT1
        loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex, countTemporary)

        // If the parenthese are capturing, store the ending index value to the captures array.
        if term.capture && shouldRecordSubpatterns {
            emitCaptureEnd(&context, term, op.checkedOffset, regs.regT0)
        }

        switch term.quantityType {
        case .fixedCount, .greedy:
            // FixedCount and Greedy both loop back while we are still below the
            // maximum iteration count (FixedCount has max == N, so it stops at
            // exactly N; Greedy with an infinite max always loops back). If we get
            // a failed match from after the parentheses we re-enter at this label.
            if term.quantityMaxCount != YarrJITTermConstants.quantifyInfinite {
                let again = context.branch32RegBlindedImm(Cond.below, countTemporary, Int32(bitPattern: term.quantityMaxCount))
                let beginReentry = context.reentry(op: beginOpIndex)
                context.link(again, to: beginReentry)
            } else {
                let beginReentry = context.reentry(op: beginOpIndex)
                jump(&context, to: beginReentry)
            }

            defineReentryLabel(&context, opIndex)

        case .nonGreedy:
            // For NonGreedy parentheses, link the jump from before the subpattern to here.
            // For min > 0, run min mandatory iterations before lazily falling through:
            // if matchAmount < min, loop back to BEGIN.reentry to run another iteration.
            if term.quantityMinCount != 0 {
                let again = context.branch32RegBlindedImm(Cond.below, countTemporary, Int32(bitPattern: term.quantityMinCount))
                let beginReentry = context.reentry(op: beginOpIndex)
                context.link(again, to: beginReentry)
            }
            context.linkJumps(op: beginOpIndex)
            defineReentryLabel(&context, opIndex)
        }
    }

    // YarrOpCode::ParenthesesSubpatternBegin/End
    //
    // Capturing or non-capturing subpatterns that need a ParenContext for
    // inter-iteration backtracking: FixedCount with backtrackable content,
    // multi-alt FixedCount, or Greedy/NonGreedy quantifiers. (Capturing
    // FixedCount with non-backtrackable single-alt body is routed instead
    // to ParenthesesSubpatternFixedCountBegin/End above.)
    //
    // In all quantifiers, we always save the state at BEGIN (save-at-BEGIN model).
    // Each iteration's pre-iteration state is snapshotted into a ParenContext that
    // is pushed at BEGIN.fwd and popped at BEGIN.bt. matchAmount counts the
    // ParenContexts currently on the stack: it is incremented once on push at
    // BEGIN.forward, and the matching decrement happens on pop at BEGIN.bt (performed
    // by restoreParenContext, which restores the popped context's saved pre-push
    // count). END.forward does not touch it.
    //
    // On backtrack we restore the popped context and either
    //     1. accept fewer iterations (Greedy at/above min) or,
    //     2. re-drive the previous iteration's content (FixedCount / below min / NonGreedy).
    // FixedCount is simply min == max == N.
    mutating func backtrackParenthesesSubpatternBegin(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)
        let parenthesesFrameLocation = term.frameLocation
        backtrackingLink(&context, opIndex)

        let currParenContextReg = regs.regT0
        let newParenContextReg = regs.regT1
        let countTemporary = regs.regT2

        loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesParenContextHeadIndex, currParenContextReg)

        // restoreParenContext pops the most recent iteration: it restores regs.index
        // and matchAmount to the popped context's pre-push values (that restore is the
        // pop's decrement). We then free the context and either accept fewer iterations
        // (Greedy at/above min) or re-drive the topmost one (FixedCount / below min /
        // NonGreedy; FixedCount has min == max so it never accepts fewer). It returns
        // matchAmount in regT2, which survives freeParenContext below, so we skip
        // reloading it from the frame.
        let savesReturnAddress = pattern.alternativeCount(of: term.parentheses.disjunction) > 1
        restoreParenContext(
            &context,
            currParenContextReg,
            matchAmountGPR: countTemporary,
            scratchGPR: regs.regT3,
            term.parentheses.subpatternId,
            term.parentheses.lastSubpatternId,
            parenthesesFrameLocation,
            savesReturnAddress,
            pattern[disjunction: term.parentheses.disjunction].callFrameSize
        )

        context.loadPtr(currParenContextReg, YarrJITParenContext.nextOffset, newParenContextReg)
        freeParenContext(&context, currParenContextReg)
        storeToFrame(&context, newParenContextReg, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesParenContextHeadIndex)

        let endOpIndex = op.nextOp

        let noPreviousIteration = context.branchTest32(YarrJITResultCondition.zero, countTemporary)
        context.load32(newParenContextReg, YarrJITParenContext.beginOffset, regs.regT3)
        storeToFrame(&context, regs.regT3, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)

        switch term.quantityType {
        case .nonGreedy:
            assert(ops[endOpIndex].op == .parenthesesSubpatternEnd)
            let contentBacktrackEntry = context.contentBacktrackEntryLabel(op: endOpIndex)
            jump(&context, to: contentBacktrackEntry)

            // No earlier iteration to retry: the parens fail. Clear captures, mark
            // the frame as not-run, and propagate to the previous backtrack point.
            //
            // Even if quantityMinCount == 0, we should make it a complete failure.
            // This is because NonGreedy already tried with count = 0, failing and reaching here.
            // So there is no way to proceed further, just propagate a failure.
            context.link(noPreviousIteration)
            if !term.parentheses.isCopy {
                emitClearCapturesForTerm(&context, term)
            }
            storeToFrame(&context, trusted: -1, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)
            backtrackingFallthrough(&context)

        case .fixedCount, .greedy:
            // Greedy: we took as many iterations as possible, so backtracking pops
            // the topmost one. countTemporary now holds the surviving count (the
            // number of contexts still on the stack after the pop). We can accept
            // fewer iterations when that surviving count is still >= min.
            //
            // FixedCount is min == max: the surviving count after a pop is always
            // < min, so the accept-fewer test below is never satisfied and it always
            // re-drives the previous iteration's content (jumping to the content
            // backtrack entry), exactly the desired "match exactly N" behavior.
            // A count of 0 (no previous iteration) is a complete failure.
            if term.quantityMinCount != 0 {
                // Accept the surviving iterations when there are still at least min
                // of them; otherwise re-drive the previous iteration's content.
                let accept = context.branch32RegBlindedImm(Cond.aboveOrEqual, countTemporary, Int32(bitPattern: term.quantityMinCount))
                let endReentry = context.reentry(op: endOpIndex)
                context.link(accept, to: endReentry)

                // Jump to content backtrack entry. The earlier restoreParenContext already left regs.index at the end
                // of iter k.
                assert(ops[endOpIndex].op == .parenthesesSubpatternEnd)
                let contentBacktrackEntry = context.contentBacktrackEntryLabel(op: endOpIndex)
                jump(&context, to: contentBacktrackEntry)

                // Now we are not able to try any backtracking. So parentheses with min-count gets complete failure.
                // We need to clear the state, and go back to the further former backtracking.
                context.link(noPreviousIteration)
                context.linkJumps(op: opIndex)
                emitClearCapturesForTerm(&context, term)
            } else {
                // Try fewer iterations.
                let endReentry = context.reentry(op: endOpIndex)
                jump(&context, to: endReentry)

                context.link(noPreviousIteration)
                // Clear the flag in the stackframe indicating we didn't run through the subpattern.
                storeToFrame(&context, trusted: -1, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)

                // After marking parens as not run, jump to reentry to skip the subpattern.
                let skipReentry = context.reentry(op: endOpIndex)
                jump(&context, to: skipReentry)
                // A backtrack from after the parentheses, when skipping the subpattern,
                // will jump back to here.
                context.linkJumps(op: opIndex)
            }

            storeToFrame(&context, trusted: -1, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)
            backtrackingFallthrough(&context)
        }
    }

    mutating func backtrackParenthesesSubpatternEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(of: op)
        let beginOpIndex = op.previousOp
        let parenthesesFrameLocation = term.frameLocation

        backtrackingLink(&context, opIndex)
        switch term.quantityType {
        case .greedy:
            // Check whether we should backtrack back into the parentheses, or if we
            // are currently in a state where we had skipped over the subpattern
            // (in which case the flag value on the stack will be -1).
            let begin = frameOffset(parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex)
            let hadSkipped = context.branch32(Cond.equal, begin.base, begin.offset, -1)

            // For Greedy parentheses, we skip after having already tried going
            // through the subpattern, so if we get here we're done.
            context.append(op: beginOpIndex, hadSkipped)

        case .nonGreedy:
            // For NonGreedy parentheses, we try skipping the subpattern first,
            // so if we get here we need to try running through the subpattern
            // next. Jump back to the start of the parentheses in the forwards
            // matching path.
            let beginTemporary = regs.regT0
            let countTemporary = regs.regT1

            loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesBeginIndex, beginTemporary)
            let wasSkipped = context.branch32(Cond.equal, beginTemporary, -1)
            let skippedReentry = context.reentry(op: beginOpIndex)
            context.link(wasSkipped, to: skippedReentry)

            var exceededMatchLimit = context.jumpList()

            if term.quantityMaxCount != YarrJITTermConstants.quantifyInfinite {
                loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parenthesesMatchAmountIndex, countTemporary)
                exceededMatchLimit.append(
                    context.branch32RegBlindedImm(Cond.aboveOrEqual, countTemporary, Int32(bitPattern: term.quantityMaxCount)),
                    &context
                )
            }

            let advanced = context.branch32(direction == .backward ? Cond.below : Cond.above, regs.index, beginTemporary)
            let beginReentry = context.reentry(op: beginOpIndex)
            context.link(advanced, to: beginReentry)

            context.link(exceededMatchLimit)

        case .fixedCount:
            // Backtracking into the End means something after the parentheses failed.
            // For FixedCount we just fall through to the content backtrack entry below
            // to re-drive the most recent iteration's content; if it exhausts, it
            // reaches BEGIN.bt which pops to the previous iteration. No special
            // per-context bookkeeping is needed in the unified save-at-BEGIN model.
            break
        }

        backtrackingFallthrough(&context)
        backtrackingAppend(&context, jumpsOf: opIndex)
        let contentBacktrackEntry = context.label()
        context.setContentBacktrackEntryLabel(op: opIndex, contentBacktrackEntry)
    }
}
