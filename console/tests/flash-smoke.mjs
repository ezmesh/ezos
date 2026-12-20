// Run from console/: node tests/flash-smoke.mjs
import { build } from 'esbuild';
import assert from 'node:assert/strict';

const result = await build({
    entryPoints: ['src/ui/app.ts'], bundle: true, write: false, format: 'esm',
    plugins: [{ name: 'browser-stubs', setup(b) {
        b.onResolve({ filter: /^(\.\/steps|\.\/dom|\.\.\/flash\/manifest|\.\.\/flash\/esptool)$/ }, a => ({ path: a.path, namespace: 'stub' }));
        b.onLoad({ filter: /.*/, namespace: 'stub' }, a => ({ contents:
            a.path.endsWith('/steps') ? `export const renderCompat = () => null; export { renderCompat as renderRelease, renderCompat as renderVariant, renderCompat as renderWizard, renderCompat as renderFlash, renderCompat as renderDone };` :
            a.path.endsWith('/dom') ? `export const mount = () => {};` :
            a.path.endsWith('/manifest') ? `export class ManifestError extends Error {} export const fetchAndVerifyManifest = async () => ({ bin_url: 'app', full_bin_url: 'full' }); export const verifySha256 = async () => {};` :
            `export const FULL_OFFSET=0, APP_OFFSET=0x10000, NVS_OFFSET=0x9000;
             export const downloadBinary = async url => new Uint8Array(url === 'full' ? 0x20000 : 0x10000);
             export class Flasher { async connect() { return {chip:'mock'}; } async flash(opts) { globalThis.writes.push(opts); } async hardReset() {} async disconnect() {} }`
        }));
    }}],
});
const { App } = await import('data:text/javascript;base64,' + Buffer.from(result.outputFiles[0].text).toString('base64'));
const controls = new Map();
const control = id => { if (!controls.has(id)) controls.set(id, { addEventListener(event, fn) { this[event] = fn; } }); return controls.get(id); };
const appRadio = { value: 'app', checked: true, addEventListener(event, fn) { this[event] = fn; } };
const root = { querySelector: control, querySelectorAll: () => [appRadio], scrollIntoView() {} };
const app = new App(root);
app.state.release = {};
app.state.images = { manifestUrl: 'manifest', sigUrl: 'sig', fullSize: 0x20000 };
// Exercise the real change handlers and navigation, with rendering stubbed.
app.state.step = 'variant';
app.render();
appRadio.change();
assert.equal(app.state.seedPrefs, false);
assert.equal(app.state.eraseAll, false);
control('#btn-next').click();
assert.equal(app.state.step, 'flash');
control('#btn-back').click();
assert.equal(app.state.step, 'variant');
control('#btn-back').click();
control('#btn-next').click();
assert.equal(app.state.seedPrefs, false);
appRadio.value = 'full';
appRadio.change();
control('#chk-seed').change({ target: { checked: true } });
control('#btn-next').click();
assert.equal(app.state.step, 'wizard');
control('#btn-back').click();
appRadio.value = 'app';
appRadio.change();
control('#btn-next').click();
assert.equal(app.state.step, 'flash');
assert.equal(app.state.seedPrefs, false);

for (const variant of ['app', 'full']) for (const seedPrefs of [false, true]) for (const eraseAll of [false, true]) {
    globalThis.writes = [];
    Object.assign(app.state, { variant, seedPrefs, eraseAll });
    await app.runFlash();
    assert.equal(globalThis.writes.length, 1, app.flashUi.error ?? 'flash called');
    const write = globalThis.writes[0];
    const ranges = write.files.map(f => [f.address, f.address + f.data.length]);
    assert.equal(write.eraseAll, variant === 'full' && eraseAll);
    assert.deepEqual(ranges, variant === 'app' ? [[0x10000, 0x20000]] : seedPrefs ? [[0, 0x20000], [0x9000, 0xe000]] : [[0, 0x20000]]);
    console.log('ok:', variant, { seedPrefs, eraseAll }, ranges);
}
