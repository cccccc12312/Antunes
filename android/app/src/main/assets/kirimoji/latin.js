// Kana in Latin letters, by the Hepburn system as it is commonly written today.
const table = {};
const rows = [
    ["あいうえお", "a i u e o"],
    ["かきくけこ", "ka ki ku ke ko"],
    ["がぎぐげご", "ga gi gu ge go"],
    ["さしすせそ", "sa shi su se so"],
    ["ざじずぜぞ", "za ji zu ze zo"],
    ["たちつてと", "ta chi tsu te to"],
    ["だぢづでど", "da ji zu de do"],
    ["なにぬねの", "na ni nu ne no"],
    ["はひふへほ", "ha hi fu he ho"],
    ["ばびぶべぼ", "ba bi bu be bo"],
    ["ぱぴぷぺぽ", "pa pi pu pe po"],
    ["まみむめも", "ma mi mu me mo"],
    ["やゆよ", "ya yu yo"],
    ["らりるれろ", "ra ri ru re ro"],
    ["わゐゑを", "wa i e o"],
    ["ぁぃぅぇぉゃゅょゎ", "a i u e o ya yu yo wa"],
    ["ゔゕゖ", "vu ka ke"],
];
for (const [kana, latin] of rows) {
    for (const [i, sound] of latin.split(" ").entries())
        table[kana[i]] = sound;
}
// Two kana said as one: きゃ kya, しゃ sha, and the sounds of borrowed words.
for (const c of "きぎにひびぴみり") {
    const head = table[c].slice(0, -1);
    Object.assign(table, { [`${c}ゃ`]: `${head}ya`, [`${c}ゅ`]: `${head}yu`, [`${c}ょ`]: `${head}yo` });
    table[`${c}ぇ`] = `${head}ye`;
}
for (const [c, head] of [["し", "sh"], ["じ", "j"], ["ち", "ch"], ["ぢ", "j"]]) {
    Object.assign(table, { [`${c}ゃ`]: `${head}a`, [`${c}ゅ`]: `${head}u`, [`${c}ょ`]: `${head}o`, [`${c}ぇ`]: `${head}e` });
}
for (const [c, head] of [["ふ", "f"], ["ゔ", "v"], ["つ", "ts"]]) {
    Object.assign(table, { [`${c}ぁ`]: `${head}a`, [`${c}ぃ`]: `${head}i`, [`${c}ぇ`]: `${head}e`, [`${c}ぉ`]: `${head}o` });
}
Object.assign(table, {
    てぃ: "ti",
    でぃ: "di",
    とぅ: "tu",
    どぅ: "du",
    でゅ: "dyu",
    てゅ: "tyu",
    ふゅ: "fyu",
    うぃ: "wi",
    うぇ: "we",
    うぉ: "wo",
    いぇ: "ye",
});
const macron = { a: "ā", i: "ī", u: "ū", e: "ē", o: "ō" };
// The vowel that, written after a syllable ending in the first, makes it long: おう and おお are ō. えい and いい
// stay as written, as Hepburn has them.
const lengthens = { a: "あ", u: "う", e: "え", o: "うお" };
/**
 * One word, or several joined, in Latin letters. `apart` holds the offsets in `kana` where a long vowel must not be
 * made of what stands on both sides.
 */
export function toLatin(kana, apart = new Set()) {
    // The last sound is held apart: cutting the end off a long string takes as long as the string.
    let out = "";
    let last = "";
    let double = false;
    for (let i = 0; i < kana.length; i++) {
        const c = kana[i];
        if (c === "っ") {
            double = true;
            continue;
        }
        const vowel = last.slice(-1);
        if (c === "ー" || (!apart.has(i) && lengthens[vowel]?.includes(c))) {
            if (macron[vowel])
                last = last.slice(0, -1) + macron[vowel];
            continue;
        }
        if (c === "ん") {
            // n' before a vowel or y, so that こんや (kon'ya) is not こにゃ (konya).
            const next = table[kana[i + 1]];
            out += last;
            last = next && /^[aiueoy]/.test(next) ? "n'" : "n";
            continue;
        }
        const pair = table[kana.slice(i, i + 2)];
        let sound = pair && i + 1 < kana.length ? pair : table[c];
        if (pair && i + 1 < kana.length)
            i++;
        sound ??= c;
        // っ doubles the consonant that follows; before ch it is t: まっちゃ is matcha.
        out += last;
        if (double && /^[^aiueon]/.test(sound))
            out += sound.startsWith("ch") ? "t" : sound[0];
        double = false;
        last = sound;
    }
    return out + last;
}
