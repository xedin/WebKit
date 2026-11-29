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
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR
 * CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 * EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 * PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 * PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
 * OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#pragma once

#if ENABLE(YARR_JIT)

#include "YarrDisassembler.h"
#include "YarrJIT.h"
#include "YarrPattern.h"
#include <string>
#include <wtf/Vector.h>

namespace JSC::Yarr {

// The YarrJITInfo the YarrDisassembler reads, for a Swift compile: variant and dumpFor (each op's line and indent
// change) are Swift's (YarrJITContext.markDisassembly*), handed over by the assembler's markDisassembly, and opCount
// and dumpPatternString are the pattern's. Debug output only (Options::dumpDisassembly / dumpRegExpDisassembly); the
// entry owns it and the YarrDisassembler, and dumps after the link tasks, as compile does.
class YarrJITSwiftDisassembly final : public YarrJITInfo {
    WTF_MAKE_NONCOPYABLE(YarrJITSwiftDisassembly);
public:
    // YarrJITDisassemblyPoint (YarrJITContext.swift).
    enum class Point : uint8_t { StartOfCode, ForGenerate, ForBacktrack, EndOfGenerate, EndOfBacktrack, EndOfCode, Comment };

    YarrJITSwiftDisassembly(OptionSet<Flags> flags, StringView patternString)
        : m_flags(flags)
        , m_patternString(patternString)
    {
    }

    // What bounds the dump's reads stays here: StartOfCode once and first, nothing after EndOfCode, offsets that never
    // go down (`offset` is the label's, the assembler's code size), and the op index in range. The order of the points
    // between StartOfCode and EndOfCode is YarrJITContext.swift's (markDisassembly*): with these checks a wrong order
    // dumps the wrong ranges, never outside the code. `text` is the variant at StartOfCode, the op's dumpFor line at
    // ForGenerate and ForBacktrack, and empty otherwise; `indentDelta` is the op's dumpFor result. Each label is
    // `jit`'s at the point.
    void mark(Point point, uint32_t opIndex, const std::string& text, int8_t indentDelta, MacroAssembler& jit, uint32_t offset)
    {
        RELEASE_ASSERT(!m_endOfCodeMarked);
        RELEASE_ASSERT(offset >= m_lastOffset);
        m_lastOffset = offset;
        RELEASE_ASSERT(!m_disassembler == (point == Point::StartOfCode));
        switch (point) {
        case Point::StartOfCode:
            // The op list is built before the code (opCompileBody): its size arrives here, once, as opIndex, and the
            // YarrDisassembler sizes its label vectors from opCount().
            m_variant = text;
            m_ops.grow(opIndex);
            m_disassembler = makeUnique<YarrDisassembler>(this);
            m_disassembler->setStartOfCode(jit.label());
            return;
        case Point::Comment:
            // YarrJITSwiftAssembler::markDisassembly records a comment itself.
            break;
        case Point::ForGenerate:
        case Point::ForBacktrack:
            RELEASE_ASSERT(opIndex < m_ops.size());
            m_ops[opIndex] = { text, indentDelta };
            if (point == Point::ForGenerate)
                m_disassembler->setForGenerate(opIndex, jit.label());
            else
                m_disassembler->setForBacktrack(opIndex, jit.label());
            return;
        case Point::EndOfGenerate:
            m_disassembler->setEndOfGenerate(jit.label());
            return;
        case Point::EndOfBacktrack:
            m_disassembler->setEndOfBacktrack(jit.label());
            return;
        case Point::EndOfCode:
            m_disassembler->setEndOfCode(jit.label());
            m_endOfCodeMarked = true;
            return;
        }
        RELEASE_ASSERT_NOT_REACHED();
    }

    // Null unless EndOfCode was marked: the compile emitted nothing (a failure reason) or stopped (the code size
    // limit), and nothing is dumped.
    YarrDisassembler* disassembler() { return m_endOfCodeMarked ? m_disassembler.get() : nullptr; }

    const char* variant() final { return m_variant.c_str(); }

    unsigned opCount() final { return m_ops.size(); }

    void dumpPatternString(PrintStream& out) final
    {
        out.print("/", m_patternString, "/");
        for (auto [flag, letter] : { std::pair { Flags::Global, 'g' }, { Flags::IgnoreCase, 'i' }, { Flags::Multiline, 'm' }, { Flags::Unicode, 'u' }, { Flags::UnicodeSets, 'v' }, { Flags::Sticky, 'y' } }) {
            if (m_flags.contains(flag))
                out.print(letter);
        }
    }

    int dumpFor(PrintStream& out, unsigned opIndex) final
    {
        if (opIndex >= opCount())
            return 0;
        out.print(m_ops[opIndex].text.c_str());
        return m_ops[opIndex].indentDelta;
    }

private:
    OptionSet<Flags> m_flags;
    StringView m_patternString;
    std::string m_variant;
    // An op's dumpFor: its line and its indent change.
    struct OpLine {
        std::string text;
        int8_t indentDelta { 0 };
    };
    Vector<OpLine> m_ops;
    std::unique_ptr<YarrDisassembler> m_disassembler;
    uint32_t m_lastOffset { 0 };
    bool m_endOfCodeMarked { false };
};

} // namespace JSC::Yarr

#endif // ENABLE(YARR_JIT)
