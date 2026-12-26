/** Katakana as hiragana; everything else as it is. */
export const hiragana = (text) => text.replace(/[ァ-ヶ]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0x60));
/** Hiragana as katakana; everything else as it is. */
export const katakana = (text) => text.replace(/[ぁ-ゖ]/g, (c) => String.fromCharCode(c.charCodeAt(0) + 0x60));
const kanaOnly = /^[ぁ-ゖァ-ヺー]+$/u;
/** Whether a word is written in kana alone, in either width. */
export const isKana = (text) => kanaOnly.test(text.normalize("NFKC"));
