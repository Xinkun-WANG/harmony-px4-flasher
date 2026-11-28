export const open: (fd: number, control: number, data: number, input: number, output: number) => Object;
export const read: (session: Object, length: number, timeoutMs: number) => Promise<Uint8Array>;
export const write: (session: Object, data: Uint8Array, timeoutMs: number) => Promise<number>;
export const close: (session: Object) => void;
export const diagnostics: (session: Object) => string;
export const decodeMetadataXz: (data: Uint8Array) => string;
