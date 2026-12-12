// Run by hermes_smoke from source and from hermesc bytecode. Covers the language features and
// runtime services a Minion app uses and throws on the first failed check. The host compares
// the JSON of `globalThis.smoke` between the two runs.
'use strict';

const passed = [];

function check(name, actual, expected) {
    if (actual !== expected) {
        throw new Error(`${name}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
    }

    passed.push(name);
}

// Compiled with -Xes6-block-scoping and run with RuntimeConfig::withES6BlockScoping.
const closures = [];
for (let i = 0; i < 3; i++) closures.push(() => i);
check('block scoping', closures.map((read) => read()).join(','), '0,1,2');

class Point {
    #x;

    constructor(x, y) {
        this.#x = x;
        this.y = y;
    }

    get length() {
        return Math.hypot(this.#x, this.y);
    }
}
check('classes and private fields', new Point(3, 4).length, 5);

function* fibonacci() {
    let [a, b] = [0, 1];

    for (;;) {
        yield a;
        [a, b] = [b, a + b];
    }
}
const sequence = [];
for (const value of fibonacci()) {
    if (sequence.length === 10) break;
    sequence.push(value);
}
check('generators', sequence.join(' '), '0 1 1 2 3 5 8 13 21 34');

const { a, ...rest } = { a: 1, b: 2, c: { d: null } };
check('rest, optional chaining, nullish', `${a}${JSON.stringify(rest)}${rest.c?.d ?? 'none'}`, '1{"b":2,"c":{"d":null}}none');
check('Map and Set', `${[...new Set([3, 1, 3, 2])].sort().join()}:${new Map([[1, 'x']]).get(1)}`, '1,2,3:x');
check('BigInt', (2n ** 64n).toString(), '18446744073709551616');
check('typed arrays', Array.from(new Uint8Array(new Float32Array([1]).buffer)).join(), '0,0,128,63');
check('Proxy and Reflect', new Proxy({}, { get: (_, key) => `<${String(key)}>` }).name + Reflect.ownKeys({ z: 1 }), '<name>z');
check('RegExp named groups', '2026-12-12'.replace(/(?<y>\d+)-(?<m>\d+)-(?<d>\d+)/, '$<d>.$<m>.$<y>'), '12.12.2026');
check('RegExp Unicode properties', /^\p{Script=Greek}+$/u.test('αβγ'), true);
check('case mapping', 'straße'.toUpperCase(), 'STRASSE');
// The next two go through the Windows ICU (icuuc.dll, icuin.dll).
check('normalize', 'Å'.normalize('NFC'), 'Å');
check('localeCompare', 'a'.localeCompare('B') < 0, true);
check('Date', new Date(Date.UTC(2024, 1, 29, 12)).toISOString(), '2024-02-29T12:00:00.000Z');
check('JSON', JSON.stringify(JSON.parse('{"x":[1,"two",{"three":3}]}')), '{"x":[1,"two",{"three":3}]}');

// Host functions from the embedder, including a JSError thrown from C++.
check('host function', globalThis.nativeAdd(2, 3), 5);
try {
    globalThis.nativeAdd(1);
    check('host exception', 'no exception', 'exception');
} catch (error) {
    check('host exception', error.message, 'nativeAdd takes two numbers');
}

function fibonacciAt(n) {
    return n < 2 ? n : fibonacciAt(n - 1) + fibonacciAt(n - 2);
}

globalThis.smoke = { passed, fibonacci25: fibonacciAt(25), asynchronous: 'pending' };

// Runs when the host drains the microtask queue (RuntimeConfig::withMicrotaskQueue).
(async () => {
    await null;
    const values = await Promise.all([1, Promise.resolve(2)]);
    globalThis.smoke.asynchronous = values.join('+');
})();
