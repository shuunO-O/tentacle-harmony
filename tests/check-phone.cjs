// Synthetic OS and network only. Never connects to a phone, Push Kit, or backend.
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
const root = path.resolve(__dirname, '../entry/src/main/ets');
let checks = 0;
async function check(name, fn) { await fn(); checks++; console.log('PASS ' + name); }

function rig() {
  const loaded = new Map(), values = new Map(), app = new Map(), calls = [], acks = [], states = [];
  let publish = async () => 17, save = async () => {};
  let notification = async () => {};
  let token = async () => 'synthetic-push-token';
  const api = {
    getServerUrl: () => 'https://synthetic.invalid', onWsEvent(cb) { this.event = cb; }, onPhoneReset() {},
    setPhoneIdentity() {}, registerPhone: async () => ({ registered: true, push_configured: true }),
    unregisterPhone: async () => ({}), phoneState: async () => states.shift() || ({ actions: [] }),
    phoneReceipt: async (...args) => acks.push(args),
  };
  const reminders = {
    ReminderType: { REMINDER_TYPE_CALENDAR: 1 },
    ActionButtonType: { ACTION_BUTTON_TYPE_CLOSE: 0, ACTION_BUTTON_TYPE_SNOOZE: 1 },
    publishReminder: async value => { calls.push(['alarm', value]); return publish(value); },
    cancelReminder: async id => calls.push(['cancel', id]),
  };
  function load(file) {
    file = path.resolve(file);
    if (loaded.has(file)) return loaded.get(file);
    const source = fs.readFileSync(file, 'utf8');
    const out = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 } });
    const exports = {}; loaded.set(file, exports);
    vm.runInNewContext(out.outputText, {
      exports, console, Error, Observed: cls => cls, setInterval: () => 1, clearInterval() {},
      AppStorage: { setOrCreate: (key, value) => app.set(key, value) },
      require(name) {
        if (name.endsWith('/TentacleApi')) return { TentacleApi: { getInstance: () => api } };
        if (name.startsWith('.')) return load(path.resolve(path.dirname(file), name + '.ets'));
        if (name === '@kit.PerformanceAnalysisKit') return { hilog: { info() {}, warn() {} } };
        if (name === '@kit.AbilityKit') return {};
        if (name === '@kit.BackgroundTasksKit') return { reminderAgentManager: reminders };
        if (name === '@kit.NotificationKit') return { notificationManager: { requestEnableNotification: () => notification() } };
        if (name === '@kit.PushKit') return { pushService: { getToken: () => token() } };
        if (name === '@kit.ArkTS') return { util: { generateRandomUUID: () => require('node:crypto').randomUUID() } };
        if (name === '@kit.ArkData') return { preferences: { getPreferencesSync: () => ({
          getSync: (key, fallback) => values.get(key) ?? fallback,
          putSync: (key, value) => values.set(key, value), flush: () => save(),
        }) } };
        throw new Error('Unexpected import ' + name);
      },
    }, { filename: file });
    return exports;
  }
  const { PhoneIntegration } = load(path.join(root, 'service/PhoneIntegration.ets'));
  const { PhoneNative } = load(path.join(root, 'service/PhoneNative.ets'));
  const phone = new PhoneIntegration();
  phone.init({ applicationInfo: { name: 'synthetic.app' } });
  phone.foreground = true; phone.alarms = true; phone.registeredServer = api.getServerUrl();
  return { phone, api, PhoneNative, load, calls, acks, values, app, states,
    setPublish: fn => { publish = fn; }, setSave: fn => { save = fn; },
    setNotification: fn => { notification = fn; }, setToken: fn => { token = fn; } };
}
const action = () => ({ id: 'a'.repeat(32), kind: 'alarm.create', title: 'Synthetic reminder',
  at: Date.now() + 3600000, expires_at: Date.now() + 3500000 });

async function runPhoneChecks() {
  checks = 0;
  await check('Push token binding sends push_token during registration without side effects', async () => {
    const r = rig(); const registrations = [];
    r.api.registerPhone = async body => { registrations.push(body); return { registered: true, push_configured: true }; };
    assert.equal(await r.phone.refreshPushToken(), 'synthetic-push-token');
    assert.equal(registrations.length, 1);
    assert.equal(registrations[0].push_token, 'synthetic-push-token');
    assert.equal(registrations[0].alarms, true);
    assert.equal('live_view' in registrations[0], false);
    assert.equal(r.calls.length, 0);
  });
  await check('failed Push token retrieval does not send an empty registration or expose private errors', async () => {
    const r = rig(); let registered = false;
    r.api.registerPhone = async () => { registered = true; return {}; };
    r.setToken(async () => { throw Object.assign(new Error('synthetic-private-token-error'), { code: 1009400002 }); });
    await assert.rejects(r.phone.refreshPushToken(), /推送标识获取失败.*1009400002/);
    assert.equal(registered, false);
    assert.doesNotMatch(r.app.get('phoneStatus'), /synthetic-private-token-error/);
  });
  await check('a token completing after connection changes cannot bind under the new connection', async () => {
    const r = rig(); let release, registered = false;
    r.api.registerPhone = async () => { registered = true; return {}; };
    r.setToken(() => new Promise(resolve => { release = resolve; }));
    const pending = r.phone.refreshPushToken();
    while (!release) await new Promise(resolve => setImmediate(resolve));
    r.phone.disconnect(); release('synthetic-late-token');
    await assert.rejects(pending, /连接已变化/);
    assert.equal(registered, false);
    assert.equal(r.phone.getPushToken(), '');
  });
  await check('missing backend endpoints show an update error without blaming notification permissions', async () => {
    const r = rig();
    const { ApiFailure } = r.load(path.join(root, 'model/Types.ets'));
    for (const code of [404, 405, 403, 503]) {
      r.api.registerPhone = async () => { throw new ApiFailure('synthetic-private-server-detail', undefined, code); };
      await assert.rejects(r.phone.configure(true), new RegExp('HTTP ' + code));
      const message = r.app.get('phoneStatus');
      assert.match(message, new RegExp('HTTP ' + code));
      assert.doesNotMatch(message, /通知|synthetic-private-server-detail/);
      assert.equal(r.phone.registeredServer, '');
    }
    assert.equal(r.calls.length, 0);
  });
  await check('notification failure stops before backend registration and preserves its system code', async () => {
    const r = rig(); let registered = false;
    r.api.registerPhone = async () => { registered = true; return { registered: true }; };
    r.setNotification(async () => { throw Object.assign(new Error('synthetic-private-error'), { code: 1600004 }); });
    await assert.rejects(r.phone.configure(true), /通知.*1600004/);
    assert.equal(registered, false);
    assert.doesNotMatch(r.app.get('phoneStatus'), /synthetic-private-error|服务器/);
  });
  await check('registration network and authentication errors stay distinct and a retry can recover', async () => {
    const r = rig();
    const { UnauthorizedError } = r.load(path.join(root, 'model/Types.ets'));
    r.setToken(async () => '');
    r.api.registerPhone = async () => { throw new UnauthorizedError(); };
    await assert.rejects(r.phone.configure(true), /登录已失效/);
    r.api.registerPhone = async () => { throw new Error('synthetic-secret-url'); };
    await assert.rejects(r.phone.configure(true), /检查服务器连接/);
    assert.doesNotMatch(r.app.get('phoneStatus'), /synthetic-secret-url/);
    r.api.registerPhone = async () => ({ registered: true, push_configured: false });
    await r.phone.configure(true);
    assert.equal(r.app.get('phoneStatus'), '手机能力已连接');
  });
  await check('push token retrieval failure during alarm registration still completes alarm setup', async () => {
    const r = rig();
    r.setToken(async () => { throw new Error('synthetic push unavailable'); });
    r.api.registerPhone = async () => ({ registered: true, push_configured: false });
    await r.phone.configure(true);
    assert.equal(r.app.get('phoneStatus'), '手机能力已连接');
    r.setToken(async () => 'synthetic-push-token');
    await r.phone.refreshPushToken();
    assert.match(r.app.get('phoneStatus'), /尚未配置华为推送凭据/);
  });
  await check('disabling alarms unregisters phone identity and updates state', async () => {
    const r = rig(); let unregistered = false;
    r.api.unregisterPhone = async () => { unregistered = true; return {}; };
    await r.phone.configure(false);
    assert.equal(unregistered, true);
    assert.equal(r.app.get('phoneAlarms'), false);
    assert.equal(r.app.get('phoneStatus'), '已关闭手机能力');
  });
  await check('native alarms preserve the requested date and receive success only from the OS', async () => {
    const r = rig(), input = action();
    await r.phone.execute(input);
    const alarm = r.calls.find(c => c[0] === 'alarm')[1], date = new Date(input.at);
    assert.deepEqual(JSON.parse(JSON.stringify(alarm.dateTime)), { year: date.getFullYear(), month: date.getMonth() + 1,
      day: date.getDate(), hour: date.getHours(), minute: date.getMinutes(), second: date.getSeconds() });
    assert.equal(alarm.ringDuration, 60);
    assert.deepEqual(r.acks[0], [input.id, 'executed', '17']);
  });
  await check('duplicate delivery and process recreation never create the same alarm twice', async () => {
    const r = rig(), input = action();
    await r.phone.execute(input); await r.phone.execute(input);
    assert.equal(r.calls.filter(c => c[0] === 'alarm').length, 1);
    r.phone.receipts = JSON.parse(r.values.get('receipts:' + r.api.getServerUrl()));
    await r.phone.execute(input);
    assert.equal(r.calls.filter(c => c[0] === 'alarm').length, 1);
  });
  await check('OS permission failure produces failure, never an alarm success receipt', async () => {
    const r = rig(); r.setPublish(async () => { throw new Error('synthetic permission denied'); });
    await r.phone.execute(action());
    assert.equal(r.acks[0][1], 'failed');
  });
  await check('a crash after entering the OS boundary stays unknown rather than replaying', async () => {
    const r = rig(), input = action();
    r.phone.receipts = [{ id: input.id, status: 'unknown', result: 'synthetic interrupted' }];
    await r.phone.execute(input);
    assert.equal(r.calls.length, 0); assert.equal(r.acks[0][1], 'unknown');
  });
  await check('failed persistence prevents any OS side effect', async () => {
    const r = rig(); r.setSave(async () => { throw new Error('synthetic disk full'); });
    await assert.rejects(r.phone.execute(action()));
    assert.equal(r.calls.length, 0); assert.equal(r.acks.length, 0);
  });
  await check('expired and malformed alarm commands cannot reach the OS', async () => {
    const r = rig();
    await r.phone.execute({ ...action(), expires_at: Date.now() - 1 });
    await r.phone.execute({ ...action(), id: 'b'.repeat(32), at: NaN });
    assert.equal(r.calls.length, 0); assert.equal(r.acks.every(a => a[1] === 'failed'), true);
  });
  await check('disconnecting while the OS responds cannot acknowledge under a new connection', async () => {
    const r = rig(); let release;
    r.setPublish(() => new Promise(resolve => { release = resolve; }));
    const pending = r.phone.execute(action());
    while (!release) await new Promise(resolve => setImmediate(resolve));
    r.phone.disconnect(); release(42); await pending;
    assert.equal(r.acks.length, 0);
    assert.equal(JSON.parse(r.values.get('receipts:' + r.api.getServerUrl()))[0].status, 'executed');
  });
  await check('send rejection distinguishes stale phone identity from DeviceAccessGate 403', async () => {
    const r = rig();
    const { ApiFailure } = r.load(path.join(root, 'model/Types.ets'));
    assert.equal(r.phone.handleSendRejection(new ApiFailure('新设备入口已关闭', undefined, 403)), false);
    assert.equal(r.phone.handleSendRejection(new ApiFailure('手机未注册或登录已变化，请重新连接', undefined, 403)), true);
    assert.equal(r.phone.registeredServer, '');
    assert.match(r.app.get('phoneStatus'), /注册已失效/);
  });
  console.log(`${checks} phone checks passed.`);
  return checks;
}
module.exports = runPhoneChecks;
if (require.main === module) runPhoneChecks().catch(error => { console.error(error); process.exitCode = 1; });