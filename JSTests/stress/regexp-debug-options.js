//@ runDefault("--useConcurrentJIT=0", "--verboseRegExpCompilation=1", "--traceRegExpJITExecution=1", "--dumpCompiledRegExpPatterns=1", "--dumpRegExpDisassembly=1", "--thresholdForJITAfterWarmUp=2", "--thresholdForOptimizeAfterWarmUp=5", "--thresholdForFTLOptimizeAfterWarmUp=10")
//@ runDefault("--useRegExpJIT=0", "--dumpCompiledRegExpPatterns=1")
//@ runDefault("--maximumRegExpJITCodeSize=1", "--useDFGJIT=0", "--dumpCompiledRegExpPatterns=1", "--verboseRegExpCompilation=1")
// Compiles and runs patterns of each kind the RegExp JIT handles (Boyer-Moore and SIMD lookaheads, back references
// under /i and /iu, surrogate pairs, case-folded classes) with the RegExp debug options on, and DFG/FTL-inlined test()s,
// which record their JIT comments into the DFG's and FTL's code. The second run takes the interpreter's path. The third
// makes every compile fail on the code size limit, with the DFG off so its inlined test()s are not compiled past the
// limit. Each case gives its result on its subject, and on the subject with \u0100 appended where that differs.

function shouldBe(actual, expected, message) {
    if (actual !== expected)
        throw new Error(message + ": expected " + expected + " but got " + actual);
}

let cases = [
    [/a(b)[cd]*/, "xabcc", true], [/^foo|bar$/m, "x\nbar", true, false], [/\bx\B/, " xy", true],
    [/(?:ab|cd)+?e/, "abcde", true], [/(?=a)(?!b)\w/, "a", true], [/(?<=a)(?<!b)c/, "ac", true], [/(a)\1/, "aa", true],
    [/(?<n>a)\k<n>/i, "aA", true], [/(a+)+b/, "aab", true], [/(a*?)c/, "aac", true],
    [/^(?:foo|bar|baz)$/, "baz", true, false], [/.*foo.*/s, "xfoox", true],
    [/\u{1F600}+[\u{1F601}-\u{1F602}]/u, "\u{1F600}\u{1F601}", true], [/[a\u0100-\u0200\u{10000}]/u, "\u0150", true],
    [/$|^/g, "abc", true], [/x/y, "x", true], [/[\p{L}--[a-z]]/v, "A", true], [/(?:(?:a|b)(c|d))*e/, "acbde", true],
    // Boyer-Moore and SIMD lookaheads: multi-pattern, shared lead, characters fast path, bitmap, nibble table.
    [/function|return|typeof|instanceof|delete/, "x".repeat(40) + "instanceof", true],
    [/xabc|xdef|xghi|xjkl/, "y".repeat(40) + "xjkl", true],
    [/needle in a haystack/, "hay".repeat(20) + "needle in a haystack", true],
    [/[a-c][d-f][g-i]z/, "q".repeat(30) + "adgz", true], [/(?:foo|bar)baz/, "z".repeat(30) + "barbaz", true],
    [/[\u0100-\u0110]abc/, "\u0101abc", true], [/\d{3}-\d{4}/, "call 555-1234", true],
    [/<\/?(?:div|span|p)>/, "text <span>", true], [/(?:[a]b){3}/, "ababab", true], [/[0-9]abc/, "x9abc", true],
    [/(?:ab|cde|f|gh|ij)$/, "zzgh", true, false],
    // Case folding.
    [/k/iu, "\u212a", true], [/s/iu, "\u017f", true], [/\u03c3/iu, "\u03c2", true], [/\u00df/iu, "\u1e9e", true],
    [/\u0130/i, "i", false], [/\u{10400}/iu, "\u{10428}", true], [/\W/iu, "\u212a", false, true],
    [/[\q{abc}a]/vi, "ABC", true], [/(?<x>\u212a)\k<x>/iu, "kK", true], [/(\u017f)\1/i, "s\u017f", false],
    [/(\u017f)\1/iu, "sS", true],
];

for (let [re, s, expected, expectedWithU0100 = expected] of cases) {
    for (let [subject, expectedOnSubject] of [[s, expected], [s + "\u0100", expectedWithU0100]]) {
        re.lastIndex = 0;
        let matched = re.exec(subject) !== null;
        let message = re + " on " + JSON.stringify(subject);
        shouldBe(matched, expectedOnSubject, message);
        shouldBe(new RegExp(re.source, re.flags).test(subject), matched, message);
    }
}

let subject = "a needle in a haystack, colour 0123ab, foo.js \u212a";
function t0(s) { return /needle in a haystack/.test(s); }
function t1(s) { return /(?:foo|bar|baz)+qux/.test(s); }
function t2(s) { return /hello|world/.test(s); }
function t3(s) { return /[a-z]+\d/.test(s); }
function t4(s) { return /\.js$/.test(s); }
function t5(s) { return /colou?r/i.test(s); }
function t6(s) { return /[0-9a-f]{6}/.test(s); }
function t7(s) { return /k\b/iu.test(s); }
function t8(s) { return /(?<=o)x+y/.test(s); }
function t9(s) { return /[^\s]abc$/m.test(s); }
let tests = [t0, t1, t2, t3, t4, t5, t6, t7, t8, t9];
let expected = tests.map(test => test(subject));
for (let i = 0; i < 20; ++i) {
    for (let j = 0; j < tests.length; ++j)
        shouldBe(tests[j](subject), expected[j], "t" + j);
}
