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
// From here on to Date, the ICU of Windows (icu.dll).
check('normalize', 'Å'.normalize('NFC'), 'Å');
check('localeCompare', 'a'.localeCompare('B') < 0, true);

// Texts that are the same in every version of ICU.
const leapDay = Date.UTC(2024, 1, 29, 12);
const longDate = { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC' };
const german = new Intl.DateTimeFormat('de', longDate);
check('DateTimeFormat', german.format(leapDay), 'Donnerstag, 29. Februar 2024');
check('DateTimeFormat in Turkish', new Date(leapDay).toLocaleDateString('tr', longDate), '29 Şubat 2024 Perşembe');
check('DateTimeFormat in Japanese', new Date(leapDay).toLocaleDateString('ja', longDate), '2024年2月29日木曜日');
check('formatToParts', german.formatToParts(leapDay).map(({ type }) => type).join(), 'weekday,literal,day,literal,month,literal,year');
check('time zone', new Intl.DateTimeFormat('de', { hour: '2-digit', minute: '2-digit', timeZone: 'America/New_York' }).format(leapDay), '07:00');
check('time zone name', new Intl.DateTimeFormat('en', { timeZone: 'europe/berlin' }).resolvedOptions().timeZone, 'Europe/Berlin');
const local = new Date(1990, 0, 15, 0, 30);
check('local date', local.toLocaleString('en-US'), '1/15/1990, 12:30:00 AM');
check('local date with a zone name', local.toLocaleString('en-US', { dateStyle: 'short', timeStyle: 'long' }).startsWith('1/15/90, 12:30:00 AM '), true);
check('hour cycle', new Intl.DateTimeFormat('en', { hour: 'numeric', hour12: false }).resolvedOptions().hourCycle, 'h23');
check('currency', new Intl.NumberFormat('de', { style: 'currency', currency: 'EUR' }).format(-1234.5), '-1.234,50\u00a0€');
check('compact number', new Intl.NumberFormat('en', { notation: 'compact' }).format(1234567), '1.2M');
check('percent', (0.256).toLocaleString('en', { style: 'percent' }), '26%');
check('NaN', new Intl.NumberFormat('en').format(NaN), 'NaN');
check('Collator', ['z', 'ä', 'a'].sort(new Intl.Collator('sv').compare).join(), 'a,z,ä');
check('localeCompare with a locale', ['z', 'ä', 'a'].sort((x, y) => x.localeCompare(y, 'de')).join(), 'a,ä,z');
check('numeric Collator', new Intl.Collator('en', { numeric: true }).compare('item 9', 'item 10'), -1);
check('case mapping with a locale', 'ı'.toLocaleUpperCase('tr') + 'i'.toLocaleUpperCase('tr'), 'Iİ');
check('getCanonicalLocales', Intl.getCanonicalLocales(['TR-tr', 'de-de-1996']).join(), 'tr-TR,de-DE-1996');
check('unknown locale', typeof new Intl.DateTimeFormat('xx').format(leapDay), 'string');

for (const [name, expected, call] of [
    ['invalid locale', 'RangeError', () => new Intl.DateTimeFormat('no_locale!')],
    ['unknown time zone', 'RangeError', () => new Intl.DateTimeFormat('en', { timeZone: 'Mars/Base' })],
    ['invalid date', 'RangeError', () => german.format(NaN)],
    ['invalid date in parts', 'RangeError', () => german.formatToParts(new Date(NaN))],
    ['date style with a field', 'TypeError', () => new Intl.DateTimeFormat('en', { dateStyle: 'short', day: 'numeric' })],
    ['currency style without a currency', 'TypeError', () => new Intl.NumberFormat('en', { style: 'currency' })],
    ['invalid unit', 'RangeError', () => new Intl.NumberFormat('en', { style: 'unit', unit: 'parsec' })],
    ['too many digits', 'RangeError', () => new Intl.NumberFormat('en', { maximumFractionDigits: 1000 })],
]) {
    let error = 'nothing';

    try {
        call();
    } catch ({ constructor }) {
        error = constructor.name;
    }

    check(name, error, expected);
}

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
