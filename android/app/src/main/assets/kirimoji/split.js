import { KirimojiError } from "./error.js";
import { dictionaryOf } from "./model.js";
import { compose, normalize } from "./normalize.js";
import { optionsOf } from "./options.js";
import { everyday } from "./everyday.js";
import { katakana } from "./kana.js";
import { joinLong } from "./long.js";
import { readNumbers } from "./numbers.js";
import { readStems } from "./stems.js";
const kinds = {
    SPACE: { name: "SPACE", always: false, run: true, upTo: 0 },
    KANJI: { name: "KANJI", always: false, run: false, upTo: 2 },
    HIRAGANA: { name: "HIRAGANA", always: false, run: true, upTo: 2 },
    KATAKANA: { name: "KATAKANA", always: true, run: true, upTo: 2 },
    NUMERIC: { name: "NUMERIC", always: true, run: true, upTo: 0 },
    ALPHA: { name: "ALPHA", always: true, run: true, upTo: 0 },
    SYMBOL: { name: "SYMBOL", always: true, run: true, upTo: 0 },
    DEFAULT: { name: "DEFAULT", always: false, run: true, upTo: 0 },
};
// What `\s` matches: every kind of space and line break. Japanese is above them all but two, and is asked first.
const isSpace = (code) => code > 0x3000
    ? code === 0xfeff
    : code <= 0x20
        ? code === 0x20 || (code >= 0x09 && code <= 0x0d)
        : code === 0x3000 ||
            (code >= 0xa0 &&
                (code === 0xa0 ||
                    code === 0x1680 ||
                    (code >= 0x2000 && code <= 0x200a) ||
                    code === 0x2028 ||
                    code === 0x2029 ||
                    code === 0x202f ||
                    code === 0x205f));
function kindOf(code) {
    if (isSpace(code))
        return kinds.SPACE;
    if (code >= 0x3041 && code <= 0x309f)
        return kinds.HIRAGANA;
    if ((code >= 0x30a1 && code <= 0x30ff && code !== 0x30fb) || code === 0x31f0)
        return kinds.KATAKANA;
    if ((code >= 0x4e00 && code <= 0x9fff) || (code >= 0x3400 && code <= 0x4dbf) || code === 0x3005) {
        return kinds.KANJI;
    }
    if (code >= 0xf900 && code <= 0xfaff)
        return kinds.KANJI;
    if (code >= 0xff10 && code <= 0xff19)
        return kinds.NUMERIC;
    if ((code >= 0xff21 && code <= 0xff3a) || (code >= 0xff41 && code <= 0xff5a))
        return kinds.ALPHA;
    // Letters with marks, as in Günter.
    if (code >= 0xc0 && code <= 0x24f && code !== 0xd7 && code !== 0xf7)
        return kinds.ALPHA;
    if (code >= 0xd800 && code <= 0xdfff)
        return kinds.DEFAULT;
    return kinds.SYMBOL;
}
// Two costs of this package's own, chosen on GSD dev and the everyday test.
const namedBefore = 4000;
const shortPiece = 5000;
// The last characters of what 中 (じゅう) is said after: 一日, 一年, 世界.
const wholes = "日年界晩昨";
const middle = "中".charCodeAt(0);
const sun = "日".charCodeAt(0);
const honorifics = new Set(["さん", "君", "くん", "ちゃん", "様", "氏", "先生", "選手", "監督"]);
const honorificStarts = [...honorifics].map((word) => word[0]).join("");
/**
 * Splits Japanese text into words, with the reading and the dictionary form of each.
 *
 * Every way of cutting the text into words of the dictionary (and guesses for what it lacks) has a cost: that of each
 * word and of each pair of neighbours. The cheapest is found by the method of Viterbi (1967). White space is between
 * words and is not returned.
 *
 * @param model - The dictionary, from `openModel` or `readModel`.
 * @param input - The text to split.
 * @param options - `units` chooses short or long words.
 * @returns The words in order, each with its place in the text.
 * @example
 * ```ts
 * import { openModel, split } from "@johnmorrisdotca/kirimoji";
 * import data from "@johnmorrisdotca/kirimoji/models/m";
 *
 * const model = await openModel(data);
 * console.log(split(model, "東京に行った").map((word) => word.surface)); // [ "東京", "に", "行っ", "た" ]
 * ```
 */
export function split(model, input, options) {
    const { units = "short" } = optionsOf(options);
    const dictionary = dictionaryOf(model);
    if (typeof input !== "string")
        throw new KirimojiError("bad-argument", "the text to split is a string");
    if (units !== "short" && units !== "long") {
        throw new KirimojiError("bad-argument", `units are "short" or "long", not "${units}"`);
    }
    if (!/\p{M}/u.test(input))
        return units === "long" ? joinLong(input, shortWords(dictionary, input)) : shortWords(dictionary, input);
    // Split without the marks that stand apart, then give each word its place in the text as typed.
    const plain = compose(input);
    let words = shortWords(dictionary, plain.text);
    if (units === "long")
        words = joinLong(plain.text, words);
    for (const word of words) {
        const typed = input.slice(plain.at[word.start], plain.at[word.end]);
        if (!word.known && word.base === word.surface)
            word.base = typed;
        word.start = plain.at[word.start];
        word.end = plain.at[word.end];
        word.surface = typed;
    }
    return words;
}
// Emoji made of several code points: flags, keycaps, and pictures with skin tones, joiners or tags.
const joined = /\p{RI}\p{RI}|[#*0-9＃＊０-９]\uFE0F?\u20E3|\p{Extended_Pictographic}(?:\uFE0F|\p{Emoji_Modifier}|[\u{E0020}-\u{E007F}])*(?:\u200D\p{Extended_Pictographic}(?:\uFE0F|\p{Emoji_Modifier})*)*/gu;
// What a text with such an emoji has in it.
const joining = /[\u200D\u20E3\p{RI}\p{Emoji_Modifier}\u{E0020}-\u{E007F}]/u;
// The dictionary writes Latin letters and figures full width; a form of a word typed narrow is given narrow.
const inWidthOf = (surface, base) => base.charCodeAt(0) > 0xff00 && /[!-~]/.test(surface) ? base.replace(/[！-～]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0)) : base;
function shortWords(model, input) {
    const { text, at } = normalize(input);
    const length = text.length;
    const { costs, nextCount, trie } = model;
    // One array for each field of the lattice: a node is a word over [from, to) with the cheapest way to reach it.
    let room = 16 * length + 64;
    let from = new Int32Array(room);
    let to = new Int32Array(room);
    let row = new Int32Array(room);
    let previousClass = new Int32Array(room);
    let total = new Float64Array(room);
    let back = new Int32Array(room);
    const guess = [];
    row[0] = -1;
    back[0] = -1;
    let size = 1;
    const grown = (old) => {
        const out = new old.constructor(room);
        out.set(old);
        return out;
    };
    // The nodes that end at each offset, as linked lists.
    const ends = new Int32Array(length + 1).fill(-1);
    let sameEnd = new Int32Array(room);
    sameEnd[0] = -1;
    ends[0] = 0;
    let boundary = 0;
    // A model without rules for a kind of character still gives a word for it.
    const anyGuess = [...model.unknown.values()][0] ?? [];
    const proper = model.pos.indexOf("名詞-固有名詞");
    const inKatakana = (at) => at > 0 && at < length && kindOf(text.charCodeAt(at - 1)).name === "KATAKANA" && kindOf(text.charCodeAt(at)).name === "KATAKANA";
    const swallows = (first, start, word) => word >= 0 && model.kind[word] === proper && (first === middle || text[start - 1] === "昨");
    // The cheapest way here depends only on the word's class as the word after, so the last answer often serves.
    let knownNext = -1;
    let knownBoundary = -1;
    let knownBest = 0;
    let knownNode = -1;
    // The offsets that stand between two Latin letters.
    const inWord = new Uint8Array(length + 1);
    for (let at = 1, before = false; at <= length; at++) {
        const letter = kindOf(text.charCodeAt(at - 1)) === kinds.ALPHA;
        if (letter && before)
            inWord[at - 1] = 1;
        before = letter;
    }
    // The length of the emoji that starts at each offset; no word starts or ends inside one.
    let emoji;
    let inEmoji;
    if (joining.test(text)) {
        emoji = new Map();
        inEmoji = new Uint8Array(length + 1);
        for (const match of text.matchAll(joined)) {
            emoji.set(match.index, match[0].length);
            inEmoji.fill(1, match.index + 1, match.index + match[0].length);
        }
    }
    const add = (start, end, word, unknown, previous, next, cost) => {
        // A run of Latin letters is never cut: the dictionary has each letter as a word, so SMBC would come out as four.
        if (inWord[end] && end - start < 64)
            return;
        if (inEmoji?.[end])
            return;
        let best = Number.POSITIVE_INFINITY;
        let bestNode = -1;
        // The first character is asked before the word is cut out of the text, which few words then need.
        const honorific = honorificStarts.includes(text[start]) && honorifics.has(text.slice(start, end));
        // 一日中本を is 一日中 and 本, not a person called 中本; 昨日本を is 昨日 and 本, not 昨 and 日本.
        const first = text.charCodeAt(start);
        const inside = (first === middle || first === sun) && end - start > 1 && swallows(first, start, word);
        if (!honorific && !inside && next === knownNext && boundary === knownBoundary) {
            best = knownBest;
            bestNode = knownNode;
        }
        else {
            for (let node = ends[boundary]; node >= 0; node = sameEnd[node]) {
                let reached = total[node] + costs[previousClass[node] * nextCount + next];
                // A name is likelier before さん than a word spelled the same way.
                if (honorific && row[node] >= 0 && model.kind[row[node]] === proper)
                    reached -= namedBefore;
                if (inside && wholes.includes(text[to[node] - 1]))
                    reached += 2 * namedBefore;
                // Among equal costs the earlier node wins, so the answer does not depend on the order of the lists.
                if (reached < best || (reached === best && node < bestNode)) {
                    best = reached;
                    bestNode = node;
                }
            }
            if (!honorific && !inside) {
                knownNext = next;
                knownBoundary = boundary;
                knownBest = best;
                knownNode = bestNode;
            }
        }
        if (size === room) {
            room *= 2;
            from = grown(from);
            to = grown(to);
            row = grown(row);
            previousClass = grown(previousClass);
            total = grown(total);
            back = grown(back);
            sameEnd = grown(sameEnd);
        }
        const node = size++;
        from[node] = start;
        to[node] = end;
        row[node] = word;
        if (unknown)
            guess[node] = unknown;
        previousClass[node] = previous;
        // A piece of one or two characters cut out of a longer run of katakana is likelier part of a word we lack.
        const piece = end - start <= 2 && (inKatakana(start) || inKatakana(end));
        total[node] = best + cost + (piece ? shortPiece : 0);
        back[node] = bestNode;
        sameEnd[node] = ends[end];
        ends[end] = node;
    };
    for (let position = 0; position < length; position++) {
        // Nothing ends here: no word starts here either.
        if (position > 0 && ends[position] < 0)
            continue;
        const code = text.charCodeAt(position);
        const kind = kindOf(code);
        // White space is stepped over: the word after it connects to the word before it.
        if (kind.name === "SPACE") {
            let end = position + 1;
            while (end < length && kindOf(text.charCodeAt(end)).name === "SPACE")
                end++;
            ends[end] = ends[position];
            position = end - 1;
            continue;
        }
        boundary = position;
        const picture = emoji?.get(position);
        if (picture) {
            const first = text.codePointAt(position);
            const as = first > 0xffff ? "DEFAULT" : "SYMBOL";
            for (const unknown of model.unknown.get(as) ?? anyGuess) {
                add(position, position + picture, -1, unknown, unknown.previous, unknown.next, unknown.cost);
            }
            continue;
        }
        let found = false;
        let node = trie.start[code];
        for (let end = position + 1; node !== 0; end++) {
            const first = trie.firstWord[node];
            for (let i = 0; i < trie.wordCount[node]; i++) {
                const word = first + i;
                found = true;
                add(position, end, word, undefined, model.previous[word], model.next[word], model.cost[word]);
            }
            if (end >= length)
                break;
            const wanted = text.charCodeAt(end);
            let low = trie.firstChild[node];
            let high = low + trie.childCount[node] - 1;
            node = 0;
            while (low <= high) {
                const middle = (low + high) >> 1;
                const here = trie.code[middle];
                if (here === wanted) {
                    node = middle;
                    break;
                }
                if (here < wanted)
                    low = middle + 1;
                else
                    high = middle - 1;
            }
        }
        if (found && !kind.always)
            continue;
        // A surrogate pair is one character.
        const step = text.codePointAt(position) > 0xffff ? 2 : 1;
        let runEnd = position + step;
        while (runEnd < length && runEnd - position < 64 && step === 1 && !emoji?.has(runEnd) && kindOf(text.charCodeAt(runEnd)) === kind)
            runEnd++;
        const guesses = model.unknown.get(kind.name) ?? model.unknown.get("DEFAULT") ?? anyGuess;
        for (const unknown of guesses) {
            if (kind.run)
                add(position, runEnd, -1, unknown, unknown.previous, unknown.next, unknown.cost);
            for (let size = step; size <= Math.max(kind.upTo, step) && position + size <= runEnd; size++) {
                if (kind.run && position + size === runEnd)
                    continue;
                if (!kind.run || kind.upTo > 0) {
                    add(position, position + size, -1, unknown, unknown.previous, unknown.next, unknown.cost);
                }
            }
        }
    }
    // The end of the text is class 0.
    let last = -1;
    let best = Number.POSITIVE_INFINITY;
    for (let node = ends[length]; node >= 0; node = sameEnd[node]) {
        const reached = total[node] + costs[previousClass[node] * nextCount];
        if (reached < best || (reached === best && node < last)) {
            best = reached;
            last = node;
        }
    }
    const words = [];
    for (let node = last; node > 0; node = back[node]) {
        const start = at[from[node]];
        const end = at[to[node]];
        const surface = input.slice(start, end);
        const word = row[node];
        if (word < 0) {
            const pos = model.pos[guess[node].kind];
            const written = text.slice(from[node], to[node]);
            const reading = /^[ぁ-ゖァ-ヺー]+$/.test(written) ? katakana(written) : "";
            words.push({ surface, start, end, reading, base: surface, pos, known: false });
        }
        else {
            const written = text.slice(from[node], to[node]);
            // The model marks with ' a vowel that does not lengthen the one before it, which few readings have.
            let reading = model.reading(word, written);
            let apart;
            for (let at = reading.indexOf("'"); at >= 0; at = reading.indexOf("'")) {
                reading = reading.slice(0, at) + reading.slice(at + 1);
                apart ??= [];
                apart.push(at);
            }
            const made = {
                surface,
                start,
                end,
                reading,
                base: inWidthOf(surface, model.base(word, written)),
                pos: model.pos[model.kind[word]],
                known: true,
            };
            if (apart)
                made.apart = apart;
            words.push(made);
        }
    }
    return everyday(input, readNumbers(input, readStems(model, input, words.reverse())));
}
