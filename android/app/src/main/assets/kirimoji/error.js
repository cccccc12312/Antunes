/**
 * Every error this package raises itself.
 *
 * @param code - What went wrong, as a short fixed word.
 * @param message - What went wrong, for a person; "kirimoji: " is put before it.
 *
 * @example
 * ```ts
 * import { KirimojiError, readModel } from "@johnmorrisdotca/kirimoji";
 *
 * try {
 *   readModel(new Uint8Array(10));
 * } catch (error) {
 *   console.log(error instanceof KirimojiError && error.code); // not-a-model
 * }
 * ```
 */
export class KirimojiError extends Error {
    code;
    constructor(code, message) {
        super(`kirimoji: ${message}`);
        this.name = "KirimojiError";
        this.code = code;
    }
}
