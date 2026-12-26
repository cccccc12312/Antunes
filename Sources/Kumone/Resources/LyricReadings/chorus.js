// Last resort when neither catalogue has timing. Input/output units are ms.
// Require a repeated, varied passage, not an isolated hook or repeated vocal.
globalThis.estimateLyricChorus = function(texts, times, duration) {
  if (texts.length < 6 || texts.length > 2000 || texts.length !== times.length) return [];
  const rows = [];
  texts.forEach((text, i) => {
    const at = times[i];
    const key = text.normalize('NFKC').toLowerCase().replace(/[\s\p{P}\p{S}]+/gu, '');
    if (key && at >= 0 && (!duration || at < duration)) rows.push({key, at});
  });
  const groups = new Map();
  for (let i = 0; i < rows.length; i++) {
    const start = rows[i].at, unique = new Set();
    let key = '';
    for (let j = i; j < Math.min(i + 12, rows.length); j++) {
      if (j > i && rows[j].at - rows[j-1].at > 11500) break;
      const line = rows[j];
      unique.add(line.key);
      key += '\n' + line.key;
      const end = Math.min(rows[j+1]?.at ?? Infinity, line.at + 6000, duration || Infinity);
      if (end - start > 55000) break;
      if (unique.size < 3 || key.length < 15 || line.at - start < 5000 || end - start < 8000) continue;
      if (!groups.has(key)) groups.set(key, {size:j-i+1, segments:[]});
      const list = groups.get(key).segments, last = list[list.length-1];
      if (!last || (start >= last.endTime && start-last.startTime >= 18000))
        list.push({startTime:start, endTime:end});
    }
  }
  let best = [], score = 0;
  for (const {size, segments} of groups.values()) {
    if (segments.length < 2) continue;
    const value = size * (segments.length - 1);
    if (value > score) { best = segments; score = value; }
  }
  return best;
};
