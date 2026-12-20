// Run with: node --experimental-strip-types src/flash/esptool.test.ts
import { Flasher, APP_OFFSET, FULL_OFFSET, NVS_OFFSET } from "./esptool.ts";
function assert(condition: unknown, message: string) {
    if (!condition) throw new Error(message);
}
for (const seed of [false, true]) {
    for (const full of [false, true]) {
        const flasher = new Flasher();
        let written: any;
        (flasher as any).loader = {
            writeFlash: async (options: any) => { written = options; },
        };
        const files = [{ address: full ? FULL_OFFSET : APP_OFFSET,
            data: new Uint8Array([0xe9]), label: "firmware" }];
        if (seed) files.push({ address: NVS_OFFSET,
            data: new Uint8Array([1]), label: "settings" });
        await flasher.flash({ files, onLog() {}, onProgress() {} });
        assert(files.length === (seed ? 2 : 1), "caller files unchanged");
        assert(written.fileArray.length === files.length + (full ? 0 : 1), "reset only for app image");
        if (!full) {
            const reset = written.fileArray.at(-1);
            assert(reset.address === 0xe000, "reset follows app and settings writes");
            assert(reset.data.length === 0x2000, "both OTA sectors cleared");
            assert(reset.data instanceof Uint8Array && reset.data.every((b: number) => b === 255), "selectors blank");
            assert(reset.address + reset.data.length === APP_OFFSET, "reset stops before app0");
        }
    }
}
console.log("flash smoke tests passed");
