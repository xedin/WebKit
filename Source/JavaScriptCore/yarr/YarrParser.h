/*
 * Copyright (C) 2009-2020 Apple Inc. All rights reserved.
 * Copyright (C) 2020 Alexey Shvayka <shvaikalesh@gmail.com>.
 * Copyright (C) 2025 Tetsuharu Ohzeki <tetsuharu.ohzeki@gmail.com>.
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

#include <JavaScriptCore/Yarr.h>
#include <JavaScriptCore/YarrInterpreterSwiftTypes.h>
#include <JavaScriptCore/YarrPattern.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/WTFString.h>

namespace JSC { namespace Yarr {

enum class CreateDisjunctionPurpose : uint8_t { NotForNextAlternative, ForNextAlternative };

enum class CharacterClassSetOp : uint8_t {
    Default,
    Union,
    Intersection,
    Subtraction
};

template <class T> concept YarrSyntaxCheckable = requires (T& checker, Vector<Vector<char32_t>>& disjunctionStrings, const String& subpatternName) {
    { checker.assertionBOL() } -> std::same_as<void>;
    { checker.assertionEOL() } -> std::same_as<void>;
    { checker.assertionBOI() } -> std::same_as<void>;
    { checker.assertionEOI(bool { }) } -> std::same_as<void>;
    { checker.assertionWordBoundary(bool { }) } -> std::same_as<void>;
    { checker.atomPatternCharacter(char32_t { }, bool { }) } -> std::same_as<void>;
    { checker.atomBuiltInCharacterClass(BuiltInCharacterClassID { }, bool { }) } -> std::same_as<void>;
    { checker.atomCharacterClassBegin(bool { }) } -> std::same_as<void>;
    { checker.atomCharacterClassBegin() } -> std::same_as<void>;
    { checker.atomCharacterClassAtom(char16_t { }) } -> std::same_as<void>;
    { checker.atomCharacterClassRange(char16_t { }, char16_t { }) } -> std::same_as<void>;
    { checker.atomPatternCharacter(char32_t { }, bool { }) } -> std::same_as<void>;
    { checker.atomCharacterClassBuiltIn(BuiltInCharacterClassID { }, bool { }) } -> std::same_as<void>;
    { checker.atomClassStringDisjunction(disjunctionStrings) } -> std::same_as<void>;
    { checker.atomCharacterClassSetOp(CharacterClassSetOp { }) } -> std::same_as<void>;
    { checker.atomCharacterClassPushNested(bool { }) } -> std::same_as<void>;
    { checker.atomCharacterClassPopNested(bool { }) } -> std::same_as<void>;
    { checker.atomCharacterClassEnd() } -> std::same_as<void>;
    { checker.atomParenthesesSubpatternBegin(bool { }) } -> std::same_as<void>;
    { checker.atomParenthesesSubpatternBegin(bool { }, std::optional<String> { }) } -> std::same_as<void>;
    { checker.atomParentheticalAssertionBegin(bool { }, MatchDirection { }) } -> std::same_as<void>;
    { checker.atomParentheticalModifierBegin(OptionSet<Flags> { }, OptionSet<Flags> { }) } -> std::same_as<void>;
    { checker.atomParenthesesEnd() } -> std::same_as<void>;
    { checker.atomBackReference(unsigned { }) } -> std::same_as<void>;
    { checker.atomNamedBackReference(subpatternName) } -> std::same_as<void>;
    { checker.atomNamedForwardReference(subpatternName) } -> std::same_as<void>;
    { checker.quantifyAtom(unsigned { }, unsigned { }, bool { }) } -> std::same_as<void>;
    { checker.disjunction(CreateDisjunctionPurpose { }) } -> std::same_as<void>;
    { checker.abortedDueToError() } -> std::same_as<bool>;
    { checker.abortErrorCode() } -> std::same_as<ErrorCode>;
    { checker.resetForReparsing() } -> std::same_as<void>;
};

/*
 * Yarr::parse():
 *
 * The parse method is passed a pattern to be parsed and a delegate upon which
 * callbacks will be made to record the parsed tokens forming the regex.
 * Yarr::parse() returns null on success, or a const C string providing an error
 * message where a parse error occurs.
 *
 * The Delegate must implement `YarrSyntaxCheckable` concept. Don't forget to
 * modify the concept if adding new methods.
 *
 * The regular expression is described by a sequence of assertion*() and atom*()
 * callbacks to the delegate, describing the terms in the regular expression.
 * Following an atom a quantifyAtom() call may occur to indicate that the previous
 * atom should be quantified.  In the case of atoms described across multiple
 * calls (parentheses and character classes) the call to quantifyAtom() will come
 * after the call to the atom*End() method, never after atom*Begin().
 *
 * Character classes may either be described by a single call to
 * atomBuiltInCharacterClass(), or by a sequence of atomCharacterClass*() calls.
 * In the latter case, ...Begin() will be called, followed by a sequence of
 * calls to ...Atom(), ...Range(), and ...BuiltIn(), followed by a call to ...End().
 *
 * Sequences of atoms and assertions are broken into alternatives via calls to
 * disjunction().  Assertions, atoms, and disjunctions emitted between calls to
 * atomParenthesesBegin() and atomParenthesesEnd() form the body of a subpattern.
 * atomParenthesesBegin() is passed a subpatternId.  In the case of a regular
 * capturing subpattern, this will be the subpatternId associated with these
 * parentheses, and will also by definition be the lowest subpatternId of these
 * parentheses and of any nested paretheses.  The atomParenthesesEnd() method
 * is passed the subpatternId of the last capturing subexpression nested within
 * these paretheses.  In the case of a capturing subpattern with no nested
 * capturing subpatterns, the same subpatternId will be passed to the begin and
 * end functions.  In the case of non-capturing subpatterns the subpatternId
 * passed to the begin method is also the first possible subpatternId that might
 * be nested within these paretheses.  If a set of non-capturing parentheses does
 * not contain any capturing subpatterns, then the subpatternId passed to begin
 * will be greater than the subpatternId passed to end.
 */

// The Swift parser's delegate calls for the pattern (YarrSyntaxChecker.swift's recorder): the calls' words, then its
// ErrorCode, as parse() below reads them. Defined in YarrSyntaxChecker.cpp, beside the other Swift parser entry.
JS_EXPORT_PRIVATE Vector<uint32_t> recordParseEvents(StringView pattern, CompileMode, unsigned backReferenceLimit, bool isNamedForwardReferenceAllowed, bool allowRegExpBufferBoundaries);

// The Swift parser's run over the pattern, replayed onto the delegate: the parser calls a recorder, and this makes the
// same calls in the same order. The whole pattern is parsed before the first call, so a delegate cannot stop the parse
// early: it pays for the full parse. A delegate that could abort would need its abort read after each call, so none
// is accepted.
template<YarrSyntaxCheckable Delegate>
ErrorCode parse(Delegate& delegate, const StringView pattern, CompileMode compileMode, unsigned backReferenceLimit = quantifyInfinite, bool isNamedForwardReferenceAllowed = true, bool allowRegExpBufferBoundaries = false)
{
    static_assert(!Delegate::abortedDueToError(), "the replay never stops early, so its delegate must never abort");
    auto words = recordParseEvents(pattern, compileMode, backReferenceLimit, isNamedForwardReferenceAllowed, allowRegExpBufferBoundaries);
    std::span<const uint32_t> events = words.span();
    auto next = [&] {
        RELEASE_ASSERT(!events.empty());
        uint32_t word = events.front();
        events = events.subspan(1);
        return word;
    };
    auto nextString = [&] {
        StringBuilder builder;
        for (uint32_t length = next(); length; --length)
            builder.append(static_cast<char16_t>(next()));
        return builder.toString();
    };
    RELEASE_ASSERT(!events.empty());
    auto error = errorCodeFromSwift(events.back());
    events = events.first(events.size() - 1);
    while (!events.empty()) {
        uint32_t word = next();
        uint32_t argument = word >> yarrParseEventArgumentShift;
        switch (static_cast<YarrParseEvent>(static_cast<uint8_t>(word))) {
        case YarrParseEvent::AssertionBOL: delegate.assertionBOL(); break;
        case YarrParseEvent::AssertionEOL: delegate.assertionEOL(); break;
        case YarrParseEvent::AssertionBOI: delegate.assertionBOI(); break;
        case YarrParseEvent::AssertionEOI: delegate.assertionEOI(!!argument); break;
        case YarrParseEvent::AssertionWordBoundary: delegate.assertionWordBoundary(!!argument); break;
        case YarrParseEvent::AtomPatternCharacter: delegate.atomPatternCharacter(static_cast<char32_t>(next()), !!argument); break;
        case YarrParseEvent::AtomBuiltInCharacterClass: delegate.atomBuiltInCharacterClass(static_cast<BuiltInCharacterClassID>(next()), !!argument); break;
        case YarrParseEvent::AtomCharacterClassBegin: delegate.atomCharacterClassBegin(!!argument); break;
        case YarrParseEvent::AtomCharacterClassAtom: delegate.atomCharacterClassAtom(static_cast<char32_t>(next())); break;
        case YarrParseEvent::AtomCharacterClassRange: {
            auto begin = static_cast<char32_t>(next());
            delegate.atomCharacterClassRange(begin, static_cast<char32_t>(next()));
            break;
        }
        case YarrParseEvent::AtomCharacterClassBuiltIn: delegate.atomCharacterClassBuiltIn(static_cast<BuiltInCharacterClassID>(next()), !!argument); break;
        case YarrParseEvent::AtomClassStringDisjunction: {
            uint32_t count = next();
            RELEASE_ASSERT(count <= events.size());
            Vector<Vector<char32_t>> strings(count, [&](size_t) {
                uint32_t length = next();
                RELEASE_ASSERT(length <= events.size());
                return Vector<char32_t>(length, [&](size_t) {
                    return static_cast<char32_t>(next());
                });
            });
            delegate.atomClassStringDisjunction(strings);
            break;
        }
        case YarrParseEvent::AtomCharacterClassSetOp: delegate.atomCharacterClassSetOp(static_cast<CharacterClassSetOp>(argument)); break;
        case YarrParseEvent::AtomCharacterClassPushNested: delegate.atomCharacterClassPushNested(!!argument); break;
        case YarrParseEvent::AtomCharacterClassPopNested: delegate.atomCharacterClassPopNested(!!argument); break;
        case YarrParseEvent::AtomCharacterClassEnd: delegate.atomCharacterClassEnd(); break;
        case YarrParseEvent::AtomParenthesesSubpatternBegin:
            if (argument & 2)
                delegate.atomParenthesesSubpatternBegin(argument & 1, std::optional<String> { nextString() });
            else
                delegate.atomParenthesesSubpatternBegin(argument & 1);
            break;
        case YarrParseEvent::AtomParentheticalAssertionBegin: delegate.atomParentheticalAssertionBegin(argument & 1, static_cast<MatchDirection>(argument >> 1)); break;
        case YarrParseEvent::AtomParentheticalModifierBegin: {
            auto set = OptionSet<Flags>::fromRaw(next());
            delegate.atomParentheticalModifierBegin(set, OptionSet<Flags>::fromRaw(next()));
            break;
        }
        case YarrParseEvent::AtomParenthesesEnd: delegate.atomParenthesesEnd(); break;
        case YarrParseEvent::AtomBackReference: delegate.atomBackReference(next()); break;
        case YarrParseEvent::AtomNamedBackReference: delegate.atomNamedBackReference(nextString()); break;
        case YarrParseEvent::AtomNamedForwardReference: delegate.atomNamedForwardReference(nextString()); break;
        case YarrParseEvent::QuantifyAtom: {
            unsigned min = next();
            delegate.quantifyAtom(min, next(), !!argument);
            break;
        }
        case YarrParseEvent::Disjunction: delegate.disjunction(static_cast<CreateDisjunctionPurpose>(argument)); break;
        case YarrParseEvent::ResetForReparsing: delegate.resetForReparsing(); break;
        default: RELEASE_ASSERT_NOT_REACHED();
        }
    }
    return error;
}

} } // namespace JSC::Yarr
