//@ runDefault("--maximumRegExpJITCodeSize=1", "--useDFGJIT=0")
// With the DFG on, its inlined RegExp.prototype.test would count its function's code against the limit.

// Every JIT compile here fails on the code size limit, after the JIT has reordered the pattern's terms (a BMP
// character class moves after the pattern characters that follow it; an inverted one does not). The interpreter
// then matches from that pattern; its results and captures must be the pattern's.

function shouldBe(actual, expected, message) {
    if (actual !== expected)
        throw new Error(message + ": bad value: " + actual + ", expected: " + expected);
}

function shouldBeMatch(actual, expected, message) {
    if (expected === null) {
        shouldBe(actual, null, message);
        return;
    }
    shouldBe(actual === null, false, message + ": no match");
    shouldBe(actual.index, expected.index, message + ": index");
    shouldBe(actual.length, expected.groups.length, message + ": length");
    for (let i = 0; i < expected.groups.length; ++i)
        shouldBe(actual[i], expected.groups[i], message + ": [" + i + "]");
}

const cases = [
    [/[]a|[^]b/, "xb", { index: 0, groups: ["xb"] }],
    [/[]a|[^]b/, "a", null],
    [/[0-9a-f]{8}-[0-9a-f]{4}/, "zz0123abcd-ef01", { index: 2, groups: ["0123abcd-ef01"] }],
    [/[0-9a-f]{8}-[0-9a-f]{4}/, "0123abcd_ef01", null],
    [/([0-9]{2}x)([a-z]y)/, "a12xqy", { index: 1, groups: ["12xqy", "12x", "qy"] }],
    [/(?:[a-c]{2}d|([0-9]e)f)+g/, "abd1efabdg", { index: 0, groups: ["abd1efabdg", undefined] }],
    [/(?:[a-c]{2}d|([0-9]e)f)+g/, "abd1efg", { index: 0, groups: ["abd1efg", "1e"] }],
    [/[a-z]{3}0/u, "abc0", { index: 0, groups: ["abc0"] }],
    [/[^a]b/u, "\u{1F600}b", { index: 0, groups: ["\u{1F600}b"] }],
    [/[\u0100-\u0200]{2}x[0-9]/, "\u0150\u0151x7", { index: 0, groups: ["\u0150\u0151x7"] }],
];

for (let i = 0; i < 10; ++i) {
    for (const [re, subject, expected] of cases) {
        for (const string of [subject, subject + "\u0100"]) {
            const message = re + " on " + escape(string);
            // test() compiles its own RegExp match-only, exec() this one with its captures.
            shouldBe(new RegExp(re.source, re.flags).test(string), expected !== null, message + " test");
            shouldBeMatch(re.exec(string), expected, message);
        }
    }
}
