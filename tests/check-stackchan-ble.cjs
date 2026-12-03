// Isolated BLE framing & protocol verification for StackChanBleProtocol.ets
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const tsCandidates = [
  process.env.TYPESCRIPT_MODULE,
  process.env.DEVECO_HOME && path.join(process.env.DEVECO_HOME, 'tools/ohpm/node_modules/typescript'),
  'C:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript',
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript'
].filter(Boolean);
const tsPath = tsCandidates.find(p => fs.existsSync(p)) || tsCandidates[0];
const ts = require(tsPath);

const srcPath = path.resolve(__dirname, '../entry/src/main/ets/model/StackChanBleProtocol.ets');
const source = fs.readFileSync(srcPath, 'utf-8');
const transpiled = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
}).outputText;

const mod = { exports: {} };
vm.runInNewContext(transpiled, { exports: mod.exports, module: mod, Uint8Array, Math, Error });
const proto = mod.exports;

// 1. Small single-frame CTRL message roundtrip
{
  const input = new Uint8Array(Buffer.from('{"ctrl":"hello_ble"}', 'utf-8'));
  const frames = proto.encodeBleFrames(input, true, 7, 247);
  assert.equal(frames.length, 1);
  assert.equal(frames[0][0], proto.BLE_FLAG_START | proto.BLE_FLAG_END | proto.BLE_FLAG_CTRL);
  assert.equal(frames[0][1], 7);
  const asm = new proto.BleFrameAssembler();
  const res = asm.feed(frames[0]);
  assert.ok(res);
  assert.equal(res.isCtrl, true);
  assert.equal(Buffer.from(res.payload).toString('utf-8'), '{"ctrl":"hello_ble"}');
}

// 2. Multi-frame photo_chunk (~3.5KB) at default MTU 23 and negotiated MTU 247
for (const mtu of [23, 128, 247]) {
  const bigObj = { type: 'photo_chunk', id: 'cmd_abc', seq: 0, total: 3, data: 'A'.repeat(1400) };
  const jsonStr = JSON.stringify(bigObj);
  const input = new Uint8Array(Buffer.from(jsonStr, 'utf-8'));
  const frames = proto.encodeBleFrames(input, false, 42, mtu);
  assert.ok(frames.length >= (mtu === 23 ? 100 : 6));

  const asm = new proto.BleFrameAssembler();
  let decoded = null;
  for (let i = 0; i < frames.length; i++) {
    const out = asm.feed(frames[i]);
    if (i < frames.length - 1) {
      assert.equal(out, null);
    } else {
      decoded = out;
    }
  }
  assert.ok(decoded);
  assert.equal(decoded.isCtrl, false);
  assert.equal(Buffer.from(decoded.payload).toString('utf-8'), jsonStr);
}

// 3. Out-of-order / corrupted packet cleanly resets assembler without crashing
{
  const input = new Uint8Array(Buffer.from('{"type":"telemetry","battery_pct":88}', 'utf-8'));
  const frames = proto.encodeBleFrames(input, false, 9, 23);
  assert.ok(frames.length >= 2);
  const asm = new proto.BleFrameAssembler();
  assert.equal(asm.feed(frames[1]), null); // missing START
  // Subsequent valid message succeeds cleanly
  let res = null;
  for (const f of frames) { res = asm.feed(f); }
  assert.ok(res);
  assert.equal(Buffer.from(res.payload).toString('utf-8'), '{"type":"telemetry","battery_pct":88}');
}

// 4. bytesToHex & normalizeUuid
assert.equal(proto.bytesToHex(new Uint8Array([0x00, 0xab, 0x0f, 0xff])), '00ab0fff');
assert.equal(proto.normalizeUuid(' 7C540001-9A6E-4C2B-8F1D-000000000001 '), proto.STACKCHAN_BLE_SERVICE_UUID);

console.log('check-stackchan-ble: all assertions passed!');
