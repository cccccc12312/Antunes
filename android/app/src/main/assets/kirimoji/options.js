import { KirimojiError } from "./error.js";
/** The options given, or none; anything that is no object of options is refused. */
export function optionsOf(options) {
    if (options === undefined)
        return {};
    if (typeof options !== "object" || options === null || Array.isArray(options)) {
        throw new KirimojiError("bad-argument", 'options are an object, as { units: "long" } or { script: "latin" }');
    }
    return options;
}
