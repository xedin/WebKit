/*
 * Copyright (C) 2026 Apple Inc. All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. AND ITS CONTRIBUTORS ``AS IS''
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
 * THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#pragma once

#include <cstdint>

namespace JSC::Yarr {

// The cases of YarrJITContext.swift's yarrJITFrameStepsForTesting, which the death tests drive
// (YarrJITTestEntries.cpp, TestWebKitAPI's YarrJITDeathTest.*): 0 to 16 are the frame's rules, 17 to 31 the kept
// buffer sets' (the spare cases). Each case breaks one rule, and the `valid` argument makes it right. Free of macros so
// that the Swift side imports it (JSCSwiftBoundary.modulemap), and closed, so that a Swift `switch` over it is
// exhaustive.
enum class
[[clang::enum_extensibility(closed)]] YarrJITTrapStepCase : uint32_t {
    // The frame's rules (YarrJITContext.swift's preconditions).
    ThunkCallWithoutPrologue = 0, // a thunk call (tryReadUnicodeCharSlow) with no prologue
    ThunkCallEquivalentWithoutPrologue = 1, // a thunk call (areCanonicallyEquivalent) with no prologue
    EpilogueWithoutPrologue = 2,
    SecondPrologue = 3,
    PrologueAfterFirstInstruction = 4, // a prologue after the context's first instruction
    FramelessReturnAfterPrologue = 5,
    LabelAtPrologueAddress = 6,
    CageEntryWithoutCage = 7, // valid: the prologue
    CageReturnWithoutEntry = 8, // valid: the epilogue
    BorrowedPrologue = 9, // the C++ passes 9 to 11 only when !valid
    BorrowedEpilogue = 10,
    BorrowedFramelessReturn = 11,
    ThunkCallInSecondContext = 12, // after the first context's prologue
    DisassemblyPointsOutOfOrder = 13, // EndOfBacktrack before EndOfGenerate
    // Under the JIT cage (ARM64E with Options::useJITCage()), where the valid steps run.
    CageEntryAfterLabel = 14,
    CagePrologue = 15, // valid: the cage's entry
    CageFramelessReturn = 16, // valid: the cage's entry and return
    // The kept buffer sets (YarrJITContext.swift's yarrSpareStepsForTesting). The first nine trap when !valid.
    SpareOpHandlesJumpTaken = 17,
    SpareOpHandlesLabelRead = 18,
    SpareNestedContext = 19, // traps at beginContext, before the store
    SpareInlineOpHandlesJumpDropped = 20,
    SpareZeroLengthMatchDropped = 21,
    SpareAbortExecutionDropped = 22,
    SpareHitMatchLimitDropped = 23,
    SpareInlinedMatchedDropped = 24,
    SpareStringListMismatchDropped = 25,
    // From here the cases return (the death tests call them with valid and !valid alike).
    SpareCompileWhileLocked = 26,
    SpareSetOverCap = 27,
    SpareManyContexts = 28,
    SpareCompileExit = 29,
    SpareClassConstructorCount = 30,
    SpareClassConstructorBytes = 31,
};

} // namespace JSC::Yarr
