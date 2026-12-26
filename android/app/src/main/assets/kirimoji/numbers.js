// Numbers and what they count are read by rule: the sounds at the join change (一本 is イッポン, 三本 サンボン), and a
// dictionary of short words cannot say so. Words keep their borders, and each gets its part of the reading; the one
// change to the words is that the digits of one number become one word.
const digits = /^[0-9０-９]+(?:[,.，．][0-9０-９]+)*$/u;
const kanjiNumber = /^[〇一二三四五六七八九十百千万億兆]+$/u;
// A circle typed for 〇 between or after kanji digits, and two counts side by side, such as 一、二 (one or two).
const circle = /^[○◯]$/u;
// A number and what it counts that is also someone's name: 三本 is さんぼん until the words say it is a person.
const countedName = /^([一二三四五六七八九十]+)(本|枚|冊|匹|杯|個|台|回|件)$/u;
const addressed = /^(さん|氏|君|くん|ちゃん|様|さま|先生|家|町|村|市|郡|区|駅)$/;
const eitherOf = /^([一二三四五六七八九十0-9０-９]+)、([一二三四五六七八九十0-9０-９]+)$/u;
const one = ["ゼロ", "イチ", "ニ", "サン", "ヨン", "ゴ", "ロク", "ナナ", "ハチ", "キュウ"];
const kanjiDigit = "〇一二三四五六七八九";
const places = { 十: "ジュウ", 百: "ヒャク", 千: "セン", 万: "マン", 億: "オク", 兆: "チョウ" };
// A place word changes after some digits, and changes them: 六百 is ロッピャク.
const joins = {
    百: { サン: ["サン", "ビャク"], ロク: ["ロッ", "ピャク"], ハチ: ["ハッ", "ピャク"] },
    千: { イチ: ["イッ", "セン"], サン: ["サン", "ゼン"], ハチ: ["ハッ", "セン"] },
    兆: { イチ: ["イッ", "チョウ"], ハチ: ["ハッ", "チョウ"], ジュウ: ["ジュッ", "チョウ"] },
};
/** The reading of each character of a number written in kanji, with the sound changes between them. */
function readKanji(text) {
    const out = [];
    for (let i = 0; i < text.length; i++) {
        const c = text[i];
        const digit = kanjiDigit.indexOf(c);
        if (digit >= 0) {
            out.push(one[digit]);
            continue;
        }
        let place = places[c];
        const changed = joins[c]?.[out[i - 1] ?? ""];
        if (changed)
            [out[i - 1], place] = changed;
        out.push(place);
    }
    return out;
}
const spell = (written) => [...written.normalize("NFKC")].map((d) => one[Number(d)] ?? "").join("");
/** Whether kanji digits are places of one number: with a 〇 among them, four or more, or a year. */
function positional(written, after) {
    if (written.length < 2 || [...written].some((c) => !kanjiDigit.includes(c)))
        return false;
    return written.includes("〇") || written.length > 3 || (written.length > 2 && !!after?.startsWith("年"));
}
/** A number written in digits, as it is said: 1,500 is センゴヒャク, 3.5 サンテンゴ. */
function readDigits(written) {
    const plain = written.normalize("NFKC").replace(/,/g, "");
    const [whole = "", ...rest] = plain.split(".");
    let out = "";
    // Codes and telephone numbers, which start with 0 or are very long, are said digit by digit.
    if (whole.length > 16 || (whole.length > 1 && whole.startsWith("0")))
        out = spell(whole);
    else if (/^0$/.test(whole))
        out = "ゼロ";
    else {
        let kanji = "";
        const padded = whole.padStart(16, "0");
        for (const [i, unit] of [..."兆億万 "].entries()) {
            const group = padded.slice(i * 4, i * 4 + 4);
            if (group === "0000")
                continue;
            for (const [j, d] of [...group].entries()) {
                const place = ["千", "百", "十", ""][j];
                if (d === "0")
                    continue;
                // 十, 百 and 千 are said without イチ.
                kanji += d === "1" && place ? place : kanjiDigit[Number(d)] + place;
            }
            kanji += unit.trim();
        }
        out = readKanji(kanji).join("");
    }
    for (const part of rest)
        out += `テン${spell(part)}`;
    return out;
}
// Last sounds, by name: 1, 6, 8, 10 and 100.
const hk = "1 6 8 10 100";
const s = "1 8 10";
// Counters of the Chinese kind whose sound does not change, only the number's: 一周 is いっしゅう, 六曲 ろっきょく.
const plain = (stop, list) => Object.fromEntries(list.split(" ").map((pair) => [pair.split(":")[0], { reading: pair.split(":")[1], stop }]));
const counters = {
    ...plain(hk, "期:キ 機:キ 基:キ 曲:キョク 局:キョク 巻:カン 館:カン 艦:カン 貫:カン 校:コウ 港:コウ 項:コウ 戸:コ 県:ケン 区:ク " +
        "級:キュウ 球:キュウ 句:ク 画:カク 脚:キャク 拠点:キョテン カ国:カコク か国:カコク ヶ国:カコク ヵ国:カコク " +
        "カ所:カショ か所:カショ ヶ所:カショ ヵ所:カショ 箇所:カショ カ年:カネン か年:カネン ヶ年:カネン カ条:カジョウ か条:カジョウ ヶ条:カジョウ " +
        "項目:コウモク 科目:カモク 区画:クカク 区間:クカン 局面:キョクメン 系統:ケイトウ 機種:キシュ 回忌:カイキ"),
    ...plain(s, "周:シュウ 周年:シュウネン 周忌:シュウキ 社:シャ 首:シュ 種:シュ 種類:シュルイ 州:シュウ 章:ショウ 勝:ショウ " +
        "床:ショウ 症:ショウ 食:ショク 親等:シントウ 審:シン 戦:セン 線:セン 選:セン 席:セキ 隻:セキ 節:セツ 世紀:セイキ " +
        "世帯:セタイ 作:サク 層:ソウ 艘:ソウ 双:ソウ セット:セット サイクル:サイクル 丁目:チョウメ 着:チャク " +
        "店:テン 等:トウ 棟:トウ 通:ツウ 滴:テキ 車線:シャセン 種目:シュモク 周目:シュウメ"),
    敗: { reading: "ハイ", stop: hk, half: ["パイ", "1 3 6 8 10 100"] },
    波: { reading: "ハ", stop: hk, half: ["パ", "1 3 6 8 10 100"] },
    班: { reading: "ハン", stop: hk, half: ["パン", "1 3 6 8 10 100"] },
    版: { reading: "ハン", stop: hk, half: ["パン", "1 3 6 8 10 100"] },
    編: { reading: "ヘン", stop: hk, half: ["ペン", "1 3 6 8 10 100"] },
    篇: { reading: "ヘン", stop: hk, half: ["ペン", "1 3 6 8 10 100"] },
    遍: { reading: "ヘン", stop: hk, half: ["ペン", "1 6 8 10 100"], voiced: ["ベン", "3"] },
    票: { reading: "ヒョウ", stop: hk, half: ["ピョウ", "1 6 8 10 100"], voiced: ["ビョウ", "3 1000 10000"] },
    俵: { reading: "ヒョウ", stop: hk, half: ["ピョウ", "1 6 8 10 100"], voiced: ["ビョウ", "3 1000 10000"] },
    品: { reading: "ヒン", stop: hk, half: ["ピン", "1 3 6 8 10 100"] },
    筆: { reading: "ヒツ", stop: hk, half: ["ピツ", "1 6 8 10 100"] },
    拍: { reading: "ハク", stop: hk, half: ["パク", "1 3 4 6 8 10 100"] },
    本: { reading: "ホン", stop: hk, half: ["ポン", "1 6 8 10 100"], voiced: ["ボン", "3 1000 10000"] },
    匹: { reading: "ヒキ", stop: hk, half: ["ピキ", "1 6 8 10 100"], voiced: ["ビキ", "3 1000 10000"] },
    杯: { reading: "ハイ", stop: hk, half: ["パイ", "1 6 8 10 100"], voiced: ["バイ", "3 1000 10000"] },
    分: { reading: "フン", stop: hk, half: ["プン", "1 3 4 6 8 10 100"] },
    個: { reading: "コ", stop: hk },
    回: { reading: "カイ", stop: hk },
    階: { reading: "カイ", stop: hk, voiced: ["ガイ", "3"] },
    軒: { reading: "ケン", stop: hk, voiced: ["ゲン", "3 1000"] },
    件: { reading: "ケン", stop: hk },
    ヶ月: { reading: "カゲツ", stop: hk },
    か月: { reading: "カゲツ", stop: hk },
    カ月: { reading: "カゲツ", stop: hk },
    足: { reading: "ソク", stop: s, voiced: ["ゾク", "3 1000"] },
    冊: { reading: "サツ", stop: s },
    歳: { reading: "サイ", stop: s },
    才: { reading: "サイ", stop: s },
    点: { reading: "テン", stop: s },
    週: { reading: "シュウ", stop: s },
    週間: { reading: "シュウカン", stop: s },
    頭: { reading: "トウ", stop: s },
    発: { reading: "ハツ", stop: hk, half: ["パツ", "1 3 4 6 8 10 100"] },
    泊: { reading: "ハク", stop: hk, half: ["パク", "1 3 4 6 8 10 100"] },
    歩: { reading: "ホ", stop: hk, half: ["ポ", "1 3 4 6 8 10 100"] },
    缶: { reading: "カン", stop: hk },
    キロ: { reading: "キロ", stop: hk },
    キロメートル: { reading: "キロメートル", stop: hk },
    センチ: { reading: "センチ", stop: s },
    パーセント: { reading: "パーセント", stop: s },
    "%": { reading: "パーセント", stop: s },
    "％": { reading: "パーセント", stop: s },
    ポイント: { reading: "ポイント", stop: s },
    ページ: { reading: "ページ", stop: s },
    トン: { reading: "トン", stop: s },
    秒: { reading: "ビョウ" },
    枚: { reading: "マイ" },
    台: { reading: "ダイ" },
    番: { reading: "バン" },
    円: { reading: "エン", four: "ヨ" },
    年: { reading: "ネン", four: "ヨ" },
    人: { reading: "ニン", four: "ヨ" },
    時: { reading: "ジ", four: "ヨ", seven: "シチ", nine: "ク" },
    時間: { reading: "ジカン", four: "ヨ", nine: "ク" },
    月: { reading: "ガツ", four: "シ", seven: "シチ", nine: "ク" },
};
// The days of the month, and the counts of days, that are said in the old way.
const days = {
    2: "フツ",
    3: "ミッ",
    4: "ヨッ",
    5: "イツ",
    6: "ムイ",
    7: "ナノ",
    8: "ヨウ",
    9: "ココノ",
    10: "トオ",
    20: "ハツ",
};
const things = ["", "ヒト", "フタ", "ミッ", "ヨッ", "イツ", "ムッ", "ナナ", "ヤッ", "ココノ"];
const stopped = { チ: "ッ", ク: "ッ", ウ: "ッ" };
function numberValue(written) {
    const plain = written.normalize("NFKC").replace(/,/g, "");
    if (/^[0-9.]+$/.test(plain))
        return Number(plain);
    let total = 0;
    let group = 0;
    let digit = 0;
    for (const c of plain) {
        const d = kanjiDigit.indexOf(c);
        if (d >= 0)
            digit = digit * 10 + d;
        else if (c === "十" || c === "百" || c === "千") {
            group += (digit || 1) * (c === "十" ? 10 : c === "百" ? 100 : 1000);
            digit = 0;
        }
        else {
            total += (group + digit || 1) * (c === "万" ? 1e4 : c === "億" ? 1e8 : 1e12);
            group = 0;
            digit = 0;
        }
    }
    return total + group + digit;
}
/** The name the tables give the last sound of a number: 16 ends in 6, 30 in 10, 300 in 100. */
function ending(value) {
    if (!Number.isInteger(value))
        return "";
    for (const place of [10000, 1000, 100, 10]) {
        if (value % (place * 10) === 0)
            continue;
        if (value % place === 0)
            return String(place);
    }
    return String(value % 10);
}
/** Changes the last of a number's readings, and the counter's, for each other. */
function join(readings, value, counter, surface) {
    const form = counters[surface];
    const last = ending(value);
    const has = (list) => !!list && list.split(" ").includes(last);
    let tail = readings[readings.length - 1];
    if (last === "4" && form.four)
        tail = tail.replace(/ヨン$/, form.four);
    if (last === "7" && form.seven)
        tail = tail.replace(/ナナ$/, form.seven);
    if (last === "9" && form.nine)
        tail = tail.replace(/キュウ$/, form.nine);
    if (has(form.stop))
        tail = tail.replace(/.$/u, (c) => stopped[c] ?? c);
    readings[readings.length - 1] = tail;
    counter.reading = has(form.half?.[1])
        ? form.half[0]
        : has(form.voiced?.[1])
            ? form.voiced[0]
            : form.reading;
}
/** Whether a word is a number, in digits or in kanji. */
export const isNumber = (surface) => digits.test(surface) || kanjiNumber.test(surface);
/** Whether a word counts what a number before it says: 本, 人, 日. */
export const isCounter = (surface) => Object.hasOwn(counters, surface) || surface === "日" || surface === "日間" || surface === "つ" || surface === "切れ";
/** Joins the digits of one number into one word, and reads numbers and their counters. */
export function readNumbers(input, words) {
    const out = [];
    // The last word of digits, kept so that a long number is not tested again at each of its digits.
    let figure;
    for (const word of words) {
        const last = out[out.length - 1];
        // A point or comma joins only when digits are on both sides of it.
        if (last && last.end === word.start && digits.test(word.surface)) {
            if (last === figure) {
                extend(last, word, input);
                continue;
            }
            const before = out[out.length - 2];
            if (/^[,.，．]$/u.test(last.surface) && before && before === figure && before.end === last.start) {
                out.pop();
                extend(before, word, input);
                continue;
            }
        }
        out.push(word);
        if (digits.test(word.surface))
            figure = word;
    }
    // From the end, so that each word is looked at with what follows it already cut. The list is made anew: cutting it in
    // place would move all the words after each cut.
    const turned = [];
    for (let i = out.length - 1; i >= 0; i--) {
        const word = out[i];
        const either = eitherOf.exec(word.surface);
        const counted = word.pos === "名詞-固有名詞" && !addressed.test(turned[turned.length - 1]?.surface ?? "") && countedName.exec(word.surface);
        if (either)
            turned.push(...cut(word, [either[1], "、", either[2]]).reverse());
        else if (counted) {
            const [number, counter] = cut(word, [counted[1], counted[2]]);
            number.pos = "名詞-数詞";
            counter.pos = "接尾辞-名詞的";
            turned.push(counter, number);
        }
        else
            turned.push(word);
    }
    turned.reverse();
    const circles = [];
    for (let i = 1; i < turned.length; i++) {
        const word = turned[i];
        const before = turned[i - 1];
        if (circle.test(word.surface) && before.end === word.start && kanjiNumber.test(before.surface)) {
            // Read as 〇; the surface goes back to what was typed below.
            word.surface = word.base = "〇";
            circles.push(word);
        }
    }
    const whole = joinPositional(input, turned, circles);
    for (let i = 0; i < whole.length; i++) {
        const first = whole[i];
        // 日 after a day of the week is ビ: 木曜日.
        if (first.surface === "日" && whole[i - 1]?.surface.endsWith("曜"))
            first.reading = "ビ";
        let inDigits = digits.test(first.surface);
        // 何 before a counter is なん, and changes it as さん does: 何本 is なんぼん.
        if (first.surface === "何") {
            const next = whole[i + 1];
            if (next && next.start === first.end && isCounter(next.surface)) {
                first.reading = "ナン";
                next.counted = true;
                if (next.surface === "日")
                    next.reading = "ニチ";
                else if (Object.hasOwn(counters, next.surface))
                    join([first.reading], 3, next, next.surface);
            }
            continue;
        }
        if (!inDigits && !kanjiNumber.test(first.surface))
            continue;
        let [end, written] = inDigits ? [i + 1, first.surface] : kanjiRun(whole, i);
        // A run written figure by figure is one word by now, and is read as the same digits would be.
        if (!inDigits && positional(written, whole[end]?.surface)) {
            written = [...written].map((c) => kanjiDigit.indexOf(c)).join("");
            inDigits = true;
        }
        const number = whole.slice(i, end);
        let readings;
        const after = `${whole[end]?.surface ?? ""}${whole[end + 1]?.surface ?? ""}`;
        // A room's number is said figure by figure, with マル for nought: 三〇五号室.
        if (inDigits && written.length > 2 && after.startsWith("号室"))
            readings = [spell(written).replaceAll("ゼロ", "マル")];
        else if (inDigits)
            readings = [readDigits(written)];
        else {
            const each = readKanji(written);
            let at = 0;
            readings = number.map((word) => {
                const from = at;
                at += word.surface.length;
                return each.slice(from, at).join("");
            });
        }
        const value = numberValue(written);
        const next = whole[end];
        const counter = next && next.start === number[number.length - 1].end ? next : undefined;
        if (counter && isCounter(counter.surface))
            counter.counted = true;
        const tail = readings.length - 1;
        if (counter?.surface === "日" || counter?.surface === "日間") {
            const month = whole[i - 1]?.surface === "月";
            const old = value === 1 && month && counter.surface === "日" ? "ツイタ" : days[value];
            if (old) {
                readings = readings.map((_, n) => (n === 0 ? old : ""));
                counter.reading = value === 1 ? "チ" : `カ${counter.surface === "日間" ? "カン" : ""}`;
            }
            else {
                // 十四日 and 二十四日 end in よっか; the others end in にち.
                const fourth = value === 14 || value === 24;
                if (fourth)
                    readings[tail] = readings[tail].replace(/ヨン$/, "ヨッ");
                if (value % 10 === 7)
                    readings[tail] = readings[tail].replace(/ナナ$/, "シチ");
                if (value % 10 === 9)
                    readings[tail] = readings[tail].replace(/キュウ$/, "ク");
                counter.reading = `${fourth ? "カ" : "ニチ"}${counter.surface === "日間" ? "カン" : ""}`;
            }
        }
        else if (counter?.surface === "人" && (value === 1 || value === 2) && whole[end + 1]?.surface !== "者") {
            readings = [value === 1 ? "ヒト" : "フタ"];
            counter.reading = "リ";
        }
        else if ((counter?.surface === "つ" && value <= 9 && value >= 1) || (counter?.surface === "切れ" && value <= 2)) {
            readings = [things[value]];
        }
        else if (counter && (counter.surface === "歳" || counter.surface === "才") && value === 20) {
            readings = readings.map((_, n) => (n === 0 ? "ハタ" : ""));
            counter.reading = "チ";
        }
        else if (counter && Object.hasOwn(counters, counter.surface)) {
            join(readings, value, counter, counter.surface);
            // 3分の2 is さんぶんのに, a part and no minute.
            const then = whole[end + 1];
            if (counter.surface === "分" && then?.surface === "の" && isNumber(whole[end + 2]?.surface ?? "")) {
                readings[tail] = readings[tail]?.replace(/ッ$/, "ジュウ");
                counter.reading = "ブン";
            }
        }
        number.forEach((word, n) => {
            word.reading = readings[n];
        });
        i = end - 1;
    }
    for (const word of circles)
        word.surface = input.slice(word.start, word.end);
    return whole;
}
/** The end of the run of kanji numbers, side by side, that starts at `start`, and what the run says. */
function kanjiRun(words, start) {
    let end = start + 1;
    let written = words[start].surface;
    while (end < words.length) {
        const next = words[end];
        if (next.start !== words[end - 1].end || !kanjiNumber.test(next.surface))
            break;
        written += next.surface;
        end++;
    }
    return [end, written];
}
/**
 * 二〇二六 and 一九九五 are written figure by figure, like digits: each such run becomes one word. The list is made anew, so
 * that a text of many numbers is gone through once.
 */
function joinPositional(input, words, circles) {
    const out = [];
    for (let i = 0; i < words.length; i++) {
        const first = words[i];
        out.push(first);
        if (!kanjiNumber.test(first.surface))
            continue;
        const [end, written] = kanjiRun(words, i);
        if (end - i > 1 && positional(written, words[end]?.surface)) {
            for (let k = i + 1; k < end; k++)
                extend(first, words[k], input);
            // A ○ stays 〇 until the number has been read; then the surface goes back to what was typed.
            if (first.surface !== written) {
                first.surface = written;
                circles.push(first);
            }
        }
        else
            for (let k = i + 1; k < end; k++)
                out.push(words[k]);
        i = end - 1;
    }
    return out;
}
function extend(word, next, input) {
    word.end = next.end;
    word.surface = input.slice(word.start, word.end);
    word.base = word.surface;
    word.known = word.known && next.known;
}
/** One word as several, in the order of its parts; their readings are left to the rules that follow. */
function cut(word, parts) {
    let start = word.start;
    return parts.map((surface) => {
        const pos = surface === "、" ? "補助記号-読点" : word.pos;
        const piece = { ...word, start, end: start + surface.length, surface, base: surface, pos, reading: "" };
        start = piece.end;
        return piece;
    });
}
