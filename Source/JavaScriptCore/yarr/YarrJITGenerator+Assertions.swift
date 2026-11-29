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

// The generator's assertions (the BOL, EOL, BOI, EOI and word boundary terms) and the start and end of input checks
// they share.

extension YarrJITGenerator {
    private func canBeAtStartOfInput(_ opIndex: Int) -> Bool {
        let term = term(opIndex)
        if direction == .backward {
            return term.inputPosition == ops[opIndex].checkedOffset
        }
        return term.inputPosition == 0
    }

    @_lifetime(copy context)
    private func branchIfAtStartOfInput(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ condition: YarrJITRelationalCondition = Cond.equal
    ) -> YarrJITJump {
        assert(canBeAtStartOfInput(opIndex))
        if direction == .backward {
            return context.branch32(condition, regs.index, 0)
        }
        return context.branch32RegBlindedImm(condition, regs.index, Int32(bitPattern: ops[opIndex].checkedOffset))
    }

    private func canBeAtEndOfInput(_ opIndex: Int) -> Bool {
        let term = term(opIndex)
        if direction == .backward {
            return term.inputPosition == 0
        }
        return term.inputPosition == ops[opIndex].checkedOffset
    }

    @_lifetime(copy context)
    private func branchIfAtEndOfInput(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ scratch: YarrJITGPR,
        _ condition: YarrJITRelationalCondition = Cond.equal
    ) -> YarrJITJump {
        assert(canBeAtEndOfInput(opIndex))
        if direction == .backward {
            context.add32BlindedImmRegReg(Int32(bitPattern: ops[opIndex].checkedOffset), regs.index, scratch)
            return context.branch32(condition, scratch, regs.length)
        }
        return context.branch32(condition, regs.index, regs.length)
    }

    private func offsetOfCharacterBefore(_ opIndex: Int) -> UInt32 {
        ops[opIndex].checkedOffset - term(opIndex).inputPosition + (direction == .backward ? 0 : 1)
    }

    private func offsetOfCharacterAfter(_ opIndex: Int) -> UInt32 {
        ops[opIndex].checkedOffset - term(opIndex).inputPosition + (direction == .backward ? 1 : 0)
    }

    // matchCharacterClass(character, scratch, matchDest, charClass), with matchDest as the only target.
    mutating func matchCharacterClass(
        _ context: inout YarrJITContext,
        _ character: YarrJITGPR,
        _ scratch: YarrJITGPR,
        _ matchDest: inout YarrJITJumpList,
        _ characterClass: CharacterClass
    ) {
        var noFailureTarget: YarrJITJumpList? = nil
        matchCharacterClass(&context, character, scratch, &matchDest, &noFailureTarget, characterClass)
    }

    // pattern.eitherUnicode && term.ignoreCase picks the Unicode ignore-case word class.
    func wordcharCharacterClass(_ term: PatternTerm) -> CharacterClass {
        if pattern.eitherUnicode && term.ignoreCase {
            return SharedCharacterClass.wordUnicodeIgnoreCaseChar.characterClass
        }
        return SharedCharacterClass.wordchar.characterClass
    }

    mutating func generateAssertionBOL(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        if term.multiline {
            let character = regs.regT0
            let scratch = regs.regT1

            var matchDest = context.jumpList()
            if canBeAtStartOfInput(opIndex) {
                matchDest.append(branchIfAtStartOfInput(&context, opIndex), &context)
            }

            readCharacter(&context, offsetOfCharacterBefore(opIndex), character)
            matchCharacterClass(&context, character, scratch, &matchDest, SharedCharacterClass.newline.characterClass)
            let failure = context.jump()
            context.append(op: opIndex, failure)

            context.link(matchDest)
        } else {
            // Erk, really should poison out these alternatives early. :-/
            if !canBeAtStartOfInput(opIndex) {
                let failure = context.jump()
                context.append(op: opIndex, failure)
            } else {
                let failure = branchIfAtStartOfInput(&context, opIndex, Cond.notEqual)
                context.append(op: opIndex, failure)
            }
        }
    }

    mutating func backtrackAssertionBOL(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }

    mutating func generateAssertionEOL(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let character = regs.regT0
        let scratch = regs.regT1

        if term.multiline {
            var matchDest = context.jumpList()
            if canBeAtEndOfInput(opIndex) {
                matchDest.append(branchIfAtEndOfInput(&context, opIndex, scratch), &context)
            }

            readCharacter(&context, offsetOfCharacterAfter(opIndex), character)
            matchCharacterClass(&context, character, scratch, &matchDest, SharedCharacterClass.newline.characterClass)
            let failure = context.jump()
            context.append(op: opIndex, failure)

            context.link(matchDest)
        } else {
            if canBeAtEndOfInput(opIndex) {
                let failure = branchIfAtEndOfInput(&context, opIndex, scratch, Cond.notEqual)
                context.append(op: opIndex, failure)
            } else {
                // Erk, really should poison out these alternatives early. :-/
                let failure = context.jump()
                context.append(op: opIndex, failure)
            }
        }
    }

    mutating func backtrackAssertionEOL(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }

    mutating func generateAssertionBOI(_ context: inout YarrJITContext, _ opIndex: Int) {
        if !canBeAtStartOfInput(opIndex) {
            let failure = context.jump()
            context.append(op: opIndex, failure)
        } else {
            let failure = branchIfAtStartOfInput(&context, opIndex, Cond.notEqual)
            context.append(op: opIndex, failure)
        }
    }

    mutating func backtrackAssertionBOI(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }

    mutating func generateAssertionEOI(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)
        let checkedOffset = ops[opIndex].checkedOffset

        let character = regs.regT0
        let scratch = regs.regT1

        if term.withOptionalLineTerminator {
            // Equivalent to (?=(?:\r\n|\n|\r|\u2028|\u2029)?(?-m:$))
            assert(direction == .forward)

            var success = context.jumpList()

            // Condition 1: already at EOI
            if term.inputPosition == checkedOffset {
                success.append(atEndOfInput(&context), &context)
            }

            readCharacter(&context, checkedOffset - term.inputPosition, character)

            // Not a line terminator -> failure.
            var isLineTerminator = context.jumpList()
            matchCharacterClass(&context, character, scratch, &isLineTerminator, SharedCharacterClass.newline.characterClass)
            let notLineTerminator = context.jump()
            context.append(op: opIndex, notLineTerminator)
            context.link(isLineTerminator)

            // Condition 2: consuming this one line terminator reaches EOI
            if term.inputPosition == checkedOffset {
                context.sub32(regs.length, 1, scratch)
                success.append(context.branch32(Cond.equal, regs.index, scratch), &context)
            } else if term.inputPosition + 1 == checkedOffset {
                success.append(atEndOfInput(&context), &context)
            }

            // Dispatch on \r vs single-char line terminator
            let isCR = context.branch32(Cond.equal, character, 0x0d)
            let notAtEnd = context.jump() // single-char line terminator not at EOI -> failure.
            context.append(op: opIndex, notAtEnd)

            // \r: condition 3 (\r\n)
            context.link(isCR)

            // Condition 3: \r\n
            if term.inputPosition == checkedOffset {
                context.sub32(regs.length, 2, scratch)
                let notBeforeLast = context.branch32(Cond.notEqual, regs.index, scratch)
                context.append(op: opIndex, notBeforeLast)
                context.add32(1, regs.index, scratch)
                readCharacter(&context, 0, character, scratch)
                let notLF = context.branch32(Cond.notEqual, character, 0x0a)
                context.append(op: opIndex, notLF)
            } else if term.inputPosition + 1 == checkedOffset {
                context.sub32(regs.length, 1, scratch)
                let notBeforeLast = context.branch32(Cond.notEqual, regs.index, scratch)
                context.append(op: opIndex, notBeforeLast)
                readCharacter(&context, 0, character)
                let notLF = context.branch32(Cond.notEqual, character, 0x0a)
                context.append(op: opIndex, notLF)
            } else if term.inputPosition + 2 == checkedOffset {
                let notAtEnd = context.branch32(Cond.notEqual, regs.index, regs.length)
                context.append(op: opIndex, notAtEnd)
                readCharacter(&context, 1, character)
                let notLF = context.branch32(Cond.notEqual, character, 0x0a)
                context.append(op: opIndex, notLF)
            } else {
                let failure = context.jump() // \r not at EOI -> failure.
                context.append(op: opIndex, failure)
            }

            context.link(success)
        } else {
            if canBeAtEndOfInput(opIndex) {
                let failure = branchIfAtEndOfInput(&context, opIndex, scratch, Cond.notEqual)
                context.append(op: opIndex, failure)
            } else {
                let failure = context.jump()
                context.append(op: opIndex, failure)
            }
        }
    }

    mutating func backtrackAssertionEOI(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }

    // Also falls though on nextIsNotWordChar.
    private mutating func matchAssertionWordchar(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        _ nextIsWordChar: inout YarrJITJumpList,
        _ nextIsNotWordChar: inout YarrJITJumpList
    ) {
        let term = term(opIndex)

        let character = regs.regT0
        let scratch = regs.regT1

        if canBeAtEndOfInput(opIndex) {
            nextIsNotWordChar.append(branchIfAtEndOfInput(&context, opIndex, scratch), &context)
        }

        readCharacter(&context, offsetOfCharacterAfter(opIndex), character)

        matchCharacterClass(&context, character, scratch, &nextIsWordChar, wordcharCharacterClass(term))
    }

    mutating func generateAssertionWordBoundary(_ context: inout YarrJITContext, _ opIndex: Int) {
        let term = term(opIndex)

        let character = regs.regT0
        let scratch = regs.regT1

        // A list, since a jump cannot be optional.
        var atBegin = context.jumpList()
        var matchDest = context.jumpList()
        if canBeAtStartOfInput(opIndex) {
            atBegin.append(branchIfAtStartOfInput(&context, opIndex), &context)
        }
        readCharacter(&context, offsetOfCharacterBefore(opIndex), character)

        matchCharacterClass(&context, character, scratch, &matchDest, wordcharCharacterClass(term))
        context.link(atBegin)

        // We fall through to here if the last character was not a wordchar.
        var nonWordCharThenWordChar = context.jumpList()
        var nonWordCharThenNonWordChar = context.jumpList()
        if term.invert {
            matchAssertionWordchar(&context, opIndex, &nonWordCharThenNonWordChar, &nonWordCharThenWordChar)
            nonWordCharThenWordChar.append(context.jump(), &context)
        } else {
            matchAssertionWordchar(&context, opIndex, &nonWordCharThenWordChar, &nonWordCharThenNonWordChar)
            nonWordCharThenNonWordChar.append(context.jump(), &context)
        }
        context.append(op: opIndex, nonWordCharThenNonWordChar)

        // We jump here if the last character was a wordchar.
        context.link(matchDest)
        var wordCharThenWordChar = context.jumpList()
        var wordCharThenNonWordChar = context.jumpList()
        if term.invert {
            matchAssertionWordchar(&context, opIndex, &wordCharThenNonWordChar, &wordCharThenWordChar)
            wordCharThenWordChar.append(context.jump(), &context)
        } else {
            matchAssertionWordchar(&context, opIndex, &wordCharThenWordChar, &wordCharThenNonWordChar)
            // This can fall-though!
        }

        context.append(op: opIndex, wordCharThenWordChar)

        context.link(nonWordCharThenWordChar)
        context.link(wordCharThenNonWordChar)
    }

    mutating func backtrackAssertionWordBoundary(_ context: inout YarrJITContext, _ opIndex: Int) {
        backtrackTermDefault(&context, opIndex)
    }
}
