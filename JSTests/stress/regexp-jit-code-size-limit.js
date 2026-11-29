//@ requireOptions("--maximumRegExpJITCodeSize=4096", "--useDFGJIT=0")
// With the DFG on, its inlined RegExp.prototype.test would count its function's code against the limit.

// A pattern whose JIT code exceeds the limit is matched without the JIT; its results must be the same as those
// of a short pattern that matches the same strings.

function shouldBe(actual, expected, message) {
    if (actual !== expected)
        throw new Error(message + ": bad value: " + actual + ", expected: " + expected);
}

function shouldBeSameMatch(actual, expected, message) {
    if (expected === null) {
        shouldBe(actual, null, message);
        return;
    }
    shouldBe(actual === null, false, message + " (null)");
    shouldBe(actual.length, expected.length, message + " (length)");
    shouldBe(actual.index, expected.index, message + " (index)");
    for (let i = 0; i < expected.length; ++i)
        shouldBe(actual[i], expected[i], message + " (capture " + i + ")");
}

// k299 down to k0: each alternative comes before its prefixes (k29 before k2), so the alternation tries the longest
// first, as the short patterns' alternatives do.
let words = [];
for (let i = 299; i >= 0; --i)
    words.push("k" + i);
let alternation = words.join("|");

// Each long pattern has the alternation of k299 .. k0; each short one matches the same strings in the same order.
let pairs = [
    [new RegExp("(" + alternation + ")-(\\d+)", "g"), /(k(?:[12]\d\d|[1-9]\d|\d))-(\d+)/g],
    [new RegExp("(?:" + alternation + ")=(\\w*)", "gi"), /(?:k(?:[12]\d\d|[1-9]\d|\d))=(\w*)/gi],
    [new RegExp("(" + alternation + ")(;)?", "y"), /(k(?:[12]\d\d|[1-9]\d|\d))(;)?/y],
];

let subjects = [
    "k7-1 k123-45 k299-0 kz-3 k42- K12=ab k1=",
    "k0k1;k2;k10k299;xk3",
    "no match here",
    "\u0100k12-3 K45=\u0101z k299-9",
    "k07-1 k00=x k012;",
];

for (let [long, short] of pairs) {
    for (let subject of subjects) {
        for (let start = 0; start <= subject.length; ++start) {
            long.lastIndex = start;
            short.lastIndex = start;
            let message = long.flags + " " + JSON.stringify(subject) + " from " + start;
            shouldBeSameMatch(long.exec(subject), short.exec(subject), message);
            shouldBe(long.lastIndex, short.lastIndex, message + " (lastIndex)");
        }
        long.lastIndex = 0;
        short.lastIndex = 0;
        shouldBe(JSON.stringify(subject.match(long)), JSON.stringify(subject.match(short)), "match " + long.flags);
        shouldBe(subject.replace(long, "<$1>"), subject.replace(short, "<$1>"), "replace " + long.flags);
    }
}

let global = pairs[0][0];
global.lastIndex = 0;
let match = global.exec("x k123-45");
shouldBe(match[0], "k123-45", "k123-45");
shouldBe(match[1], "k123", "k123");
shouldBe(match[2], "45", "45");
shouldBe(match.index, 2, "index");
shouldBe(global.lastIndex, 9, "lastIndex");
shouldBe(global.exec("x k123-45"), null, "second exec");
shouldBe(global.lastIndex, 0, "lastIndex after failure");
