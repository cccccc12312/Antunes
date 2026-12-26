import { checksum } from "./checksum.js";
import { KirimojiError } from "./error.js";
import { katakana } from "./kana.js";
const costStep = 64;
const sectionCount = 13;
const format = 2;
/** The header of a model file, after making sure the file is one, is for this version, is all there and is unchanged. */
function readHeader(bytes, decoder) {
    const other = () => new KirimojiError("not-a-model", "not a model file this version reads");
    const cut = () => new KirimojiError("model-cut-short", "the model file is cut short or has been added to");
    if (bytes.length < 5 || bytes[4] !== "{".charCodeAt(0))
        throw other();
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const length = view.getUint32(0, true);
    if (4 + length > bytes.length)
        throw cut();
    let header;
    try {
        header = JSON.parse(decoder.decode(bytes.subarray(4, 4 + length)));
    }
    catch {
        throw other();
    }
    if (header.format > format) {
        throw new KirimojiError("model-newer", "this model was made by a newer version: update the package");
    }
    if (header.format !== format || header.sections?.length !== sectionCount)
        throw other();
    // After the sections come four bytes: the sum of everything before them.
    const end = header.sections.reduce((sum, one) => sum + one, 4 + length);
    if (end + 4 !== bytes.length)
        throw cut();
    if (checksum(bytes.subarray(0, end)) !== view.getUint32(end, true)) {
        throw new KirimojiError("model-damaged", "the model file has changed since it was made: get it again");
    }
    return { header, length };
}
/** The inside of a model, after making sure it is one. */
export function dictionaryOf(model) {
    if (typeof model !== "object" || model === null || !("trie" in model)) {
        throw new KirimojiError("bad-argument", "the model comes from openModel or readModel");
    }
    return model;
}
/**
 * Reads a model file that is already decompressed, at once.
 *
 * @param bytes - The model file, decompressed.
 * @returns The model, ready for `split`.
 * @example
 * ```ts
 * import { openModel, readModel } from "@johnmorrisdotca/kirimoji";
 * import data from "@johnmorrisdotca/kirimoji/models/m";
 *
 * const model = await openModel(data);
 * // readModel takes the bytes themselves, as Node gives them after gunzipSync.
 * console.log(typeof readModel, model.words > 100000); // function true
 * ```
 */
export function readModel(bytes) {
    if (!(bytes instanceof Uint8Array) && !ArrayBuffer.isView(bytes)) {
        throw new KirimojiError("bad-argument", "readModel takes the bytes of a model file");
    }
    const decoder = new TextDecoder();
    const { header, length } = readHeader(bytes, decoder);
    let at = 4 + length;
    const sections = header.sections.map((size) => {
        const section = bytes.subarray(at, at + size);
        at += size;
        return section;
    });
    const [matrix, shared, added, surfaceBytes, previousBytes, nextBytes, costBytes, kind, readingKind] = sections;
    const [readingBytes, baseKind, baseCut, baseBytes] = sections.slice(9);
    const { words } = header;
    const joined = (joinedBytes) => {
        const count = joinedBytes.length / 2;
        const out = new Int16Array(count);
        for (let i = 0; i < count; i++)
            out[i] = joinedBytes[i] | (joinedBytes[count + i] << 8);
        return out;
    };
    const scaled = (values) => {
        for (let i = 0; i < values.length; i++)
            values[i] = values[i] * costStep;
        return values;
    };
    const readings = decoder.decode(readingBytes).split("\n");
    const bases = decoder.decode(baseBytes).split("\n");
    const readingAt = new Uint32Array(words);
    const baseAt = new Uint32Array(words);
    for (let i = 0, r = 0, b = 0; i < words; i++) {
        if (readingKind[i] === 2)
            readingAt[i] = r++;
        if (baseKind[i] === 1)
            baseAt[i] = b++;
    }
    const unknown = new Map();
    for (const [category, previous, next, cost, pos] of header.unknown) {
        const list = unknown.get(category) ?? [];
        list.push({ previous, next, cost: cost * costStep, kind: pos });
        unknown.set(category, list);
    }
    const dictionary = {
        words,
        costs: scaled(joined(matrix)),
        nextCount: header.nextCount,
        pos: header.pos,
        unknown,
        previous: new Uint16Array(joined(previousBytes).buffer),
        next: new Uint16Array(joined(nextBytes).buffer),
        cost: scaled(joined(costBytes)),
        // A copy, not a view: a Node Buffer's slice would keep the whole file in memory.
        kind: new Uint8Array(kind),
        trie: buildTrie(shared, added, decoder.decode(surfaceBytes)),
        reading: (word, surface) => {
            if (readingKind[word] === 0)
                return "";
            if (readingKind[word] === 2)
                return readings[readingAt[word]];
            return katakana(surface);
        },
        base: (word, surface) => baseKind[word] === 0
            ? surface
            : surface.slice(0, surface.length - baseCut[baseAt[word]]) +
                bases[baseAt[word]],
    };
    return dictionary;
}
/** The rows come sorted by surface, so one pass gives the nodes in preorder; a second lays out the children. */
function buildTrie(shared, added, surfaces) {
    const limit = surfaces.length + 1;
    const code = new Uint16Array(limit);
    const firstWord = new Uint32Array(limit);
    const wordCount = new Uint8Array(limit);
    const child = new Int32Array(limit).fill(-1);
    const lastChild = new Int32Array(limit).fill(-1);
    const sibling = new Int32Array(limit).fill(-1);
    const path = [0];
    let nodes = 1;
    let at = 0;
    for (let row = 0; row < shared.length; row++) {
        const keep = shared[row];
        const more = added[row];
        path.length = keep + 1;
        for (let i = 0; i < more; i++) {
            const parent = path[path.length - 1];
            const node = nodes++;
            code[node] = surfaces.charCodeAt(at++);
            const last = lastChild[parent];
            if (last < 0)
                child[parent] = node;
            else
                sibling[last] = node;
            lastChild[parent] = node;
            path.push(node);
        }
        const end = path[path.length - 1];
        if (wordCount[end] === 0)
            firstWord[end] = row;
        if (wordCount[end] < 255)
            wordCount[end] = wordCount[end] + 1;
    }
    const out = {
        code: new Uint16Array(nodes),
        firstChild: new Uint32Array(nodes),
        childCount: new Uint16Array(nodes),
        firstWord: new Uint32Array(nodes),
        wordCount: new Uint8Array(nodes),
        start: new Uint32Array(65536),
    };
    const queue = new Int32Array(nodes);
    let tail = 1;
    for (let head = 0; head < nodes; head++) {
        const node = queue[head];
        out.code[head] = code[node];
        out.firstWord[head] = firstWord[node];
        out.wordCount[head] = wordCount[node];
        out.firstChild[head] = tail;
        for (let c = child[node]; c >= 0; c = sibling[c])
            queue[tail++] = c;
        out.childCount[head] = tail - out.firstChild[head];
    }
    for (let i = 1; i <= out.childCount[0]; i++)
        out.start[out.code[i]] = i;
    return out;
}
