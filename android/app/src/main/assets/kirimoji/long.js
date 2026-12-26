import { isNumber } from "./numbers.js";
// The dictionary's words are short units: 図書館 is 図書 and 館, 日本人 日本 and 人. A long word is what stands around a
// noun taken with it: a prefix before and suffixes after, and the nouns of one kanji that end a compound, as 機 in 洗濯機
// does. Other nouns side by side stay two: nothing here knows which pairs are one word, or how such a pair is voiced
// (うで時計 is うでどけい). Those the dictionary has whole, such as 本棚, are one word already.
// What is said after a word and is no part of it: forms of address, plurals and "each", "for", "together".
const apart = new Set("さん ちゃん くん 君 様 氏 殿 たち ら 達 ども 等 ごと 毎 向け 付き 同士".split(" "));
// Prefixes that make a phrase and no word: politeness, "the number", "about", "each", "the next".
const loose = new Set("お ご 御 第 約 各 翌 全".split(" "));
// Nouns of one kanji that close a compound and are read the same there: 洗濯機, 郵便局, 遊園地.
const closing = new Set("機器局地室場店屋車券証書料費代品員長社部課団隊党派界型式率量額法論科業税権案図表剤材網線省庁館院署園庫語");
// Place endings stay apart from the name, as maps and address forms have them: 東京 都.
const places = /^[都道府県市区町村郡駅]$/;
function joins(before, word) {
    if (before.end !== word.start || isNumber(before.surface) || isNumber(word.surface) || before.counted)
        return false;
    if (before.pos === "接頭辞")
        return !loose.has(before.surface) && /^(名詞|形状詞|動詞|形容詞|接尾辞)/.test(word.pos);
    // 体中 and 一日中 end in じゅう, which is nothing but a part of the word before.
    const closes = closing.has(word.surface) || (word.surface === "中" && word.reading === "ジュウ");
    if (!/^(名詞-(普通名詞|固有名詞)|接尾辞-名詞的|形状詞)/.test(before.pos))
        return false;
    if (!word.pos.startsWith("接尾辞-") && !(closes && word.pos === "名詞-普通名詞"))
        return false;
    return !apart.has(word.surface) && !(before.pos === "名詞-固有名詞" && places.test(word.surface));
}
/** The part of speech of a joined word: what its last part makes it. */
function posOf(first, last) {
    if (last.pos.startsWith("接尾辞-形状詞"))
        return "形状詞-一般";
    if (last.pos.startsWith("接尾辞-形容詞"))
        return "形容詞-一般";
    if (last.pos.startsWith("接尾辞-動詞"))
        return "動詞-一般";
    if (last.pos.startsWith("接尾辞"))
        return "名詞-普通名詞";
    return first.pos === "接頭辞" ? last.pos : "名詞-普通名詞";
}
function join(input, parts) {
    const first = parts[0];
    const last = parts[parts.length - 1];
    let reading = "";
    const offsets = [];
    for (const part of parts) {
        for (const offset of part.apart ?? [])
            offsets.push(reading.length + offset);
        reading += part.reading;
    }
    const surface = input.slice(first.start, last.end);
    const word = {
        surface,
        start: first.start,
        end: last.end,
        reading: parts.every((part) => part.reading) ? reading : "",
        base: surface.slice(0, surface.length - last.surface.length) + last.base,
        pos: posOf(first, last),
        known: parts.every((part) => part.known),
    };
    if (offsets.length > 0 && word.reading)
        word.apart = offsets;
    return word;
}
/** The words with prefixes and suffixes taken into the word they belong to. */
export function joinLong(input, words) {
    const out = [];
    for (let i = 0; i < words.length; i++) {
        let end = i + 1;
        while (end < words.length && joins(words[end - 1], words[end]))
            end++;
        out.push(end === i + 1 ? words[i] : join(input, words.slice(i, end)));
        i = end - 1;
    }
    return out;
}
