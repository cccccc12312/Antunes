import { KirimojiError } from "./error.js";
import { readModel } from "./model.js";
/**
 * Opens a model as the package ships it: the text of a model module, or the bytes of a `.bin.gz` file, compressed or
 * already decompressed by the server.
 *
 * @param data - The model module's text, or the file's bytes.
 * @returns The model, ready for `split`.
 * @example
 * ```ts
 * import { openModel, split } from "@johnmorrisdotca/kirimoji";
 * import data from "@johnmorrisdotca/kirimoji/models/m";
 *
 * const model = await openModel(data);
 * console.log(split(model, "本を読む").length); // 3
 * ```
 */
export async function openModel(data) {
    let bytes;
    if (typeof data === "string") {
        let binary;
        try {
            binary = atob(data);
        }
        catch {
            throw new KirimojiError("not-a-model", "not a model file: the text is not base64");
        }
        bytes = new Uint8Array(binary.length);
        for (let i = 0; i < binary.length; i++)
            bytes[i] = binary.charCodeAt(i);
    }
    else {
        if (typeof data?.byteLength !== "number") {
            throw new KirimojiError("bad-argument", "openModel takes a model module's text or a model file's bytes");
        }
        bytes = new Uint8Array(data);
    }
    if (bytes[0] === 0x1f && bytes[1] === 0x8b) {
        if (typeof DecompressionStream !== "function") {
            throw new KirimojiError("no-decompression", "no DecompressionStream here: give openModel the model decompressed");
        }
        const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
        try {
            bytes = new Uint8Array(await new Response(stream).arrayBuffer());
        }
        catch {
            throw new KirimojiError("model-cut-short", "the model's gzip data is cut short or damaged");
        }
    }
    return readModel(bytes);
}
