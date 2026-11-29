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

// The scalar Boyer-Moore search loop and its bitmap lookup.

extension YarrJITGenerator {
    // getBoyerMooreBitmap: a map an earlier compile saved into the code block (reusableBoyerMooreBitmapIndex), or a
    // copy kept with this compile's maps. The assembler makes that choice and returns the id of the map's storage, never
    // its address.
    func getBoyerMooreBitmap(_ context: inout YarrJITContext, _ map: YarrBoyerMooreMap) -> YarrJITTableID {
        let bitmap = context.boyerMooreBitmap(map.word0, map.word1)
        assert(!bitmap.isEmpty())
        return bitmap
    }

    // Generate the scalar Boyer-Moore search loop.
    // This handles both the characters fast path (1-2 candidate characters) and the bitmap path.
    // Parameters:
    //   - map: the Boyer-Moore bitmap
    //   - charactersFastPath: optional fast path for 1-2 character candidates
    //   - strideLength: how much to advance on each iteration (endIndex - beginIndex)
    //   - endIndex: the end index of the BM range
    //   - checkedOffset: the offset being checked
    //   - matched: JumpList to append match jumps to
    mutating func generateBoyerMooreScalarLoop(
        _ context: inout YarrJITContext,
        map: YarrBoyerMooreMap,
        fastCandidates: YarrBoyerMooreFastCandidates,
        strideLength: UInt32,
        endIndex: UInt32,
        checkedOffset: UInt32,
        matched: inout YarrJITJumpList
    ) {
        // Unsigned: checkedOffset >= endIndex - 1 wherever a Boyer-Moore range is chosen.
        let negativeCharacterOffset = checkedOffset &- endIndex &+ 1

        if fastCandidates.isValid && !fastCandidates.isEmpty {
            // The two branches below cover YarrBoyerMooreFastCandidates.maxSize, 2.
            assert(fastCandidates.count <= 2)
            if verboseCompilation {
                let second = fastCandidates.count > 1 ? ", \(fastCandidates[1])" : ""
                verboseCompilationLog += "Found characters fastpath lookahead isValid:(true),characters:(\(fastCandidates[0])\(second))\n"
            }
            jitComment(&context, "BMSearch characters fastpath")
            let loopHead = context.label()
            readCharacterRaw(&context, negativeCharacterOffset, regs.regT0, regs.index)
            matched.append(context.branch32(Cond.equal, regs.regT0, Int32(bitPattern: fastCandidates[0])), &context)
            if fastCandidates.count > 1 {
                matched.append(context.branch32(Cond.equal, regs.regT0, Int32(bitPattern: fastCandidates[1])), &context)
            }
            let hasInput = jumpIfAvailableInput(&context, strideLength)
            context.link(hasInput, to: loopHead)
            return
        }

        if verboseCompilation {
            verboseCompilationLog += "Found bitmap lookahead count:(\(map.count))\n"
        }
        let bitmap = getBoyerMooreBitmap(&context, map)
        jitComment(&context, "BMSearch bitmap lookahead")
        context.moveTableAddress(bitmap, regs.regT1)
        let loopHead = context.label()
        readCharacterRaw(&context, negativeCharacterOffset, regs.regT0, regs.index)
        // The map is two 64-bit words: bit 6 of the character picks the word, its low 6 bits the bit.
        #if arch(arm64)
        context.extractUnsignedBitfield32(regs.regT0, 6, 1, regs.regT2)
        context.load64(YarrJITBaseIndex(base: regs.regT1, index: regs.regT2, scale: YarrJITScale.timesEight, offset: 0), regs.regT2)
        context.urshift64(regs.regT0, regs.regT2)
        matched.append(context.branchTest64RegImm(YarrJITResultCondition.nonZero, regs.regT2, 1), &context)
        #elseif arch(x86_64)
        context.urshift32(regs.regT0, 6, regs.regT2)
        context.and32(1, regs.regT2)
        context.load64(YarrJITBaseIndex(base: regs.regT1, index: regs.regT2, scale: YarrJITScale.timesEight, offset: 0), regs.regT2)
        matched.append(context.branchTestBit64(YarrJITResultCondition.nonZero, regs.regT2, regs.regT0), &context)
        #endif
        let hasInput = jumpIfAvailableInput(&context, strideLength)
        context.link(hasInput, to: loopHead)
    }
}
