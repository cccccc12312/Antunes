import { hiragana, isKana } from "./kana.js";
import { isNumber } from "./numbers.js";
import { textAndWords } from "./text.js";
import { KirimojiError } from "./error.js";
// What furigana is set over: kanji, the marks that stand for one, and the small ヶ read か.
const kanji = /[一-鿿㐀-䶿豈-﫿々〆ヶヵ]|[\u{20000}-\u{3ffff}]/u;
export function furigana(first, second, options) {
    const [input, words] = textAndWords(first, second, options);
    return partsOf(input, words);
}
function partsOf(input, words) {
    const parts = [];
    const plain = (start, end) => {
        if (end <= start)
            return;
        const last = parts[parts.length - 1];
        if (last && last.reading === undefined && last.end === start) {
            last.end = end;
            last.text = input.slice(last.start, end);
        }
        else
            parts.push({ text: input.slice(start, end), start, end });
    };
    let at = 0;
    for (const unit of units(words)) {
        plain(at, unit.start);
        at = unit.end;
        const surface = input.slice(unit.start, unit.end);
        if (!unit.reading || !kanji.test(surface)) {
            plain(unit.start, unit.end);
            continue;
        }
        for (const [from, to, reading] of align(surface, hiragana(unit.reading))) {
            const start = unit.start + from;
            const end = unit.start + to;
            if (reading)
                parts.push({ text: input.slice(start, end), start, end, reading });
            else
                plain(start, end);
        }
    }
    plain(at, input.length);
    return parts;
}
/**
 * The words, with a number and its counter taken together where their reading cannot be shared out between them:
 * 一日 as ついたち, 一人 as ひとり, 二十歳 as はたち.
 */
function units(words) {
    const out = [];
    for (const word of words) {
        const tied = ((word.surface === "日" || word.surface === "日間") && /^(チ|カ|カカン|イ)$/.test(word.reading)) ||
            (word.surface === "年" && word.reading === "シ") ||
            (word.surface === "人" && word.reading === "リ") ||
            ((word.surface === "歳" || word.surface === "才") && word.reading === "チ");
        const unit = { start: word.start, end: word.end, reading: word.reading, number: isNumber(word.surface) };
        if (tied) {
            let last = out[out.length - 1];
            while (last?.number && last.end === unit.start) {
                out.pop();
                unit.start = last.start;
                unit.reading = last.reading + unit.reading;
                last = out[out.length - 1];
            }
        }
        out.push(unit);
    }
    return out;
}
const mark = /^[\p{M}ﾞﾟ]$/u;
const written = (kana) => {
    const plain = kana.normalize("NFKC");
    return hiragana(plain.length > 1 ? plain.replace(/\p{M}/gu, "") : plain);
};
/** Stretches `[from, to, reading]` of one word; the reading is empty over the kana it is written with. */
function align(surface, reading) {
    const runs = [];
    let i = 0;
    for (const c of surface) {
        const last = runs[runs.length - 1];
        // A mark belongs to what it stands on.
        const added = !!last && mark.test(c);
        const isWritten = added ? !!last.kana : isKana(c) && !kanji.test(c);
        if (last && !!last.kana === isWritten) {
            last.to = i + c.length;
            // A voicing mark changes the kana before it, so the run is read again.
            if (isWritten)
                last.kana = added ? written(surface.slice(last.from, last.to)) : last.kana + written(c);
        }
        else
            runs.push({ from: i, to: i + c.length, kana: isWritten ? written(c) : "" });
        i += c.length;
    }
    const same = (written, at) => at >= 0 &&
        at + written.length <= reading.length &&
        [...written].every((c, i) => c === reading[at + i] || c === "ー" || reading[at + i] === "ー");
    // Every way the written kana fit the reading, up to two: a second one means the split is not certain.
    const ways = [];
    // Where nothing fits from: without this, a reading that does not fit is tried in every way there is.
    let dead;
    const place = (run, at, taken) => {
        if (ways.length > 1)
            return;
        const here = runs[run];
        if (!here) {
            if (at === reading.length)
                ways.push(taken);
            return;
        }
        if (here.kana) {
            if (same(here.kana, at))
                place(run + 1, at + here.kana.length, [...taken, ""]);
            return;
        }
        const state = run * (reading.length + 1) + at;
        if (dead?.has(state))
            return;
        const found = ways.length;
        for (let end = at + 1; end <= reading.length; end++)
            place(run + 1, end, [...taken, reading.slice(at, end)]);
        if (ways.length === found) {
            dead ??= new Set();
            dead.add(state);
        }
    };
    place(0, 0, []);
    if (ways.length === 1)
        return runs.map((run, i) => [run.from, run.to, ways[0][i]]);
    // Not certain: take off the kana at both ends that match, and set the rest of the reading over the rest.
    let first = 0;
    let last = runs.length;
    let head = 0;
    let tail = reading.length;
    const before = runs[0];
    const after = runs[runs.length - 1];
    if (before?.kana && same(before.kana, 0)) {
        first = 1;
        head = before.kana.length;
    }
    if (after?.kana && last > first && same(after.kana, reading.length - after.kana.length)) {
        last -= 1;
        tail -= after.kana.length;
    }
    if (first >= last || head >= tail)
        return [[0, surface.length, reading]];
    const from = runs[first].from;
    const to = runs[last - 1].to;
    const out = [[from, to, reading.slice(head, tail)]];
    if (from > 0)
        out.unshift([0, from, ""]);
    if (to < surface.length)
        out.push([to, surface.length, ""]);
    return out;
}
const escaped = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" };
const escapeHtml = (text) => text.replace(/[&<>"']/g, (c) => escaped[c]);
export function rubyHtml(first, text, options) {
    if (typeof first === "string") {
        throw new KirimojiError("bad-argument", "the model is missing: give a model and a text, or the parts furigana gave");
    }
    const parts = Array.isArray(first) ? first : furigana(first, text, options);
    if (!parts.every((part) => typeof part?.text === "string")) {
        throw new KirimojiError("bad-argument", "each part is one that furigana gave, with its text");
    }
    return parts
        .map(({ text, reading }) => reading
        ? `<ruby>${escapeHtml(text)}<rp>(</rp><rt>${escapeHtml(reading)}</rt><rp>)</rp></ruby>`
        : escapeHtml(text))
        .join("");
}
