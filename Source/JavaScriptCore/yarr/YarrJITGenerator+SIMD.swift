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

// The generator's SIMD search loops: the multi-pattern search and the bit-in-table search.

#if arch(arm64) || arch(x86_64)

// MARK: - Results

struct YarrSIMDSearchResult: ~Escapable {
    private let simdLoopHead: YarrJITLabel
    let backtrackTarget: YarrJITLabel // Scalar loop for efficient retry after verification failure

    @_lifetime(copy simdLoopHead, copy backtrackTarget)
    init(simdLoopHead: YarrJITLabel, backtrackTarget: YarrJITLabel) {
        self.simdLoopHead = simdLoopHead
        self.backtrackTarget = backtrackTarget
    }
}

// MARK: - The search loops

extension YarrJITGenerator {
    // regs.vectorTemp0 and regs.vectorInput0 are InvalidFPRReg only in YarrJITRegisters, the register set of the
    // inlined test (jitCompileInlinedTest).
    private var hasVectorRegisters: Bool { executionMode != .inlineTest }

    // A v128_t with each of its four 32-bit lanes `value`, as its two 64-bit halves.
    private static func splat32(_ value: UInt32) -> UInt64 { UInt64(value) | UInt64(value) << 32 }

    @_lifetime(copy context)
    mutating func generateMultiPatternSIMDSearch(
        _ context: inout YarrJITContext,
        info: YarrMaskedAlternativeInfo,
        checkedOffset: UInt32,
        matched: inout YarrJITJumpList
    ) -> YarrSIMDSearchResult? {
        // Only for Latin1 (8-bit characters)
        if charSize16 {
            return nil
        }

        // Call can clobber SIMD registers. We avoid this case. Practically speaking,
        // this happens when the characters are not 8-bit. So this is covered by the previous `charSize16` check.
        // But doing this check explicitly for safety.
        if mayCall {
            return nil
        }

        // Only use SIMD if we have valid SIMD registers
        // Need the new input/scratch registers
        if !hasVectorRegisters {
            return nil
        }

        if checkedOffset > 0x7fff_ffff {
            return nil
        }

        #if arch(x86_64)
        if !context.supportsAVX() {
            return nil
        }
        #endif

        let baseOffset = -Int32(checkedOffset)
        let minCharsNeeded: Int32 = 16 + 3 // Need 19 chars from current position
        let (totalOffset, overflowed) = minCharsNeeded.addingReportingOverflow(baseOffset)
        if overflowed {
            return nil
        }

        jitComment(&context, "Multi-pattern SIMD search (\(info.numAlternatives) alternatives)")

        // ==================== SETUP PATTERN CONSTANTS (OUTSIDE LOOP) ====================
        // These are set once and NEVER modified inside the loop.
        // - Skip vectorTemp0/vectorTemp1 (not needed, go straight to pattern checks)
        // - vectorTemp0 = maskedChars1, vectorTemp1 = mask1 (for pattern 1)

        // vectorTemp0 = chars1 (masked)
        let maskedChars1 = info.alternatives[0].chars & info.alternatives[0].mask
        context.move128ToVector(Self.splat32(maskedChars1), Self.splat32(maskedChars1), Regs.vectorTemp0)

        // vectorTemp1 = mask1
        let mask1 = info.alternatives[0].mask
        context.move128ToVector(Self.splat32(mask1), Self.splat32(mask1), Regs.vectorTemp1)

        // vectorTemp2 = chars2 (masked)
        let maskedChars2 = info.alternatives[1].chars & info.alternatives[1].mask
        if maskedChars1 == maskedChars2 {
            context.moveVector(Regs.vectorTemp0, Regs.vectorTemp2)
        } else {
            context.move128ToVector(Self.splat32(maskedChars2), Self.splat32(maskedChars2), Regs.vectorTemp2)
        }

        // vectorTemp3 = mask2
        let mask2 = info.alternatives[1].mask
        if mask1 == mask2 {
            context.moveVector(Regs.vectorTemp1, Regs.vectorTemp3)
        } else {
            context.move128ToVector(Self.splat32(mask2), Self.splat32(mask2), Regs.vectorTemp3)
        }

        #if arch(arm64)
        // vectorTemp4 = TBL extraction mask (extracts byte 0 of each 32-bit word from 2-register table)
        // Indices: 0, 4, 8, 12, 16, 20, 24, 28 = 0x1c1814100c080400 (little-endian)
        let tblMask: UInt64 = 0x1c18_1410_0c08_0400
        context.move64ToDouble(Int64(bitPattern: tblMask), Regs.vectorTemp4)
        #endif

        // ==================== SIMD LOOP ====================
        // Bounds check at bottom, single compare instruction.
        // Pre-compute the maximum index for SIMD processing: length - (16 + 3 + baseOffset)
        // This allows a single compare instead of add+compare.
        var scalarLoop = context.jumpList()

        // Backtrack entry point - re-computes threshold since scalar loop clobbers regT1
        // When verification fails and backtracks, we need to re-compute the SIMD threshold
        // because the scalar loop at <268>+ uses regT1 as a scratch register.
        let backtrackEntry = context.label()

        // Check for underflow: if length < totalOffset, skip SIMD entirely
        // This prevents the threshold calculation from wrapping to a huge value
        scalarLoop.append(context.branchSub32(YarrJITResultCondition.signed, regs.length, totalOffset, regs.regT1), &context)

        // Initial bounds check before entering loop - need index <= length - totalOffset (upper bound)
        scalarLoop.append(context.branch32(Cond.above, regs.index, regs.regT1), &context)

        // Also need index >= -baseOffset (lower bound) when baseOffset is negative
        // This prevents reading before the start of the string
        if baseOffset < 0 {
            scalarLoop.append(context.branch32(Cond.below, regs.index, -baseOffset), &context)
        }

        let simdLoopHead = context.label()

        // Calculate base load address: input + index
        // We incorporate baseOffset into the load addresses below to save an instruction.
        context.add64(regs.input, regs.index, regs.regT0)

        // Load 16 bytes at 4 offsets into vectorInput0-3 (these are reloaded each iteration)
        // baseOffset is incorporated into the immediate offset to avoid an extra add instruction.
        context.loadVector(regs.regT0, baseOffset + 0, Regs.vectorInput0)
        context.loadVector(regs.regT0, baseOffset + 1, Regs.vectorInput1)
        context.loadVector(regs.regT0, baseOffset + 2, Regs.vectorInput2)
        context.loadVector(regs.regT0, baseOffset + 3, Regs.vectorInput3)

        // ==================== CHECK PATTERN 1 ====================
        // Input data still in vectorInput0-3, pattern constants still in vectorTemp0-1

        maskAndCompareJump(&context, &scalarLoop, mask1, Regs.vectorTemp0, Regs.vectorTemp1)

        // ==================== CHECK PATTERN 2 ====================
        // Input data still in vectorInput0-3, pattern constants still in vectorTemp2-3

        maskAndCompareJump(&context, &scalarLoop, mask2, Regs.vectorTemp2, Regs.vectorTemp3)

        // Neither pattern matched at any of the 16 positions checked.
        // The SIMD loop checked 16 distinct starting positions (P through P+15),
        // so we can safely advance by 16.
        // Bounds check at bottom of loop.
        context.add32(16, regs.index)
        let continueSIMD = context.branch32(Cond.belowOrEqual, regs.index, regs.regT1)
        context.link(continueSIMD, to: simdLoopHead)
        // Fall through to scalar path when bounds check fails

        // ==================== SCALAR PRE-FILTER LOOP ====================
        // This handles the tail positions that can't be processed by SIMD.

        context.link(scalarLoop)
        let scalarLoopHead = context.label()
        var failed = context.jumpList()

        // Bounds: index <= length keeps the body in range, and also covers
        // the 4-byte load below since maskedAlternativeInfo(_:_:) guarantees
        // checkedOffset >= 4. baseOffset (= -checkedOffset) is therefore < 0.
        assert(baseOffset < 0)
        failed.append(context.branch32(Cond.above, regs.index, regs.length), &context)
        failed.append(context.branch32(Cond.below, regs.index, -baseOffset), &context)

        // Calculate load address: input + index
        // We incorporate baseOffset into the load address below to save an instruction.
        context.add64(regs.input, regs.index, regs.regT0)

        // Load 4 bytes at current position (baseOffset incorporated into offset)
        context.load32(regs.regT0, baseOffset, regs.regT1)

        // Pattern 1: (word & mask1) == maskedChars1
        if mask1 == 0xffff_ffff {
            matched.append(context.branch32(Cond.equal, regs.regT1, Int32(bitPattern: maskedChars1)), &context)
        } else {
            context.and32(Int32(bitPattern: mask1), regs.regT1, regs.regT0)
            matched.append(context.branch32(Cond.equal, regs.regT0, Int32(bitPattern: maskedChars1)), &context)
        }

        // Pattern 2: (word & mask2) == maskedChars2
        if mask2 == 0xffff_ffff {
            matched.append(context.branch32(Cond.equal, regs.regT1, Int32(bitPattern: maskedChars2)), &context)
        } else {
            context.and32(Int32(bitPattern: mask2), regs.regT1, regs.regT0)
            matched.append(context.branch32(Cond.equal, regs.regT0, Int32(bitPattern: maskedChars2)), &context)
        }

        // Neither pattern matched - advance by 1 and continue
        context.add32(1, regs.index)
        jump(&context, to: scalarLoopHead)

        // Scalar loop exhausted. Caller routes this to op.jumps.
        context.link(failed)

        // Return both labels:
        // - simdLoopHead: for initial entry (after constant setup)
        // - backtrackEntry: for backtracking (re-computes threshold since scalar loop clobbers regT1)
        // We return backtrackEntry instead of simdLoopHead to ensure bounds checking is correct
        // after the scalar loop modifies regT1.
        return YarrSIMDSearchResult(simdLoopHead: simdLoopHead, backtrackTarget: backtrackEntry)
    }

    // generateMultiPatternSIMDSearch's maskAndCompareJump: one alternative's (input & mask) == chars test over the four
    // loaded vectors, jumping to `scalarLoop` when any lane matches.
    private func maskAndCompareJump(
        _ context: inout YarrJITContext,
        _ scalarLoop: inout YarrJITJumpList,
        _ mask: UInt32,
        _ charsFPR: YarrJITFPR,
        _ maskFPR: YarrJITFPR
    ) {
        // ALL ANDs first
        var s0 = Regs.vectorInput0
        var s1 = Regs.vectorInput1
        var s2 = Regs.vectorInput2
        var s3 = Regs.vectorInput3

        if mask != 0xffff_ffff {
            s0 = Regs.vectorScratch0
            s1 = Regs.vectorScratch1
            s2 = Regs.vectorScratch2
            s3 = Regs.vectorScratch3
            context.vectorAnd(YarrJITSIMDLane.v128, YarrJITSIMDSignMode.none, Regs.vectorInput0, maskFPR, s0)
            context.vectorAnd(YarrJITSIMDLane.v128, YarrJITSIMDSignMode.none, Regs.vectorInput1, maskFPR, s1)
            context.vectorAnd(YarrJITSIMDLane.v128, YarrJITSIMDSignMode.none, Regs.vectorInput2, maskFPR, s2)
            context.vectorAnd(YarrJITSIMDLane.v128, YarrJITSIMDSignMode.none, Regs.vectorInput3, maskFPR, s3)
        }

        // ALL CMEQs next
        context.compareIntegerVector(
            Cond.equal,
            YarrJITSIMDLane.i32x4,
            YarrJITSIMDSignMode.none,
            s0,
            charsFPR,
            Regs.vectorScratch0
        )
        context.compareIntegerVector(
            Cond.equal,
            YarrJITSIMDLane.i32x4,
            YarrJITSIMDSignMode.none,
            s1,
            charsFPR,
            Regs.vectorScratch1
        )
        context.compareIntegerVector(
            Cond.equal,
            YarrJITSIMDLane.i32x4,
            YarrJITSIMDSignMode.none,
            s2,
            charsFPR,
            Regs.vectorScratch2
        )
        context.compareIntegerVector(
            Cond.equal,
            YarrJITSIMDLane.i32x4,
            YarrJITSIMDSignMode.none,
            s3,
            charsFPR,
            Regs.vectorScratch3
        )

        // ORRs at the end
        context.vectorOr(
            YarrJITSIMDLane.v128,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch0,
            Regs.vectorScratch1,
            Regs.vectorScratch0
        )
        context.vectorOr(
            YarrJITSIMDLane.v128,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch2,
            Regs.vectorScratch3,
            Regs.vectorScratch1
        )

        #if arch(arm64)
        // TBL2: extract byte 0 of each 32-bit word from {scratch0, scratch1}
        context.vectorSwizzle2(Regs.vectorScratch0, Regs.vectorScratch1, Regs.vectorTemp4, Regs.vectorScratch2)
        context.moveDoubleTo64(Regs.vectorScratch2, regs.regT0)

        // Check if pattern matched anywhere - if so, fall through to scalar loop to find exact position
        // SIMD only tells us there's a match SOMEWHERE in the 16-char window, not WHERE
        scalarLoop.append(context.branchTest64(YarrJITResultCondition.nonZero, regs.regT0), &context)
        #else
        context.vectorOr(
            YarrJITSIMDLane.v128,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch0,
            Regs.vectorScratch1,
            Regs.vectorScratch0
        )
        scalarLoop.append(context.branchTest128(YarrJITResultCondition.nonZero, Regs.vectorScratch0), &context)
        #endif
    }

    // The 16-byte nibble table of `map`, as a v128_t's two 64-bit halves.
    private static func nibbleTable(_ map: YarrBoyerMooreMap) -> (low: UInt64, high: UInt64) {
        var low: UInt64 = 0
        var high: UInt64 = 0
        for i in 0..<YarrBoyerMooreMap.mapSize where map.get(i) {
            let lowNibble = i & 0x0f
            let highNibble = (i >> 4) & 0x07
            let bit = UInt64(1 << highNibble) << UInt64((lowNibble & 7) * 8)
            if lowNibble < 8 {
                low |= bit
            } else {
                high |= bit
            }
        }
        return (low, high)
    }

    // Generate SIMD-accelerated skip search for Boyer-Moore bitmap using nibble table lookup.
    //
    // The algorithm compresses the 128-entry bitmap into a 16-byte nibble table where:
    //   - Index = low nibble of character (bits 0-3)
    //   - Value = bitmask of valid high nibbles (bits 4-6)
    //
    // For 16 input characters simultaneously:
    //   1. Extract low nibbles -> TBL lookup gets row from nibble_table
    //   2. Extract high nibbles -> TBL lookup builds bitmask
    //   3. CMTST tests if (row & mask) is non-zero for each position
    //   4. If any lane matches, fall through to scalar loop to find exact position
    //   5. Otherwise advance by 16 and continue
    //
    // Register allocation (ARM64):
    //   Pattern constants (set once, never modified):
    //   - vectorTemp0 = nibble_table[16] (character membership lookup)
    //   - vectorTemp1 = 0x0F repeated (low nibble mask)
    //   - vectorTemp2 = hi-nibble lookup table (0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0,0,0,0,0,0,0,0)
    //
    //   Input/scratch (reloaded/clobbered each iteration):
    //   - vectorInput0 = 16 input characters
    //   - vectorScratch0-3 = computation scratch
    @_lifetime(copy context)
    mutating func generateBitInTableSIMDSearch(
        _ context: inout YarrJITContext,
        map: YarrBoyerMooreMap,
        fastCandidates: YarrBoyerMooreFastCandidates,
        strideLength: UInt32,
        endIndex: UInt32,
        checkedOffset: UInt32,
        matched: inout YarrJITJumpList
    ) -> YarrSIMDSearchResult? {
        // Only for Latin1 (8-bit characters)
        if charSize16 {
            return nil
        }

        // Only uses SIMD when advance_by == 1. For larger strides,
        // the scalar Boyer-Moore version can skip multiple characters per iteration,
        // which performs better than SIMD checking every character.
        if strideLength != 1 {
            return nil
        }

        // Call can clobber SIMD registers
        if mayCall {
            return nil
        }

        // Need valid SIMD registers
        if !hasVectorRegisters {
            return nil
        }

        if checkedOffset > 0x7fff_ffff {
            return nil
        }

        // baseOffset determines where SIMD reads relative to index. Scalar loop reads at: index - (checkedOffset -
        // endIndex + 1) So SIMD should read at the same position: baseOffset = -(checkedOffset - endIndex + 1) =
        // -checkedOffset + endIndex - 1
        let (partialBaseOffset, partialOverflowed) = (-Int32(checkedOffset)).addingReportingOverflow(Int32(truncatingIfNeeded: endIndex))
        let (baseOffset, baseOverflowed) = partialBaseOffset.subtractingReportingOverflow(1)
        if partialOverflowed || baseOverflowed {
            return nil
        }

        // Need at least 16 characters from the current position to use SIMD
        let minCharsNeeded: Int32 = 16
        let (totalOffset, totalOverflowed) = minCharsNeeded.addingReportingOverflow(baseOffset)
        if totalOverflowed {
            return nil
        }

        #if arch(x86_64)
        if !context.supportsAVX() {
            return nil
        }
        #endif

        jitComment(&context, "BitInTable SIMD search")

        // ==================== SETUP CONSTANTS (OUTSIDE LOOP) ====================
        //
        // This code leverages our BoyerMoore Bitmap (128 entries) for SIMD search.
        // We spread this bitmap into SIMD register (128bits), and use this with SIMD register to
        // parallelize the matching.
        //
        // For each character c in 0-127:
        //   - Low nibble (c & 0x0F) selects which of 16 table entries to use
        //   - High nibble ((c >> 4) & 0x07) selects which bit within that entry
        // This allows checking membership via:
        //   nibble_table[low_nibble] & (1 << high_nibble)
        // SIMD can test 16 characters simultaneously using TBL/PSHUFB + CMTST/PAND+PCMPEQB.

        // vectorTemp0 = nibble_table (16 bytes, for TBL/PSHUFB lookup)
        let nibbleTableFPR = Regs.vectorTemp0
        let table = Self.nibbleTable(map)
        context.move128ToVector(table.low, table.high, nibbleTableFPR)

        // vectorTemp1 = 0x0F repeated (low nibble mask)
        let lowNibbleMaskFPR = Regs.vectorTemp1
        let lowNibbleMask: UInt64 = 0x0f0f_0f0f_0f0f_0f0f
        context.move128ToVector(lowNibbleMask, lowNibbleMask, lowNibbleMaskFPR)

        // vectorTemp2 = hi-nibble lookup (1 << (hi_nibble & 7) for each position 0-15)
        // Used to convert high nibble (0-7) into a bitmask (0x01, 0x02, 0x04, ..., 0x80)
        // The pattern is repeated twice so that positions 8-15 map to the same values as 0-7.
        // This implicitly performs & 0x7 on the high nibble, which is needed because
        // characters > 127 can have high nibbles in the range 8-15.
        let highNibbleLookupFPR = Regs.vectorTemp2
        let hiNibbleLookup: UInt64 = 0x8040_2010_0804_0201
        context.move128ToVector(hiNibbleLookup, hiNibbleLookup, highNibbleLookupFPR)

        // ==================== SIMD LOOP ====================
        var scalarLoop = context.jumpList()

        // Backtrack entry point - re-computes threshold since scalar loop clobbers regT1
        // When verification fails and backtracks, we need to re-compute the SIMD threshold
        let backtrackEntry = context.label()

        // Pre-compute max index for SIMD: length - totalOffset
        // This prevents underflow when length < totalOffset
        scalarLoop.append(context.branchSub32(YarrJITResultCondition.signed, regs.length, totalOffset, regs.regT1), &context)

        // Bounds check: index <= length - totalOffset
        scalarLoop.append(context.branch32(Cond.above, regs.index, regs.regT1), &context)

        // Lower bound check when baseOffset is negative
        if baseOffset < 0 {
            scalarLoop.append(context.branch32(Cond.below, regs.index, -baseOffset), &context)
        }

        let simdLoopHead = context.label()

        // Load 16 input bytes
        context.loadVector(
            YarrJITBaseIndex(base: regs.input, index: regs.index, scale: YarrJITScale.timesOne, offset: baseOffset),
            Regs.vectorInput0
        )

        // Step 1: Extract low nibbles (input & 0x0F) -> vectorScratch0
        context.vectorAnd(YarrJITSIMDLane.v128, YarrJITSIMDSignMode.none, Regs.vectorInput0, lowNibbleMaskFPR, Regs.vectorScratch0)

        // Step 2: Extract high nibbles ((input >> 4) & 0x0F) -> vectorScratch1
        #if arch(arm64)
        // Use byte-wise shift (USHR)
        context.vectorUshrInt8(Regs.vectorInput0, 4, Regs.vectorScratch1)
        #else
        // Use word-wise shift (VPSRLW). This shifts 16-bit lanes, but since we
        // immediately AND with 0x0F, the cross-byte contamination is masked out.
        context.vectorUshr8(YarrJITSIMDLane.i16x8, YarrJITSIMDSignMode.unsigned, Regs.vectorInput0, 4, Regs.vectorScratch1)
        #endif
        context.vectorAnd(
            YarrJITSIMDLane.v128,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch1,
            lowNibbleMaskFPR,
            Regs.vectorScratch1
        )

        // Step 3: TBL/PSHUFB lookup row = nibble_table[lo] -> vectorScratch2
        context.vectorSwizzle(nibbleTableFPR, Regs.vectorScratch0, Regs.vectorScratch2)

        // Step 4: TBL/PSHUFB lookup mask = hi_lookup[hi] -> vectorScratch3
        context.vectorSwizzle(highNibbleLookupFPR, Regs.vectorScratch1, Regs.vectorScratch3)

        // Step 5: Test if character is in bitmap for each lane
        #if arch(arm64)
        // CMTST - test if (row & mask) != 0 for each lane -> vectorScratch0
        context.vectorTest(
            YarrJITSIMDLane.i8x16,
            YarrJITSIMDSignMode.unsigned,
            Regs.vectorScratch2,
            Regs.vectorScratch3,
            Regs.vectorScratch0
        )

        // Step 6: Narrow the 128-bit result to 64 bits using SHRN
        // SHRN treats the input as 8 16-bit elements and narrows to 8 8-bit elements.
        // With shift=4, it takes (element >> 4) & 0xFF, placing results in low 64 bits.
        // For each byte: 0xFF -> high nibble is 0xF, 0x00 -> high nibble is 0x0.
        // This gives us a 64-bit value where each nibble (4 bits) indicates a match.
        context.vectorShrnInt8(Regs.vectorScratch0, 4, Regs.vectorScratch0)

        // Extract the 64-bit result
        context.moveDoubleTo64(Regs.vectorScratch0, regs.regT0)

        // Check if any match found
        let matchInVector = context.branchTest64(YarrJITResultCondition.nonZero, regs.regT0)
        #else
        // Compute (row & mask) and compare with mask to test if (row & mask) == mask
        // This is equivalent to testing (row & mask) != 0 because mask has exactly one bit set.
        context.vectorAnd(
            YarrJITSIMDLane.v128,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch2,
            Regs.vectorScratch3,
            Regs.vectorScratch0
        )
        context.compareIntegerVector(
            Cond.equal,
            YarrJITSIMDLane.i8x16,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch0,
            Regs.vectorScratch3,
            Regs.vectorScratch0
        )

        // PMOVMSKB extracts the high bit of each byte into a 16-bit mask directly
        context.vectorBitmask(
            YarrJITSIMDLane.i8x16,
            YarrJITSIMDSignMode.none,
            Regs.vectorScratch0,
            regs.regT0,
            Regs.vectorScratch1
        )

        // Check if any match found
        let matchInVector = context.branchTest32(YarrJITResultCondition.nonZero, regs.regT0)
        #endif

        // ==================== NO MATCH - ADVANCE ====================

        // No match - advance by 16 and continue
        context.add32(16, regs.index)
        let continueSIMD = context.branch32(Cond.belowOrEqual, regs.index, regs.regT1)
        context.link(continueSIMD, to: simdLoopHead)
        // Jump to scalar loop when bounds check fails
        scalarLoop.append(context.jump(), &context)

        // ==================== MATCH FOUND IN VECTOR ====================

        context.link(matchInVector)

        #if arch(arm64)
        // Find exact position using RBIT + CLZ
        // RBIT reverses bits so first match becomes highest bit
        // CLZ counts leading zeros to find position
        context.reverseBits64(regs.regT0, regs.regT0)
        context.countLeadingZeros64(regs.regT0, regs.regT0)

        // Character index = bit position / 4 (since SHRN compressed by 4)
        context.urshift64(2, regs.regT0)
        #else
        // BSF/TZCNT directly gives the byte index (no division needed since PMOVMSKB gives one bit per byte)
        context.countTrailingZeros32(regs.regT0, regs.regT0)
        #endif

        // Add to current index
        context.add32(regs.regT0, regs.index)

        // When baseOffset >= 0, totalOffset = 16 + baseOffset >= 16, and the SIMD loop bound
        // (index <= length - totalOffset) guarantees index + p <= length - 1 - baseOffset <= length - 1.
        // But when baseOffset < 0, the SIMD load starts at index + baseOffset (before index),
        // so the loop bound allows index up to length - 16 - baseOffset = length - 16 + |baseOffset|.
        // Adding the match offset p (0-15) gives index up to length - 1 + |baseOffset|, which
        // exceeds length.
        //
        // Example: /<([^>]+?)>[\s\S]*?<\/\1>/g
        //   checkedOffset=6, endIndex=1 baseOffset = -6, totalOffset = 10
        //   SIMD loop bound: index <= length - 10 (= 185 when length = 195)
        //   At index=183, SIMD loads input[177..192] and finds '<' at vector offset 14
        //   index becomes 183 + 14 = 197, but length = 195 => out of bounds
        //
        // Falling to the scalar loop is correct here: CTZ/CLZ finds the first (lowest
        // offset) bitmap match in the vector, so all earlier positions in this window
        // did not match the bitmap and cannot be candidates. The scalar loop's own
        // bounds check (index > length) will immediately fail, producing "no match."
        if baseOffset < 0 {
            scalarLoop.append(context.branch32(Cond.above, regs.index, regs.length), &context)
        }

        // Jump to matched! (index now points to the matching character)
        matched.append(context.jump(), &context)

        // ==================== SCALAR LOOP ====================
        // Handles tail positions after SIMD exhausts.
        context.link(scalarLoop)

        jitComment(&context, "BitInTable scalar loop")

        // Initial bounds check before first iteration - SIMD may have left index beyond bounds
        let scalarFailed = context.branch32(Cond.above, regs.index, regs.length)

        // Use the shared scalar loop implementation
        assert(strideLength == 1)
        generateBoyerMooreScalarLoop(
            &context,
            map: map,
            fastCandidates: fastCandidates,
            strideLength: 1,
            endIndex: endIndex,
            checkedOffset: checkedOffset,
            matched: &matched
        )

        // Fall through when out of bounds - no more characters to check
        context.link(scalarFailed)

        return YarrSIMDSearchResult(simdLoopHead: simdLoopHead, backtrackTarget: backtrackEntry)
    }
}

#endif // arch(arm64) || arch(x86_64)
