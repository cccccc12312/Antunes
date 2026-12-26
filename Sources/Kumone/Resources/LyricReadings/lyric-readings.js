// Shared between JavaScriptCore and WebView. Keep dictionaries lazy:
// Mandarin Chinese does not need pronunciation; Japanese, Korean, Cantonese, and Minnan do.
globalThis.lyricReadingPlan = function(lines, hint, forceYue) {
  const kana = /[ぁ-ゖァ-ヺｦ-ﾝ]/, hangul = /[가-힣]/, han = /[㐀-鿿]/;
  const sung = lines.filter(s => s.trim());
  const count = sung.filter(s => kana.test(s)).length;
  const japanese = /日语|日語|日文版|日本語|japanese|\bja(?:-JP)?\b/i.test(hint)
    || (count > 0 && (count >= 3 || count >= sung.length * .2));
  const cantonese = forceYue || /粤语|粵語|广东话|廣東話|cantonese|\byue\b|\bzh-HK\b/i.test(hint)
    || sung.some(s => /[嘅哋唔喺冇佢咗啲嚟噉嗰嘢嘥]|乜嘢|點解|点解|咁樣|咁样/.test(s));
  const minnan = !cantonese && (
    /闽南|閩南|台语|臺語|台語|台湾话|台灣話|福建话|福建話|hokkien|taiwanese|taigi|\bnan\b/i.test(hint)
    || sung.some(s => /[袂毋呣阮恁怹𣍐𠢕]|啥物|啥米|按怎|按呢|目屎|目睭|查某|查埔|歹势|歹勢|麦搁|麥擱|拢总|攏總|甲意|古锥|古錐|月娘|咱的|爱拼才会赢|愛拚才會贏/.test(s))
  );
  return lines.map(s => {
    if (/^\s*(作詞|作词|作曲|编曲|編曲|填詞|填词|制作人|製作人|混音|录音|錄音)\s*[:：]/.test(s)) return '';
    if (hangul.test(s)) return 'ko';
    if (kana.test(s)) return 'ja';
    if (!han.test(s)) return '';
    if (cantonese) return 'yue';
    if (minnan) return 'nan';
    if (japanese) return 'ja';
    return '';
  });
};
globalThis.lyricReading = function(text, language) {
  const result = language === 'ko' ? globalThis.romanizeKorean(text.normalize('NFC'))
    : language === 'yue' ? globalThis.ToJyutping.getJyutpingText(text)
    : language === 'nan' ? globalThis.toTailo(text) : '';
  return result.trim() === text.trim() ? '' : result.trim();
};
