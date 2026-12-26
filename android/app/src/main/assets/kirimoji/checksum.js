const littleEndian = new Uint8Array(new Uint16Array([1]).buffer)[0] === 1;
const prime = 16777619;
/**
 * A 32-bit sum of the bytes, read as little-endian words on every machine. Four chains of FNV-1a run side by side,
 * which a processor does at once; a changed word always changes its chain.
 */
export function checksum(bytes) {
    const count = bytes.length >>> 2;
    let words;
    if (littleEndian) {
        const aligned = bytes.byteOffset % 4 === 0 ? bytes : new Uint8Array(bytes);
        words = new Uint32Array(aligned.buffer, aligned.byteOffset, count);
    }
    else {
        const view = new DataView(bytes.buffer, bytes.byteOffset);
        words = Uint32Array.from({ length: count }, (_, i) => view.getUint32(4 * i, true));
    }
    let a = 1;
    let b = 2;
    let c = 3;
    let d = 4;
    let i = 0;
    for (; i + 3 < count; i += 4) {
        a = Math.imul(a ^ words[i], prime);
        b = Math.imul(b ^ words[i + 1], prime);
        c = Math.imul(c ^ words[i + 2], prime);
        d = Math.imul(d ^ words[i + 3], prime);
    }
    for (let at = 4 * i; at < bytes.length; at++)
        a = Math.imul(a ^ bytes[at], prime);
    return (a ^ ((b << 8) | (b >>> 24)) ^ ((c << 16) | (c >>> 16)) ^ ((d << 24) | (d >>> 8))) >>> 0;
}
