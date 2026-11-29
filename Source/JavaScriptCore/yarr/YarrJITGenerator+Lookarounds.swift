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

// The generator's parenthetical assertions (lookahead and lookbehind, positive and negative): their op
// list and the generate and backtrack of the ParentheticalAssertionBegin/End ops. The alternatives inside are the
// parentheses' simple nested alternatives (YarrJITGenerator+Parentheses.swift).

extension YarrJITBackTrackInfo {
    // BackTrackInfoParentheticalAssertion
    fileprivate static let parentheticalAssertionBeginIndex: UInt32 = 0
}

// MARK: - Op list

extension YarrJITGenerator {
    // opCompileParentheticalAssertion
    // Emits ops for a parenthetical assertion. These consist of an
    // YarrOpCode::SimpleNestedAlternativeBegin/Next/End set of nodes wrapping
    // the alternatives, with these wrapped by an outer pair of
    // YarrOpCode::ParentheticalAssertionBegin/End nodes.
    // We can always use the OpSimpleNestedAlternative nodes in the
    // case of parenthetical assertions since these only ever match
    // once, and will never backtrack back into the assertion.
    // Appends the begin ops and returns the frame opCompileAlternative compiles the alternatives from.
    mutating func opCompileParentheticalAssertionBegin(
        _ checkedOffset: UInt32,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) -> YarrOpCompileFrame {
        let disjunctionIndex = pattern[term: alternativeIndex, termIndex].parentheses.disjunction
        let previousDirection = direction
        let (parenBegin, nestedCheckedOffset) = appendParentheticalAssertionBegin(checkedOffset, alternativeIndex, termIndex)
        var frame = YarrOpCompileFrame(
            group: .parentheticalAssertion,
            checkedOffset: checkedOffset,
            alternativeIndex: alternativeIndex,
            termIndex: termIndex,
            disjunction: disjunctionIndex,
            parenBegin: parenBegin
        )
        frame.nestedCheckedOffset = nestedCheckedOffset
        frame.previousDirection = previousDirection
        return frame
    }

    // The assertion's begin op and its first alternative's begin op, in the assertion's direction; returns the begin
    // op's index and the checked offset its alternatives start from.
    private mutating func appendParentheticalAssertionBegin(
        _ checkedOffset: UInt32,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) -> (parenBegin: Int, checkedOffset: UInt32) {
        let term = pattern[term: alternativeIndex, termIndex]
        let isBackward = term.matchDirection == .backward || direction == .backward

        var checkedOffset = checkedOffset
        let parenBegin = ops.count
        appendOp(YarrOp(.parentheticalAssertionBegin))
        ops[parenBegin].checkAdjust = checkedOffset - term.inputPosition
        checkedOffset -= ops[parenBegin].checkAdjust
        ops[parenBegin].checkedOffset = checkedOffset

        direction = term.matchDirection
        if isBackward {
            checkedOffset = 0
        }

        var begin = YarrOp(.simpleNestedAlternativeBegin)
        begin.previousOp = YarrOp.noLink
        begin.term = (alternative: alternativeIndex, index: termIndex)
        appendOp(begin)
        return (parenBegin, checkedOffset)
    }

    // Calculate how much input we need to check for, and if non-zero check.
    // A parenthetical assertion's check never subtracts the disjunction's minimum size.
    mutating func setParentheticalAssertionNestedCheck(
        _ checkedOffset: UInt32,
        _ lastOpIndex: Int,
        _ nestedAlternativeIndex: PatternAlternativeIndex
    ) -> UInt32 {
        ops[lastOpIndex].checkAdjust = alternative(nestedAlternativeIndex).minimumSize
        ops[lastOpIndex].checkedOffset = checkedOffset + ops[lastOpIndex].checkAdjust
        return ops[lastOpIndex].checkedOffset
    }

    // The last alternative's next op becomes the end op; the direction is restored, then the assertion's end op.
    mutating func appendParentheticalAssertionEnd(
        _ parenBegin: Int,
        _ checkedOffset: UInt32,
        _ previousDirection: YarrMatchDirection,
        _ originalCheckedOffset: UInt32,
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int
    ) {
        let termReference = (alternative: alternativeIndex, index: termIndex)
        let last = ops.count - 1
        assert(ops[last].op == .simpleNestedAlternativeNext)
        ops[last].op = .simpleNestedAlternativeEnd
        ops[last].alternative = nil
        ops[last].nextOp = YarrOp.noLink
        ops[last].checkedOffset = checkedOffset
        setNestedAlternativeEnd(begin: parenBegin + 1, end: last)

        direction = previousDirection

        let parenEnd = ops.count
        appendOp(YarrOp(.parentheticalAssertionEnd))

        ops[parenBegin].term = termReference
        ops[parenBegin].previousOp = YarrOp.noLink
        ops[parenBegin].nextOp = parenEnd
        ops[parenEnd].term = termReference
        ops[parenEnd].previousOp = parenBegin
        ops[parenEnd].nextOp = YarrOp.noLink
        ops[parenEnd].checkedOffset = originalCheckedOffset
    }
}

// MARK: - generate and backtrack

extension YarrJITGenerator {
    // YarrOpCode::ParentheticalAssertionBegin/End
    mutating func generateParentheticalAssertionBegin(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let op = ops[opIndex]
        let term = term(opIndex)
        termMatchTargets.append(YarrJITMatchTargets())

        // Store the current index - assertions should not update index, so
        // we will need to restore it upon a successful match.
        let parenthesesFrameLocation = term.frameLocation
        storeToFrame(&context, regs.index, parenthesesFrameLocation + YarrJITBackTrackInfo.parentheticalAssertionBeginIndex)

        if op.checkAdjust != 0 {
            rewindIndex(&context, blinded: Int32(bitPattern: op.checkAdjust))
        }
    }

    mutating func generateParentheticalAssertionEnd(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ termMatchTargets: inout UniqueArray<YarrJITMatchTargets>
    ) {
        let term = term(opIndex)
        termMatchTargets.removeLast()

        // Restore the input index value.
        let parenthesesFrameLocation = term.frameLocation
        loadFromFrame(&context, parenthesesFrameLocation + YarrJITBackTrackInfo.parentheticalAssertionBeginIndex, regs.index)

        // If inverted, a successful match of the assertion must be treated
        // as a failure, clear any nested captures and jump to backtracking.
        if term.invert {
            emitClearCapturesForTerm(&context, term)
            let failure = context.jump()
            context.append(op: opIndex, failure)
            defineReentryLabel(&context, opIndex)
        }
    }

    // YarrOpCode::ParentheticalAssertionBegin/End
    mutating func backtrackParentheticalAssertionBegin(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let term = term(opIndex)
        let endOpIndex = op.nextOp

        // We need to handle the backtracks upon backtracking back out
        // of a parenthetical assertion if either we need to correct
        // the input index, or the assertion was inverted.
        if op.checkAdjust != 0 || term.invert {
            backtrackingLink(&context, opIndex)

            if op.checkAdjust != 0 {
                consumeIndex(&context, blinded: Int32(bitPattern: op.checkAdjust))
            }

            // In an inverted assertion failure to match the subpattern
            // is treated as a successful match - jump to the end of the
            // subpattern. We already have adjusted the input position
            // back to that before the assertion, which is correct.
            if term.invert {
                emitClearCapturesForTerm(&context, term)
                let endReentry = context.reentry(op: endOpIndex)
                jump(&context, to: endReentry)
            }

            backtrackingFallthrough(&context)
        }

        // The End node's jump list will contain any backtracks into
        // the end of the assertion. Also, if inverted, we will have
        // added the failure caused by a successful match to this.
        backtrackingAppend(&context, jumpsOf: endOpIndex)
    }

    mutating func backtrackParentheticalAssertionEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        // Never backtrack into an assertion; later failures bail to before the begin.
        // For positive assertions with captures, we must clear the captures before
        // propagating the backtrack. The assertion matched and set captures, but
        // something after it failed, so those captures must be reset to undefined.
        if !term.invert && shouldRecordSubpatterns && term.containsAnyCaptures {
            backtrackingLink(&context, opIndex)
            emitClearCapturesForTerm(&context, term)
            backtrackingFallthrough(&context)
        }
        var backtracks = context.jumpList()
        backtrackingTake(&context, into: &backtracks)
        context.append(op: opIndex, backtracks)
        // Assertions are atomic to backtracking. Once assertion completes, we can do anything at backtracking: since
        // assertion does not consume any characters, this does not change character position at this place, thus, once
        // it completes, no backtracking exists to change the status to do the following matching again. Thus, we should
        // just jump to corresponding ParentheticalAssertionBegin's backtracking state.
        let toBegin = context.jump()
        context.append(op: opIndex, toBegin)
    }
}
