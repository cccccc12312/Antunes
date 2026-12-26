const halfKana = "｡｢｣､･ｦｧｨｩｪｫｬｭｮｯｰｱｲｳｴｵｶｷｸｹｺｻｼｽｾｿﾀﾁﾂﾃﾄﾅﾆﾇﾈﾉﾊﾋﾌﾍﾎﾏﾐﾑﾒﾓﾔﾕﾖﾗﾘﾙﾚﾛﾜﾝ";
const fullKana = "。「」、・ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン";
const voiceable = "カキクケコサシスセソタチツテトハヒフヘホ";
export function normalize(input) {
    const at = new Int32Array(input.length + 1);
    let text = "";
    let size = 0;
    for (let i = 0; i < input.length; i++) {
        let code = input.charCodeAt(i);
        const from = i;
        if (code >= 0x21 && code <= 0x7e)
            code += 0xfee0;
        else if (code >= 0xff61 && code <= 0xff9d) {
            let c = fullKana[halfKana.indexOf(input[i])];
            const mark = input[i + 1];
            if (mark === "ﾞ" && (voiceable.includes(c) || c === "ウ")) {
                c = c === "ウ" ? "ヴ" : String.fromCharCode(c.charCodeAt(0) + 1);
                i++;
            }
            else if (mark === "ﾟ" && "ハヒフヘホ".includes(c)) {
                c = String.fromCharCode(c.charCodeAt(0) + 2);
                i++;
            }
            code = c.charCodeAt(0);
        }
        at[size++] = from;
        text += String.fromCharCode(code);
    }
    at[size] = input.length;
    return { text, at: at.subarray(0, size + 1) };
}
const mark = /^\p{M}$/u;
const blank = /^\s$/u;
/**
 * The text with every combining mark taken into the character before it: a voicing mark typed apart joins its kana, and
 * a variation selector or an accent with no single character of its own is set aside. A mark that follows nothing is
 * kept.
 */
export function compose(input) {
    const characters = [];
    const starts = [];
    let offset = 0;
    for (const c of input) {
        const before = characters[characters.length - 1];
        // The keycap's frame is a mark, and stays: without it 1️⃣ would be the figure 1.
        if (before !== undefined && !blank.test(before) && mark.test(c) && c !== "\u20E3") {
            const one = (before + c).normalize("NFC");
            if (one.length === before.length)
                characters[characters.length - 1] = one;
        }
        else {
            characters.push(c);
            starts.push(offset);
        }
        offset += c.length;
    }
    const text = characters.join("");
    const at = new Int32Array(text.length + 1);
    let size = 0;
    characters.forEach((c, i) => {
        for (let unit = 0; unit < c.length; unit++)
            at[size++] = starts[i] + unit;
    });
    at[size] = input.length;
    return { text, at };
}
