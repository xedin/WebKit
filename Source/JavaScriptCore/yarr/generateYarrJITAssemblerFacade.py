#!/usr/bin/env python3
#
# Copyright (C) 2026 Apple Inc. All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions
# are met:
# 1. Redistributions of source code must retain the above copyright
#    notice, this list of conditions and the following disclaimer.
# 2. Redistributions in binary form must reproduce the above copyright
#    notice, this list of conditions and the following disclaimer in the
#    documentation and/or other materials provided with the distribution.
#
# THIS SOFTWARE IS PROVIDED BY APPLE INC. AND ITS CONTRIBUTORS ``AS IS''
# AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
# THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
# BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
# CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
# THE POSSIBILITY OF SUCH DAMAGE.

# Generates the Swift Yarr JIT's assembler forwarders from YarrJITAssemblerOperations.in:
#   YarrJITAssemblerOperations.h    the members' declarations, included inside YarrJITSwiftAssembler's class body;
#   YarrJITAssemblerOperations.cpp  their definitions over CCallHelpers, included by YarrJITSwiftAssembler.cpp;
#   YarrJITContextOperations.swift  the compile context's members over them (YarrJITContext.swift);
#   YarrJITAssemblerPrivateOperations.h  the private rows' declarations, included after `private:` in
#                                   YarrJITSwiftAssembler.h (their definitions go in YarrJITAssemblerOperations.cpp).
# Forwarders only: no check, no branch. A member producing a Jump or a DataLabelPtr returns it fresh, with the
# context's generation (YarrJITSwiftAssembler.h); the compile context adopts it into a handle, checked.
# A private row may also take the kinds of PRIVATE_ARGUMENTS, a closed list: each names a table or
# a thunk, which one hand-written resolver of YarrJITSwiftAssemblerState (YarrJITSwiftAssemblerInlines.h) turns into
# its address, with that resolver's RELEASE_ASSERTs. No kind turns a Swift integer into an address or a bound. Private
# rows are reachable only from YarrJITContext.swift (SWIFT_PRIVATE_FILEID), whose fileprivate wrappers are written by
# hand.

import sys

ARGUMENTS = {
    # kind: (C++ parameters, C++ expression)
    'reg': (['YarrJITGPROperand {n}'], 'yarrJITRegister({n})'),
    'fpreg': (['YarrJITFPROperand {n}'], 'yarrJITFPRegister({n})'),
    'imm32': (['int32_t {n}'], 'MacroAssembler::TrustedImm32({n})'),
    'immPtr': (['uintptr_t {n}'], 'MacroAssembler::TrustedImmPtr(std::bit_cast<void*>({n}))'),
    'address': (['YarrJITGPROperand {n}Base', 'int32_t {n}Offset'], 'MacroAssembler::Address(yarrJITRegister({n}Base), {n}Offset)'),
    'baseIndex': (['YarrJITGPROperand {n}Base', 'YarrJITGPROperand {n}Index', 'YarrJITScaleOperand {n}Scale', 'int32_t {n}Offset'],
                  'MacroAssembler::BaseIndex(yarrJITRegister({n}Base), yarrJITRegister({n}Index), yarrJITScale({n}Scale), {n}Offset)'),
    'relCond': (['YarrJITRelationalConditionOperand {n}'], 'yarrJITRelationalCondition({n})'),
    'resCond': (['YarrJITResultConditionOperand {n}'], 'yarrJITResultCondition({n})'),
    'blindedImm32': (['int32_t {n}'], 'MacroAssembler::Imm32({n})'),
    'imm64': (['int64_t {n}'], 'MacroAssembler::TrustedImm64({n})'),
    'postIndexAddress': (['YarrJITGPROperand {n}Base', 'int32_t {n}Index'], 'MacroAssembler::PostIndexAddress(yarrJITRegister({n}Base), {n}Index)'),
    'simd': (['YarrJITSIMDLaneOperand {n}Lane', 'YarrJITSIMDSignModeOperand {n}Sign'], 'yarrJITSIMDInfo({n}Lane, {n}Sign)'),
    'v128': (['uint64_t {n}Low', 'uint64_t {n}High'], 'v128_t::fromU64x2({n}Low, {n}High)'),
    'lane8': (['uint8_t {n}'], '{n}'),
    # farJump's tag: always YarrBacktrackPtrTag in the generator, so no parameter.
    'backtrackTag': ([], 'YarrBacktrackPtrTag'),
}

# The private rows' kinds: (C++ parameters, C++ expression). Each expression calls one
# resolver (YarrJITSwiftAssemblerInlines.h), never computes an address; the kinds and the resolvers are reviewed as unsafe code.
PRIVATE_ARGUMENTS = {
    # ExtendedAddress(index, the BMP table of shared class sharedCharacterClass): yarrSharedCharacterClassTable.
    'sharedClassTableEntry': (['uint32_t {n}SharedCharacterClass', 'YarrJITGPROperand {n}Index'],
                              'MacroAssembler::ExtendedAddress(yarrJITRegister({n}Index), YarrJITSwiftAssemblerState::resolveSharedCharacterClassTable({n}SharedCharacterClass))'),
    # ExtendedAddress(index, &latin1CanonicalizationTable).
    'latin1CanonicalizationEntry': (['YarrJITGPROperand {n}Index'],
                                    'MacroAssembler::ExtendedAddress(yarrJITRegister({n}Index), YarrJITSwiftAssemblerState::resolveLatin1CanonicalizationTable())'),
    # ExtendedAddress(index, a table this compile added), by its id: resolveTableEntry, kind and range RELEASE_ASSERTed.
    'latin1TableEntry': (['YarrJITTableID {n}Table', 'YarrJITGPROperand {n}Index'],
                         'MacroAssembler::ExtendedAddress(yarrJITRegister({n}Index), state(*this).resolveTableEntry({n}Table, YarrJITSwiftAssemblerState::TableAddressKind::Latin1Table))'),
    'bitTableWordIndexEntry': (['YarrJITTableID {n}Table', 'YarrJITGPROperand {n}Index'],
                               'MacroAssembler::ExtendedAddress(yarrJITRegister({n}Index), state(*this).resolveTableEntry({n}Table, YarrJITSwiftAssemblerState::TableAddressKind::CharacterClassBitTableWordIndices))'),
    'bitTableWordEntry': (['YarrJITTableID {n}Table', 'YarrJITGPROperand {n}Index'],
                          'MacroAssembler::ExtendedAddress(yarrJITRegister({n}Index), state(*this).resolveTableEntry({n}Table, YarrJITSwiftAssemblerState::TableAddressKind::CharacterClassBitTableWords))'),
    # TrustedImmPtr(a Boyer-Moore bitmap's words), by its id.
    'boyerMooreBitmapAddress': (['YarrJITTableID {n}Table'],
                                'MacroAssembler::TrustedImmPtr(state(*this).resolveTableAddress({n}Table, YarrJITSwiftAssemblerState::TableAddressKind::BoyerMooreBitmap))'),
    # TrustedImm32(a bit table's limit() >> wordShift), from the stored table, never from an operand.
    'bitTableLimit': (['YarrJITTableID {n}Table'], 'state(*this).resolveBitTableLimit({n}Table)'),
    # The bound comparison of matchCharacterClassBitTable, fixed.
    'aboveOrEqual': ([], 'MacroAssembler::AboveOrEqual'),
    # The VM's thunks: resolveThunk RELEASE_ASSERTs the VM and the frame that saved the link register.
    'tryReadUnicodeCharSlowThunk': ([], 'state(*this).resolveThunk(yarrTryReadUnicodeCharSlowThunk)'),
    'areCanonicallyEquivalentThunk': ([], 'state(*this).resolveThunk(yarrAreCanonicallyEquivalentThunk)'),
}


def _registers(names):
    return [(name, value, name) for value, name in enumerate(names)]


# The operand kinds: (Swift type, its C++ operand (YarrJITSwiftAssembler.h), its doc, and its constants per
# architecture as (Swift name, value, the C++ enumerator the value is static_asserted to equal)). Swift makes an operand
# only from these constants and, for a register, from YarrJITGPR(checkingAllocated:), so the forwarders only ASSERT.
OPERANDS = [
    ('YarrJITGPR', 'YarrJITGPROperand', 'A general-purpose register (MacroAssembler::RegisterID).', {
        'arm64': [(n, v, f'ARM64Registers::{n}') for n, v, _ in _registers([f'x{i}' for i in range(29)] + ['fp', 'lr', 'sp'])],
        'x86_64': [(n, v, f'X86Registers::{n}') for n, v, _ in _registers(['eax', 'ecx', 'edx', 'ebx', 'esp', 'ebp', 'esi', 'edi'] + [f'r{i}' for i in range(8, 16)])],
    }),
    ('YarrJITFPR', 'YarrJITFPROperand', 'A floating-point or vector register (MacroAssembler::FPRegisterID).', {
        'arm64': [(f'q{i}', i, f'ARM64Registers::q{i}') for i in range(32)],
        'x86_64': [(f'xmm{i}', i, f'X86Registers::xmm{i}') for i in range(16)],
    }),
    ('YarrJITScale', 'YarrJITScaleOperand', 'A BaseIndex scale (MacroAssembler::Scale).', {
        '': [(n, v, f'MacroAssembler::{n[0].upper() + n[1:]}') for v, n in enumerate(['timesOne', 'timesTwo', 'timesFour', 'timesEight'])],
    }),
    ('YarrJITRelationalCondition', 'YarrJITRelationalConditionOperand', 'A comparison (MacroAssembler::RelationalCondition).', {
        arch: [(n, v, f'MacroAssembler::{n[0].upper() + n[1:]}') for n, v in values] for arch, values in {
            'arm64': [('equal', 0), ('notEqual', 1), ('above', 8), ('aboveOrEqual', 2), ('below', 3), ('belowOrEqual', 9),
                      ('greaterThan', 12), ('greaterThanOrEqual', 10), ('lessThan', 11), ('lessThanOrEqual', 13)],
            'x86_64': [('equal', 4), ('notEqual', 5), ('above', 7), ('aboveOrEqual', 3), ('below', 2), ('belowOrEqual', 6),
                       ('greaterThan', 15), ('greaterThanOrEqual', 13), ('lessThan', 12), ('lessThanOrEqual', 14)],
        }.items()
    }),
    ('YarrJITResultCondition', 'YarrJITResultConditionOperand', 'A result test (MacroAssembler::ResultCondition).', {
        arch: [(n, v, f'MacroAssembler::{n[0].upper() + n[1:]}') for n, v in values] for arch, values in {
            'arm64': [('carry', 2), ('overflow', 6), ('signed', 4), ('positiveOrZero', 5), ('zero', 0), ('nonZero', 1)],
            'x86_64': [('carry', 2), ('overflow', 0), ('signed', 8), ('positiveOrZero', 9), ('zero', 4), ('nonZero', 5)],
        }.items()
    }),
    ('YarrJITSIMDLane', 'YarrJITSIMDLaneOperand', 'A vector lane (SIMDLane).', {
        '': [(n, v, f'SIMDLane::{n}') for v, n in enumerate(['v128', 'i8x16', 'i16x8', 'i32x4', 'i64x2', 'f32x4', 'f64x2'])],
    }),
    ('YarrJITSIMDSignMode', 'YarrJITSIMDSignModeOperand', 'A vector lane\'s sign (SIMDSignMode).', {
        '': [(n, v, f'SIMDSignMode::{n[0].upper() + n[1:]}') for v, n in enumerate(['none', 'signed', 'unsigned'])],
    }),
]
OPERAND_TYPES = {cxx for _, cxx, _, _ in OPERANDS}


SWIFT_TYPES = {**{cxx: swift for swift, cxx, _, _ in OPERANDS}, 'YarrJITTableID': 'YarrJITTableID', 'uint32_t': 'UInt32', 'uint8_t': 'UInt8', 'int32_t': 'Int32', 'uintptr_t': 'UInt', 'int64_t': 'Int64', 'uint64_t': 'UInt64', 'intptr_t': 'Int'}

# YarrJITGeneratorRegisters' roles per architecture, as (Swift name, Swift type, register, the C++ register it is
# static_asserted to be): YarrJITDefaultRegisters (YarrJITRegisters.h), GPRInfo::argumentGPR4, the frame and stack
# pointers, and the argument registers of areCanonicallyEquivalentThunkGenerator(), which YarrJIT.cpp static_asserts
# to be regT0, regT1 and regUnicodeInputAndTrail. x86_64 has no firstCharacterAdditionalReadSize, and its
# freelistRegister is InvalidGPRReg (asserted in _operandAsserts), so neither is a member there.
_GPR_ROLES = {
    'arm64': {'input': 'x0', 'index': 'x1', 'length': 'x2', 'output': 'x3', 'matchingContext': 'x4', 'freelistRegister': 'x13',
              'regT0': 'x6', 'regT1': 'x7', 'regT2': 'x8', 'regT3': 'x14', 'remainingMatchCount': 'x9', 'regUnicodeInputAndTrail': 'x10',
              'unicodeAndSubpatternIdTemp': 'x5', 'firstCharacterAdditionalReadSize': 'x12', 'endOfStringAddress': 'x15',
              'returnRegister': 'x0', 'returnRegister2': 'x1'},
    'x86_64': {'input': 'edi', 'index': 'esi', 'length': 'edx', 'output': 'ecx', 'matchingContext': 'ebx', 'regT0': 'eax',
               'regT1': 'r9', 'regT2': 'r10', 'regT3': 'r8', 'remainingMatchCount': 'r12', 'regUnicodeInputAndTrail': 'r13',
               'unicodeAndSubpatternIdTemp': 'r14', 'endOfStringAddress': 'r15', 'returnRegister': 'eax', 'returnRegister2': 'edx'},
}
_FPR_ROLES = [f'vector{kind}{i}' for kind, count in [('Temp', 5), ('Input', 4), ('Scratch', 4)] for i in range(count)]
_FPR_REGISTERS = {'arm64': [f'q{i}' for i in list(range(5)) + list(range(16, 24))], 'x86_64': [f'xmm{i}' for i in range(13)]}
assert all(len(registers) == len(_FPR_ROLES) for registers in _FPR_REGISTERS.values())
_THUNK_ARGUMENTS = [('areCanonicallyEquivalentCharArgReg', 'regT0'), ('areCanonicallyEquivalentPattCharArgReg', 'regT1'),
                    ('areCanonicallyEquivalentCanonicalModeArgReg', 'regUnicodeInputAndTrail')]
REGISTER_ROLES = {
    arch: [(role, 'YarrJITGPR', register, f'YarrJITDefaultRegisters::{role}') for role, register in roles.items()]
    + [('argumentGPR4', 'YarrJITGPR', argumentGPR4, 'GPRInfo::argumentGPR4')]
    + [(name, 'YarrJITGPR', roles[role], f'YarrJITDefaultRegisters::{role}') for name, role in _THUNK_ARGUMENTS]
    + [('callFrameRegister', 'YarrJITGPR', framePointer, 'MacroAssembler::framePointerRegister'),
       ('stackPointerRegister', 'YarrJITGPR', stackPointer, 'MacroAssembler::stackPointerRegister')]
    + [(role, 'YarrJITFPR', register, f'YarrJITDefaultRegisters::{role}') for role, register in zip(_FPR_ROLES, _FPR_REGISTERS[arch])]
    for arch, roles, argumentGPR4, framePointer, stackPointer in [
        ('arm64', _GPR_ROLES['arm64'], 'x4', 'fp', 'sp'),
        ('x86_64', _GPR_ROLES['x86_64'], 'r8', 'ebp', 'esp'),
    ]
}

# An operation the generator uses only on one architecture is declared only there.
ARCHES = {'': (None, None), 'arm64': ('defined(__aarch64__)', 'arch(arm64)'), 'x86_64': ('defined(__x86_64__)', 'arch(x86_64)')}

SWIFT_RESULTS = {
    # kind: (Swift result, body)
    'void': ('', '{call}'),
    'jump': (' -> YarrJITJump', 'adopt({call})'),
    'dataLabelPtr': (' -> YarrJITDataLabelPtr', 'adoptDataLabelPtr({call})'),
    'bool': (' -> Bool', '{call}'),
}

RESULTS = {
    'void': ('void', '{call};'),
    'jump': ('YarrJITFreshJump', 'return fresh({call});'),
    'dataLabelPtr': ('YarrJITFreshDataLabelPtr', 'return fresh({call});'),
    'bool': ('bool', 'return {call};'),
}


def parse(path):
    operations = []
    with open(path) as f:
        for line in f:
            line = line.split('#', 1)[0].strip()
            if not line:
                continue
            columns = [c.strip() for c in line.split('|')]
            if len(columns) == 4:
                columns.append('')
            if len(columns) != 5 or columns[4] not in ARCHES:
                raise SystemExit(f'{path}: expected 4 columns and an optional architecture: {line}')
            name, member, result, arguments, arch = columns
            isPrivate = name.startswith('private ')
            if isPrivate:
                name = name[len('private '):].strip()
            if result not in RESULTS:
                raise SystemExit(f'{path}: unknown result kind {result}')
            kinds, names = [], []
            for argument in arguments.split():
                kind, _, argumentName = argument.partition(':')
                if not argumentName:
                    raise SystemExit(f'{path}: argument {argument} needs a name (kind:name): {line}')
                kinds.append(kind)
                names.append(argumentName)
            if len(set(names)) != len(names):
                raise SystemExit(f'{path}: repeated argument name: {line}')
            for kind in kinds:
                if kind not in ARGUMENTS and not (isPrivate and kind in PRIVATE_ARGUMENTS):
                    raise SystemExit(f'{path}: unknown argument kind {kind}' + (' (private rows only)' if kind in PRIVATE_ARGUMENTS else ''))
            operations.append((name, member, result, list(zip(kinds, names)), arch, isPrivate))
    return operations


def signature(arguments):
    parameters, expressions = [], []
    for kind, n in arguments:
        cxxParameters, expression = ARGUMENTS.get(kind) or PRIVATE_ARGUMENTS[kind]
        parameters += [p.format(n=n) for p in cxxParameters]
        expressions.append(expression.format(n=n))
    return parameters, expressions


# A kind Swift passes as one struct (the struct is generated below, _baseIndexType): (Swift type, the C++ arguments
# made from its fields).
SWIFT_STRUCT_ARGUMENTS = {
    'baseIndex': ('YarrJITBaseIndex', ['{n}.base.operand', '{n}.index.operand', '{n}.scale.operand', '{n}.offset']),
}


def swiftSignature(arguments):
    # The Swift forwarder's parameters and the C++ member's arguments.
    parameters, cxxArguments = [], []
    for kind, n in arguments:
        if kind in SWIFT_STRUCT_ARGUMENTS:
            swiftType, fields = SWIFT_STRUCT_ARGUMENTS[kind]
            parameters.append(f'_ {n}: {swiftType}')
            cxxArguments += [f.format(n=n) for f in fields]
            continue
        for p in ARGUMENTS[kind][0]:
            cxxType, cxxName = p.format(n=n).split()
            parameters.append(f'_ {cxxName}: {SWIFT_TYPES[cxxType]}')
            cxxArguments.append(cxxName + ('.operand' if cxxType in OPERAND_TYPES else ''))
    return parameters, cxxArguments


def main(inputPath, outputDirectory):
    operations = parse(inputPath)
    header = ['// Generated by generateYarrJITAssemblerFacade.py from YarrJITAssemblerOperations.in. Do not edit.']
    source = list(header)
    privateHeader = list(header)
    swift = [header[0], '', 'internal import JSCSwiftBoundary', '', 'extension YarrJITContext {']
    for name, member, result, arguments, arch, isPrivate in operations:
        cxxCondition, swiftCondition = ARCHES[arch]
        if isPrivate:
            parameters, expressions = signature(arguments)
            resultType, body = RESULTS[result]
            call = f'jit().{member}({", ".join(expressions)})'
            if cxxCondition:
                privateHeader.append(f'#if {cxxCondition}')
                source.append(f'#if {cxxCondition}')
            privateHeader.append(f'{resultType} {name}({", ".join(parameters)});')
            source.append(f'YARR_JIT_FORWARDER {resultType} YarrJITSwiftAssembler::{name}({", ".join(parameters)}) {{ {body.format(call=call)} }}')
            if cxxCondition:
                privateHeader.append('#endif')
                source.append('#endif')
            continue
        outputs = (header, source, swift)
        if cxxCondition:
            for output in outputs[:2]:
                output.append(f'#if {cxxCondition}')
            swift.append(f'#if {swiftCondition}')
        parameters, expressions = signature(arguments)
        resultType, body = RESULTS[result]
        header.append(f'{resultType} {name}({", ".join(parameters)});')
        call = f'jit().{member}({", ".join(expressions)})'
        source.append(f'YARR_JIT_FORWARDER {resultType} YarrJITSwiftAssembler::{name}({", ".join(parameters)}) {{ {body.format(call=call)} }}')
        swiftParameters, cxxArguments = swiftSignature(arguments)
        swiftResult, swiftBody = SWIFT_RESULTS[result]
        emitCall = f'emit {{ $0.{name}({", ".join(cxxArguments)}) }}'
        lifetime = '@_lifetime(copy self) ' if result in ('jump', 'dataLabelPtr') else ''
        # @inline(__always), which the optimizer inlines and -Onone does not (rdar://164677765): the JIT compile calls
        # these in every generate function, down to matchBackreference, whose Debug frames are kept under the 64 KB
        # reserved zone of the compile's stack check (YarrJITContext.swift).
        swift.append(f'    {lifetime}@inline(__always) mutating func {name}({", ".join(swiftParameters)}){swiftResult} {{ {swiftBody.format(call=emitCall)} }}')
        if cxxCondition:
            for output in outputs:
                output.append('#endif')
    source += _operandAsserts()
    swift.append('}')
    swift += _operandTypes()
    swift += _registerRoles()
    swift += _baseIndexType()
    open(f'{outputDirectory}/YarrJITAssemblerOperations.h', 'w').write('\n'.join(header) + '\n')
    open(f'{outputDirectory}/YarrJITAssemblerOperations.cpp', 'w').write('\n'.join(source) + '\n')
    open(f'{outputDirectory}/YarrJITContextOperations.swift', 'w').write('\n'.join(swift) + '\n')
    open(f'{outputDirectory}/YarrJITAssemblerPrivateOperations.h', 'w').write('\n'.join(privateHeader) + '\n')


def _operandAsserts():
    # Each Swift constant's value is its C++ enumerator's.
    out = []
    for _, _, _, constants in OPERANDS:
        for arch, values in constants.items():
            cxxCondition = ARCHES[arch][0]
            if cxxCondition:
                out.append(f'#if {cxxCondition}')
            out += [f'static_assert(static_cast<unsigned>({cxx}) == {value});' for _, value, cxx in values]
            if cxxCondition:
                out.append('#endif')
    registers = {swiftType: {arch: dict((name, value) for name, value, _ in values) for arch, values in constants.items()}
                 for swiftType, _, _, constants in OPERANDS[:2]}
    for arch, roles in REGISTER_ROLES.items():
        out.append(f'#if {ARCHES[arch][0]}')
        # The thunk's argument rows repeat their roles' asserts; each is emitted once.
        out += dict.fromkeys(f'static_assert(static_cast<unsigned>({cxx}) == {registers[swiftType][arch][register]});'
                             for _, swiftType, register, cxx in roles)
        if arch == 'x86_64':
            out.append('static_assert(YarrJITDefaultRegisters::freelistRegister == InvalidGPRReg);')
        out.append('#endif')
    out += ['#if defined(__aarch64__)', 'static_assert(MacroAssembler::lastRegister() == ARM64Registers::sp);', '#elif defined(__x86_64__)',
            'static_assert(MacroAssembler::lastRegister() == X86Registers::r15);', '#endif']
    return out


def _registerRoles():
    out = ['', 'extension YarrJITGeneratorRegisters {']
    for arch, roles in REGISTER_ROLES.items():
        out.append(f'    #if {ARCHES[arch][1]}')
        out += [f'    static var {name}: {swiftType} {{ .{register} }}' for name, swiftType, register, _ in roles]
        out.append('    #endif')
    return out + ['}']


def _baseIndexType():
    return ['', '/// A MacroAssembler::BaseIndex: base + index * scale + offset.',
            'struct YarrJITBaseIndex: BitwiseCopyable {',
            '    var base: YarrJITGPR',
            '    var index: YarrJITGPR',
            '    var scale: YarrJITScale',
            '    var offset: Int32',
            '}']


def _operandTypes():
    # The Swift operand types: an operand is made here and nowhere else, from a constant or a checked allocated register.
    out = []
    for swiftType, cxxType, doc, constants in OPERANDS:
        out += ['', f'/// {doc} Made only from the constants below (and, for a register, YarrJITGPR(checkingAllocated:)).',
                f'struct {swiftType}: Equatable, BitwiseCopyable {{',
                '    fileprivate let raw: UInt8',
                '    fileprivate init(_ raw: UInt8) { self.raw = raw }',
                '    var rawValue: UInt8 { raw }',
                f'    var operand: JSC.Yarr.{cxxType} {{ .init(self) }}',
                '}', '',
                f'extension JSC.Yarr.{cxxType} {{',
                f'    fileprivate init(_ value: {swiftType}) {{ self.init(value.raw) }}',
                '}', '', f'extension {swiftType} {{']
        for arch, values in constants.items():
            swiftCondition = ARCHES[arch][1]
            if swiftCondition:
                out.append(f'    #if {swiftCondition}')
            out += [f'    static var {name}: Self {{ Self({value}) }}' for name, value, _ in values]
            if swiftCondition:
                out.append('    #endif')
        out.append('}')
    out += ['', 'extension YarrJITGPR {',
            '    /// A register the DFG or FTL allocated (YarrJITRegisters, packed one byte each): nil for InvalidGPRReg (0xff), and',
            '    /// a trap for any other value that is not a register. The inline compile checks each one once, here.',
            '    init?(checkingAllocated raw: UInt8) {',
            '        if raw == 0xff {',
            '            return nil',
            '        }',
            '        precondition(raw <= Self.lastRegister, "not a register")',
            '        self.init(raw)',
            '    }', '',
            '    #if arch(arm64)', '    private static var lastRegister: UInt8 { Self.sp.raw }',
            '    #elseif arch(x86_64)', '    private static var lastRegister: UInt8 { Self.r15.raw }', '    #endif',
            '}']
    return out


if __name__ == '__main__':
    if len(sys.argv) != 3:
        raise SystemExit('usage: generateYarrJITAssemblerFacade.py <YarrJITAssemblerOperations.in> <output directory>')
    main(sys.argv[1], sys.argv[2])
