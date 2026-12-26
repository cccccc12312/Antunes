// The one place where the everyday reading is chosen over the one the dictionary gives. UniDic reads formally
// (私 as わたくし) and gives a word the same neighbours whichever way it is read, so the costs of its neighbours
// cannot decide there. Chosen by going through the 500 commonest words that have more than one reading, and by what
// a word does in the company of others. Borders never change.
// A word, the reading the dictionary chose, and the one people say.
const spoken = {
    // The formal standard reading in place of the everyday one.
    私: ["ワタクシ", "ワタシ"],
    日本: ["ニッポン", "ニホン"],
    明日: ["アス", "アシタ"],
    明後日: ["ミョウゴニチ", "アサッテ"],
    今日: ["コンニチ", "キョウ"],
    他: ["タ", "ホカ"],
    抱く: ["イダク", "ダク"],
    志: ["ココロ", "ココロザシ"],
    表せ: ["ヒョウセ", "アラワセ"],
    有れ: ["ハベレ", "アレ"],
    臭う: ["クソウ", "ニオウ"],
    易し: ["ヤスシ", "ヤサシ"],
    不味: ["フミ", "マズ"],
    清め: ["スメ", "キヨメ"],
    数多: ["スウタ", "アマタ"],
    一重: ["イチエ", "ヒトエ"],
    瞬い: ["シバタタイ", "マタタイ"],
    出せ: ["デセ", "ダセ"],
    富士山: ["フジヤマ", "フジサン"],
    // 白髪 alone is grey hair.
    白髪: ["ハクハツ", "シラガ"],
    // Questions with a counter that the dictionary has as one word, read as something rarer.
    何人: ["ナニジン", "ナンニン"],
    何時: ["ナンドキ", "ナンジ"],
};
/** Pairs of a name and how it is read, each before 島. */
function islands(island, list) {
    const each = list.split(" ");
    const out = [];
    for (let i = 0; i < each.length; i += 2)
        out.push([each[i], "島", each[i + 1], island]);
    return out;
}
// The on readings of kanji that make a new word of two, such as 既読 きどく.
const on = Object.fromEntries("既キ 未ミ 再サイ 読ドク 書ショ 出シュツ 入ニュウ 送ソウ 消ショウ 選セン 投トウ 追ツイ 返ヘン 着チャク 発ハツ 買バイ 売バイ 聞ブン 開カイ 閉ヘイ"
    .split(" ")
    .map((pair) => [pair[0], pair.slice(1)]));
// Words for a person before 方 (かた), and for what one rides in or through before 空く (すく).
const pointed = /^(こちら|そちら|あちら|どちら|この|その|あの|どの)$/;
const people = /^(係|女|男|担当|受付|外国|お連れ|近所|地元)$/;
const crowded = /^(電車|バス|車内|店内|道|道路|車両|地下鉄|高速)$/;
const weather = /南下|寒波|上空|流れ込|予報|気圧|大陸|列島|北極|冬型|寒気が強/u;
// Words said another way only together: 一昨日 is おととい, この間 このあいだ.
const together = [
    ["一昨", "日", "オトト", "イ"],
    ["一昨", "年", "オトト", "シ"],
    ["他人", "事", "ヒト", "ゴト"],
    ["この", "間", "コノ", "アイダ"],
    ["一", "晩", "ヒト", "バン"],
    ["意気", "地", "イク", "ジ"],
    ["綿", "菓子", "ワタ", "ガシ"],
    ["数", "多", "アマ", "タ"],
    ["清水", "寺", "キヨミズ", "デラ"],
    ["浅草", "寺", "センソウ", "ジ"],
    ["嵐", "山", "アラシ", "ヤマ"],
    // The wards of Kyoto.
    ["上京", "区", "カミギョウ", "ク"],
    ["中京", "区", "ナカギョウ", "ク"],
    ["下京", "区", "シモギョウ", "ク"],
    ["古", "米", "コ", "マイ"],
    ["米", "油", "コメ", "アブラ"],
    ["神", "様", "カミ", "サマ"],
    ["神", "さま", "カミ", "サマ"],
    ["今", "年度", "コン", "ネンド"],
    ["数", "日", "スウ", "ジツ"],
    ["上", "半期", "カミ", "ハンキ"],
    ["町", "議会", "チョウ", "ギカイ"],
    ["村", "議会", "ソン", "ギカイ"],
    ["町", "村", "チョウ", "ソン"],
    ["単行", "本", "タンコウ", "ボン"],
    ["米", "子", "ヨナ", "ゴ"],
    ["子", "城", "ゴ", "ジョウ"],
    // Islands the dictionary has in two words: 島 is しま, じま or とう by the name.
    ...islands("シマ", "淡路 アワジ 屋久 ヤク 佐渡 サド 直 ナオ"),
    ...islands("ジマ", "桜 サクラ 宮 ミヤ 石垣 イシガキ 宮古 ミヤコ 久米 クメ 西表 イリオモテ 与那国 ヨナグニ 波照間 ハテルマ"),
    ...islands("ジマ", "八丈 ハチジョウ 三宅 ミヤケ 軍艦 グンカン 父 チチ 母 ハハ"),
    ...islands("トウ", "硫黄 イオウ 利尻 リシリ 礼文 レブン 択捉 エトロフ 国後 クナシリ 色丹 シコタン"),
];
// The last part of a compound, when it is a word of its own in the dictionary: what it says after a name or a noun.
const afterName = {
    川: [/^カワ$/, "ガワ"],
    橋: [/^ハシ$/, "バシ"],
    寺: [/^テラ$/, "ジ"],
};
// 中 is じゅう where it means all through, ちゅう where it means while or within.
const throughout = new Set("世界 今日 一晩 一生 体 身体 部屋 家 町 街 村 国 日本 学校 世間".split(" "));
// Those who do something are にん; people of a place or a kind are じん.
const doers = new Set("管理 料理 世話 商売 通行 代理 弁護 保証 使用 差出 受取 立会 案内 相続 支配 発起 当事 請負 奉公 苦労 病 悪 証 被告".split(" "));
const popular = new Set(["人気", "働き", "怠け"]);
const family = { 母: "カア", 父: "トウ", 兄: "ニイ", 姉: "ネエ" };
const horned = /^(鬼|牛|鹿|羊|山羊|雄牛|サイ)$/;
const instrument = /ピアノ|ギター|バイオリン|ヴァイオリン|オルガン|楽器|三味線|ベース/;
// What 何 is なん before; before particles such as を, が, も and か, and before most words, it is なに.
// Words that are voiced after another word in a compound, and not where they stand on their own: 靴箱 ばこ, 箱 はこ.
const alone = {
    箱: ["バコ", "ハコ"],
    橋: ["バシ", "ハシ"],
    川: ["ガワ", "カワ"],
    紙: ["ガミ", "カミ"],
    口: ["グチ", "クチ"],
    所: ["ドコロ", "トコロ"],
    時: ["ドキ", "トキ"],
    頃: ["ゴロ", "コロ"],
    鼻: ["バナ", "ハナ"],
    戸: ["ド", "ト"],
    手: ["デ", "テ"],
    心: ["ゴコロ", "ココロ"],
    城: ["ジョウ", "シロ"],
};
// 米 is ベイ where it means America and コメ where it means rice. Its neighbours' costs are the same either way, so
// what stands beside it and near it decides; with nothing to go by it is rice, as in everyday talk.
const nation = /^(米|英|仏|独|露|韓|中|伊|豪|加|印|蘭|日|朝|欧|ロ|台)$/;
const country = /^(米国|中国|韓国|北朝鮮|台湾|ロシア|ウクライナ|欧州|英国|フランス|ドイツ|イタリア|カナダ|メキシコ|オーストラリア|インド|イラン|イラク|イスラエル|キューバ|トルコ|ブラジル|フィリピン|ベトナム|英米)$/;
// Two short names the dictionary has as one word, such as 日韓.
const pair = /^(日|米|中)[米中韓英仏独露豪印台朝加伊欧]$/;
const named = (surface) => nation.test(surface) || pair.test(surface) || country.test(surface);
// What follows 米印 where it is America and India, and not the mark ※.
const talks = /^(両|関係|首脳|政府|間|外相|協定|原子力|貿易|合同|防衛)/;
// Nouns that make a word about rice: 米相場, 米農家. Before any other noun, 米 is the country: 米政府, 米大統領.
const riceNoun = /^(相場|価|価格|騒動|作り|作付|不足|農家|生産|消費|粒|びつ|俵|蔵|飯|油|酢|ぬか|糠|麹|こうじ|袋|代|穀|麦|料理|酒|菓子|離れ|余り|問屋|商|高騰|流通|在庫|味噌|屋|券|中心|大好き|産地|栽培|生産量|食|取引|どころ|収穫|輸入|輸出|作|自給)$/;
const america = /政府|大統領|政権|議会|首脳|高官|長官|国防|国務|ホワイトハウス|ワシントン|トランプ|バイデン|中国|ロシア|北朝鮮|イラン|イスラエル|ウクライナ|欧州|台湾|関税|制裁|協議|会談|首相|外相|外交|軍|合意|交渉|声明|表明|批判|反発|発表|利上げ|利下げ|金利|株価|安保|安全保障|同盟|核/u;
const rice = /炊|研|食べ|主食|飯|稲|水田|作付|作柄|作っ|作る|収穫|栽培|精米|玄米|白米|新米|おいし|美味|酒|餅|麦|野菜|粒|俵|味噌|農|価格|値|高騰|備蓄|品薄|不足|銘柄|キロ|[0-9０-９一二三四五]合/u;
/** Whether this 米 is America (true) or rice (false); undefined to leave it as the dictionary reads it. */
function isAmerica(words, i, near) {
    const word = words[i];
    const before = words[i - 1]?.end === word.start ? words[i - 1] : undefined;
    const after = words[i + 1]?.start === word.end ? words[i + 1] : undefined;
    const last = before?.surface ?? "";
    const next = after?.surface ?? "";
    const far = words[i - 2]?.surface ?? "";
    const then = words[i + 2]?.surface ?? "";
    if (last === "お")
        return false;
    if (last === "古")
        return undefined;
    if (named(last) || /^(対|訪|反|親|在|駐)$/.test(last))
        return true;
    if ((last === "・" || last === "と") && named(far) && next !== "を")
        return true;
    if ((next === "・" || next === "と") && named(then))
        return true;
    if ((last === "（" || last === "(") && (next === "）" || next === ")"))
        return true;
    // 仁多米 and 備蓄米 are rice the dictionary reads already; 一方米政府 is not.
    if (before && /^(名詞-(普通|固有)|接尾辞)/.test(before.pos) && !/^(一方|同日|現在|今回|当時|年|月|日|億|万|兆)$/.test(last)) {
        return riceNoun.test(next) && word.reading === "ベイ" ? false : undefined;
    }
    if (after) {
        if (riceNoun.test(next))
            return false;
        if (after.pos === "名詞-数詞")
            return /^(紙|社|州|大|機関|都市|軍)/.test(then);
        if (/^(名詞|接頭辞)/.test(after.pos) || /^(中|側|系|産|製|船|軍|艦|機|兵|紙|誌|社|国|「|『)$/.test(next))
            return true;
    }
    // おいしい米, とれた米 and 日本の米 are rice.
    if (before && (/^(形容詞|助動詞|動詞|連体詞)/.test(before.pos) || last === "の"))
        return false;
    if (next === "を")
        return /^(訪|批判|非難|けん制|牽制|念頭|刺激)/.test(then);
    const [country_, grain] = near();
    return country_ && !grain;
}
// Words that are voiced after these: 期待通り どおり, 夫婦喧嘩 げんか, 注意深い ぶかい.
const voiced = [
    [/^(期待|予定|予想|言葉|希望|指示|計画|定刻|例年|文字|額面)$/, /^通り$/, "トオ", "ドオ"],
    [/^(夫婦|親子|兄弟|口)$/, /^喧嘩$/, "ケン", "ゲン"],
    [/^雪$/, /^化粧$/, "ケ", "ゲ"],
    [/^(夕暮れ|食事|昼|会社|通勤)$/, /^時$/, "トキ", "ドキ"],
    [/^(時|昼|年|月|日)$/, /^頃$/, "コロ", "ゴロ"],
    [/^長$/, /^電話/, "デ", "デ"],
    [/^(冒険|勉強|話|お洒落|酒|女|男|子供)$/, /^好き/, "ス", "ズ"],
];
// Where 深い is said ぶかい; on its own it is ふかい.
const deeply = new Set("注意 欲 興味 疑い 情け 遠慮 用心 慎み 印象 感慨 意味".split(" "));
// What is hot to the mouth; a hard life or parting is つらい.
const taste = /食|料理|味|カレー|唐辛子|胡椒|スパイ|ラーメン|鍋|口|舌|酒|塩|スープ|わさび|キムチ|麻婆|大根/u;
// Verbs that 通っ belongs to 通る after, and not to 通う.
const passed = /試験|審査|予選|法案|選考|合格|検査|企画|前を|道を|中を/u;
// A verb in 〜い before だ or で belongs to a verb in 〜ぐ: 銃を担いだ かつい, ナイフを研いで とい.
const gaRow = { 担い: ["ニナイ", "カツイ"], 研い: ["ミガイ", "トイ"], 剥い: ["ムイ", "ハイ"] };
// Adjectives that are one kanji before すぎる and そう.
const adjectives = { 熱: ["ネツ", "アツ"], 苦: ["ク", "ニガ"], 美味: ["ビミ", "ウマ"] };
// Before 金, 会社, 者 and 物: a noun of kanji makes one word with them, and a word of time does not.
const kanjiNoun = /^[\p{sc=Han}々]{2,}$/u;
const timely = /^(毎.|今.|昨.|明日|先.|来.|午前|午後|最近|現在|当時|一方|結局)$/u;
const made = /(産|造|合|添加|出版|記念)$/;
const compounding = /^[\p{sc=Han}\p{sc=Katakana}A-Za-z々ー]+$/u;
const nan = /^(だ|で|の|と|です|でし|だろ|でしょ|じゃ|な|なん|なら|て|って|十|百|千|万|億|度|曜|番|名|倍|社|校|件|種|秒|週|通|組|丁目|キロ|メートル|センチ|グラム|パーセント|ページ|ドル|カ|ヵ|ヶ)/u;
const say = (word, reading) => {
    word.reading = reading;
    if (word.apart)
        delete word.apart;
};
// The first character of every word that a rule below changes or starts from. Most words have none, and are passed by.
const cared = new Set([
    ...Object.keys(spoken),
    ...together.map(([first]) => first),
    ...Object.keys(alone),
    ...Object.keys(gaRow),
    ...Object.keys(adjectives),
    ...Object.keys(family),
    ...Object.keys(afterName),
    ..."会韓仏印台米辛金深通不沿強物大山下恋家込何中人者入行今群額方市身体角最弾お腹小寒明開止声顔風朝間喧化時頃電好空日汁既未再",
].map((word) => word[0]));
// Clues looked for close to a word.
const hour = /まで|時間|開|閉/u;
const metals = /鉄|銀|銅|貴/u;
const metalThings = /延べ|指輪|メダル|像|塊/u;
const brow = /傷|汗|前髪|熱|こぶ|しわ|皺|さす|撫|なで/u;
const buys = /買|仕入れ/u;
// How many characters each side of a word a clue may stand.
const near = 100;
/** Looks for a clue close to a word. Places must be asked in the order of the text. */
function clues(input) {
    // Each clue is looked for once in the whole text, and each place in it passed over once.
    const found = new Map();
    return (clue, from, to) => {
        let all = found.get(clue);
        if (!all) {
            const places = [];
            for (const match of input.matchAll(new RegExp(clue, "gu")))
                places.push([match.index, match.index + match[0].length]);
            all = { places, next: 0 };
            found.set(clue, all);
        }
        while (all.next < all.places.length && all.places[all.next][0] < from)
            all.next++;
        const first = all.places[all.next];
        return !!first && first[1] <= to;
    };
}
/** Puts the everyday reading on the words of one text. */
export function everyday(input, words) {
    // Made at the first clue asked for: most texts ask for none.
    let looked;
    const found = (clue, from, to) => {
        looked ??= clues(input);
        return looked(clue, from, to);
    };
    const around = (clue, at) => found(clue, at - near, at + near);
    for (let i = 0; i < words.length; i++) {
        const word = words[i];
        if (!cared.has(word.surface[0]))
            continue;
        const before = words[i - 1]?.end === word.start ? words[i - 1] : undefined;
        const after = words[i + 1]?.start === word.end ? words[i + 1] : undefined;
        const second = words[i + 2];
        const { surface, reading } = word;
        const next = after?.surface ?? "";
        const last = before?.surface ?? "";
        const usual = spoken[surface];
        // その他 is そのた, and 今日では こんにちでは.
        const kept = (surface === "他" && last === "その") || (surface === "今日" && next === "で" && second?.surface === "は");
        if (usual && reading === usual[0] && !kept)
            say(word, usual[1]);
        // 何時も and 何時か are いつも and いつか; 何時まで and 何時ですか ask the hour.
        if (surface === "何時") {
            if (next === "も" || next === "か")
                say(word, "イツ");
            else if (/^(まで|です|ごろ|頃)$/.test(next) || (next === "から" && around(hour, word.start)))
                say(word, "ナンジ");
        }
        // Said voiced after any noun: 時間通り どおり, 睡眠不足 ぶそく, 我慢強い づよい, 通り沿い ぞい.
        if (before?.pos.startsWith("名詞") && !word.counted) {
            if (surface === "通り" && reading === "トオリ")
                say(word, "ドオリ");
            if (surface === "不足" && reading === "フソク")
                say(word, "ブソク");
            if (surface === "沿い" && reading === "ソイ")
                say(word, "ゾイ");
            if (surface.startsWith("強") && reading.startsWith("ツヨ"))
                say(word, `ヅ${reading.slice(1)}`);
        }
        if (surface === "物" && reading === "ブツ" && /^(洗濯|忘れ|落とし|贈り|乗り|漬け)$/.test(last))
            say(word, "モノ");
        // 大怪我 and 大掃除 are おお.
        if (surface === "大" && reading === "ダイ" && /^(怪我|掃除|喧嘩|騒ぎ|雨|声|勢)/.test(next))
            say(word, "オオ");
        // 富士山 and エベレスト山 are さん.
        if (surface === "山" && reading === "ヤマ" && (last === "富士" || /^[\p{sc=Katakana}ー]{3,}$/u.test(last))) {
            say(word, "サン");
        }
        if (surface === "下" && reading === "カ" && last.endsWith("番"))
            say(word, "シタ");
        if (surface === "恋" && reading === "コ")
            say(word, "コイ");
        // 溶かし込む and 縫い込む are こむ.
        if (surface.startsWith("込") && reading.startsWith("ゴ") && before?.pos.startsWith("動詞")) {
            say(word, `コ${reading.slice(1)}`);
        }
        if (surface === "家" && last === "お" && (reading === "イエ" || reading === "カ"))
            say(word, "ウチ");
        const past = gaRow[surface];
        if (past && reading === past[0] && /^(だ|で)/.test(next))
            say(word, past[1]);
        const felt = adjectives[surface];
        if (felt && reading === felt[0] && /^(すぎ|過ぎ|そう)/.test(next))
            say(word, felt[1]);
        // らちが明かない is あかない.
        if (surface === "明か" && next === "ない")
            say(word, "アカ");
        // 開けられる is あける; 道が開けた is ひらける.
        if (surface.startsWith("開け") && reading.startsWith("ヒラケ") && last !== "が")
            say(word, `ア${reading.slice(2)}`);
        // 一つ下 is した.
        if (surface === "下" && reading === "モト" && last === "つ")
            say(word, "シタ");
        // 雨が止めば is やめば, from 止む.
        if (surface === "止め" && next === "ば")
            say(word, "ヤメ");
        const free = !before?.pos.startsWith("名詞");
        if (surface === "声" && reading === "セイ" && free)
            say(word, "コエ");
        if (surface === "顔" && reading === "ガン" && free)
            say(word, "カオ");
        // 風 on its own is the wind, かぜ; こんな風に is ふう.
        if (surface === "風" && reading === "フウ" && (!before || /^(助詞|補助記号)/.test(before.pos))) {
            if (!(next === "に" && /^(な|の|いう)$/.test(last)))
                say(word, "カゼ");
        }
        // A dynasty after its name is ちょう.
        if (surface === "朝" && reading === "アサ" && before && /^[\p{sc=Katakana}ー]+$/u.test(last))
            say(word, "チョウ");
        if (surface === "間" && (reading === "マ" || reading === "アイダ")) {
            if (next === "も")
                say(word, "マ");
            else if (before?.pos.startsWith("動詞") && /^(に|、|は)$/.test(next))
                say(word, "アイダ");
        }
        // 辛い food is からい; a hard time is つらい.
        if (surface.startsWith("辛") && /^(ツラ|カラ)/.test(reading)) {
            say(word, `${around(taste, word.start) ? "カラ" : "ツラ"}${reading.slice(2)}`);
        }
        // 金 alone is money, かね; the metal is きん, and きむ only somebody's name.
        if (surface === "金" && /^(キム|キン|カネ)$/.test(reading) && !/^(さん|氏|君)$/.test(next)) {
            const metal = next === "は" ? around(metals, word.start) : next === "の" && around(metalThings, word.start);
            say(word, metal ? "キン" : "カネ");
        }
        // 保険金 is きん, 子会社 がいしゃ, 有力者 しゃ and 水産物 ぶつ.
        if (before && /^(名詞|形状詞)/.test(before.pos) && !timely.test(last)) {
            if (kanjiNoun.test(last)) {
                if (surface === "金" && word.reading === "カネ")
                    say(word, "キン");
                if (surface === "者" && reading === "モノ" && /^(有力|健常|優秀|適任)$/.test(last))
                    say(word, "シャ");
                if (surface === "物" && reading === "モノ" && made.test(last) && last !== "土産")
                    say(word, "ブツ");
            }
            if (surface === "会社" && reading === "カイシャ" && !before.pos.endsWith("数詞") && compounding.test(last))
                say(word, "ガイシャ");
        }
        // The short names of countries: 韓 is かん and 仏 ふつ, and 日ロ begins にち.
        if (surface === "韓" && reading === "ハン" && !/^(さん|氏|君|くん|ちゃん)$/.test(next))
            say(word, "カン");
        if (surface === "仏" && reading === "ブツ" && before && named(last))
            say(word, "フツ");
        if (surface === "日" && (next === "ロ" || (next === "・" && second?.surface === "ロ")))
            say(word, "ニチ");
        if (surface === "印" && reading === "シルシ" && /^(と|や|・)$/.test(last) && named(words[i - 2]?.surface ?? ""))
            say(word, "イン");
        if (surface === "米印" && talks.test(next))
            say(word, "ベイイン");
        if (surface === "台" && reading === "ダイ" && last === "米")
            say(word, "タイ");
        // 仏 alone is a Buddha, ほとけ; it is France by what says 米 is America.
        if (surface === "仏" && reading === "フツ") {
            const french = !/^(様|さま|さん)$/.test(next) &&
                (/^(料理|菓子|酒|輸出|輸入)$/.test(next) || isAmerica(words, i, () => [around(america, word.start), false]) === true);
            if (!french)
                say(word, "ホトケ");
        }
        // 米子 is the city, unless somebody is called it.
        if (surface === "米子" && reading === "ヨネコ" && !/^(さん|ちゃん|氏|君|くん|様|さま|先生)$/.test(next)) {
            say(word, "ヨナゴ");
        }
        if (surface === "米" && (/^(ベイ|コメ|マイ)$/.test(reading) || (reading === "ヨネ" && named(last)))) {
            const is = isAmerica(words, i, () => [around(america, word.start), around(rice, word.start)]);
            if (is !== undefined)
                say(word, is ? "ベイ" : "コメ");
        }
        const bare = alone[surface];
        const attached = before && /^(名詞|動詞|形状詞|接頭辞|形容詞)/.test(before.pos);
        if (bare && reading === bare[0] && !attached && !(surface === "城" && last === "子"))
            say(word, bare[1]);
        for (const [first, then, plain, sounded] of voiced) {
            if (before && first.test(last) && then.test(surface) && reading.startsWith(plain)) {
                say(word, `${sounded}${reading.slice(plain.length)}`);
            }
        }
        if (surface.startsWith("深") && reading.startsWith("ブカ") && !deeply.has(last) && !deeply.has(words[i - 2]?.surface ?? "")) {
            say(word, `フ${reading.slice(1)}`);
        }
        for (const [one, two, first, rest] of together) {
            if (surface === one && after && next === two) {
                say(word, first);
                say(after, rest);
            }
        }
        // In the family, 母さん is かあさん and 兄ちゃん にいちゃん, not はは and あに.
        const kin = family[surface];
        if (kin && /^(さん|ちゃん|様)$/.test(next))
            say(word, kin);
        if (surface === "何" && reading === "ナン" && after && !after.counted && !nan.test(next))
            say(word, "ナニ");
        // 何 at the end of what is said asks "what?": なに.
        if (surface === "何" && reading === "ナン" && (!after || after.pos.startsWith("補助記号")))
            say(word, "ナニ");
        if (surface === "中" && before && (reading === "チュウ" || reading === "ナカ")) {
            // 一日中 and 一年中, but 午前中 and 三日中.
            if (throughout.has(last) || (/^(日|年|晩)$/.test(last) && words[i - 2]?.surface === "一")) {
                say(word, "ジュウ");
                if (last === "今日")
                    say(before, "キョウ");
            }
        }
        // 中国人 is じん, 料理人 にん; a number before 人 has had its say already.
        if (surface === "人" && reading === "ニン" && before?.pos.startsWith("名詞-") && !word.counted) {
            if (!doers.has(last) && before.pos !== "名詞-数詞" && last !== "何")
                say(word, "ジン");
        }
        if (surface === "者" && popular.has(last))
            say(word, "モノ");
        // 気に入る is いる.
        if (surface.startsWith("入") && reading.startsWith("ハイ") && last === "に" && words[i - 2]?.surface === "気") {
            say(word, `イ${reading.slice(2)}`);
        }
        // 行った is いった; おこなった takes what is done: 調査を行った.
        if (surface.startsWith("行っ") && reading === "オコナッ" && last !== "を" && last !== "が")
            say(word, "イッ");
        if (surface.startsWith("通っ") && reading === "カヨッ" && found(passed, word.start - near, word.start))
            say(word, "トオッ");
        // 今 before a noun is こん only in the words the dictionary has whole.
        if (surface === "今" && reading === "コン" && !/^(度|回|期|般|後|年度)/.test(next))
            say(word, "イマ");
        if (surface === "家" && reading === "カ" && (!before || last === "中" || /^(助詞|補助記号)/.test(before.pos))) {
            say(word, "イエ");
        }
        if (surface === "群" && reading === "グン" && last === "の")
            say(word, "ムレ");
        if (surface === "額" && reading === "ガク" && around(brow, word.start))
            say(word, "ヒタイ");
        const tail = afterName[surface];
        if (tail && before?.pos === "名詞-固有名詞" && tail[0].test(reading))
            say(word, tail[1]);
        // 記念日 and 誕生日 are び; 買い物 is もの.
        if (before?.pos.startsWith("名詞-普通名詞") && [...last].length > 1) {
            if (surface === "日" && (reading === "ニチ" || reading === "ヒ") && !word.counted)
                say(word, "ビ");
        }
        // けんちん汁 and 粕汁 are じる; 味噌汁 stays しる.
        if (surface === "汁" && reading === "シル" && /^(けんちん|粕|かす|のっぺい)$/.test(last))
            say(word, "ジル");
        if (surface === "物" && reading === "ブツ" && before?.pos.startsWith("動詞"))
            say(word, "モノ");
        // 方: ほう for a side or a choice (行った方がいい), かた for a person (あの方は).
        // 既読 and 未読 are read by their on readings.
        if (/^[既未再]$/.test(surface) && after && Object.hasOwn(on, next)) {
            say(word, on[surface]);
            say(after, on[next]);
        }
        // 方 after a word that points at someone is かた, unless it points the way or compares: こちらの方へ, その方がいい.
        const whom = pointed.test(last) || (last === "の" && (people.test(words[i - 2]?.surface ?? "") || pointed.test(words[i - 2]?.surface ?? "")));
        if (surface === "方" && (reading === "カタ" || reading === "ホウ") && whom) {
            const then = second?.surface ?? "";
            const way = next === "へ" || (next === "が" && !/^(来|いら|お|参)/.test(then)) || (next === "に" && /^(行|進|向|曲)/.test(then));
            say(word, way ? "ホウ" : "カタ");
            continue;
        }
        // あっという間 and いつの間にか are ま; その間 あいだ.
        if (surface === "間" && (reading === "アイダ" || reading === "マ")) {
            if (last === "いう" || last === "ぬ" || (last === "の" && words[i - 2]?.surface === "いつ"))
                say(word, "マ");
            else if (last === "その")
                say(word, "アイダ");
        }
        // A train or a road that empties is すく; a seat is あく.
        if (surface.startsWith("空") && reading.startsWith("ア") && /^(が|は)$/.test(last) && crowded.test(words[i - 2]?.surface ?? "")) {
            say(word, `ス${reading.slice(1)}`);
        }
        // Cold air over a country is かんき.
        if (surface === "寒気" && reading === "サムケ" && second?.base !== "する" && around(weather, word.start))
            say(word, "カンキ");
        // 話し方 and 扱い方 are かた: how a thing is done.
        const stem = surface === "方" && before?.pos.startsWith("動詞") && last !== before.base && !/[ただ]$/.test(last);
        if (stem)
            say(word, "カタ");
        else if (surface === "方" && (reading === "カタ" || reading === "ホウ") && before) {
            const described = /^(動詞|形容詞|助動詞)/.test(before.pos) || last === "の";
            if (described && /^(が|に|へ)$/.test(next))
                say(word, "ホウ");
            else if (last === "の" && /^(です|でし)/.test(next))
                say(word, "カタ");
            else if (/^(この|その|あの|どの)$/.test(last) && /^(は|も|と|です|を)$/.test(next))
                say(word, "カタ");
        }
        // A market one goes to is いちば; a market in money or in trade is しじょう.
        if (surface === "市場" && reading === "シジョウ") {
            const buying = next === "に" && around(buys, word.start);
            if (/^(で|へ|まで)$/.test(next) || /^(魚|朝|青物)$/.test(last) || buying)
                say(word, "イチバ");
        }
        // 体中 is からだじゅう.
        if (surface === "体" && after?.surface === "中")
            say(word, "カラダ");
        // The body one washes is からだ; 身体検査 keeps しんたい.
        if (surface === "身体" && reading === "シンタイ" && (!after || after.pos.startsWith("助詞")))
            say(word, "カラダ");
        // An animal's 角 is its horn.
        if (surface === "角" && last === "の" && horned.test(words[i - 2]?.surface ?? ""))
            say(word, "ツノ");
        // 最中 one eats is a もなか.
        if (surface === "最中" && next === "を" && second?.surface.startsWith("食"))
            say(word, "モナカ");
        // 弾く is to play where an instrument is named, はじく otherwise.
        if (surface.startsWith("弾") && reading.startsWith("ハジ") && around(instrument, word.start))
            say(word, `ヒ${reading.slice(2)}`);
        // Idioms: お腹が空く is すく, not あく; 寒気がする is さむけ; 大人気ない is おとなげない.
        if (/^(お腹|腹|小腹)$/.test(surface) && /^(が|も)$/.test(next) && second?.surface.startsWith("空")) {
            if (second.reading.startsWith("ア"))
                say(second, `ス${second.reading.slice(1)}`);
        }
        if (/^(お腹|腹|小腹)$/.test(last) && surface.startsWith("空") && reading.startsWith("ア"))
            say(word, `ス${reading.slice(1)}`);
        if (surface === "寒気" && next === "が" && second?.base === "する")
            say(word, "サムケ");
        if (surface === "大" && next === "人気" && after && /^(無い|ない)$/.test(second?.base ?? "")) {
            say(word, "オトナ");
            say(after, "ゲ");
        }
    }
    return words;
}
