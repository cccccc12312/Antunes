import { KirimojiError } from "./error.js";
const names = {
    名詞: "noun",
    "名詞-固有名詞": "proper noun",
    "名詞-数詞": "number",
    代名詞: "pronoun",
    形状詞: "adjectival noun",
    連体詞: "determiner",
    副詞: "adverb",
    接続詞: "conjunction",
    感動詞: "interjection",
    動詞: "verb",
    形容詞: "adjective",
    助動詞: "auxiliary",
    助詞: "particle",
    接頭辞: "prefix",
    接尾辞: "suffix",
    記号: "symbol",
    補助記号: "mark",
    空白: "space",
};
const named = (pos) => (Object.hasOwn(names, pos) ? names[pos] : undefined);
/**
 * The English name of a part of speech: noun, proper noun, particle, verb and so on.
 *
 * @param pos - A word's `pos`, as UniDic names it: 名詞-固有名詞.
 * @param language - `"en"` (the default) for English, `"ja"` for the dictionary's own name, unchanged.
 * @returns The name, or `pos` itself when it has none.
 * @example
 * ```ts
 * import { posName } from "@johnmorrisdotca/kirimoji";
 *
 * console.log(posName("名詞-固有名詞"), posName("助詞-格助詞")); // proper noun particle
 * ```
 */
export const posName = (pos, language = "en") => {
    if (typeof pos !== "string")
        throw new KirimojiError("bad-argument", "a part of speech is a string, as a word's pos");
    if (language !== "en" && language !== "ja")
        throw new KirimojiError("bad-argument", 'a language is "en" or "ja"');
    return language === "ja" ? pos : (named(pos) ?? named(pos.split("-")[0]) ?? pos);
};
