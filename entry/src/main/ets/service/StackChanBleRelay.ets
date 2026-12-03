/**
 * StackChan BLE ↔ Tentacle WSS 前台透明中转与蓝牙配网服务（单例）。
 *
 * - 仅在前台保活与自动重连，不申请复杂系统后台长时任务；切回或重新打开 App 时自动快速扫连。
 * - 应用层 6 位 PIN 配对 + HMAC-SHA256 握手鉴权，支持 BLE 通道一键写入 Wi-Fi / 服务器配置。
 */

import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { access, ble, constant } from '@kit.ConnectivityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { webSocket } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  BleFrameAssembler,
  bytesToHex,
  encodeBleFrames,
  normalizeUuid,
  STACKCHAN_BLE_RX_UUID,
  STACKCHAN_BLE_SERVICE_UUID,
  STACKCHAN_BLE_TX_UUID,
  StackChanCandidate,
  StackChanProvPayload,
} from '../model/StackChanBleProtocol';
import { TentacleApi } from './TentacleApi';

const LOG_DOMAIN: number = 0x0002;
const LOG_TAG: string = 'StackChanBle';
const PREFS_NAME: string = 'tentacle_stackchan_ble';
const KEY_BOUND_NAME: string = 'bound_name';
const KEY_PAIR_KEY: string = 'pair_key';
const KEY_AUTO_CONNECT: string = 'auto_connect';
const KEY_DEVICE_ID: string = 'device_id';
const KEY_DEVICE_SECRET: string = 'device_secret';

interface CtrlMsg {
  ctrl?: string;
  nonce?: string;
  pairing?: boolean;
  paired?: boolean;
  name?: string;
  pair_key?: string;
  device_id?: string;
  device_secret?: string;
  server_url?: string;
  reason?: string;
  mode?: string;
}

interface TelemetryPeek {
  type?: string;
  battery_pct?: number;
  charging?: boolean;
}

interface PendingOp {
  resolve: () => void;
  reject: (err: Error) => void;
  timer: number;
}

export class StackChanBleRelay {
  private static instance: StackChanBleRelay = new StackChanBleRelay();

  static getInstance(): StackChanBleRelay {
    return StackChanBleRelay.instance;
  }

  private context: common.UIAbilityContext | null = null;
  private prefs: preferences.Preferences | null = null;

  private boundName: string = '';
  private pairKey: string = '';
  private autoConnect: boolean = true;
  private deviceId: string = '';
  private deviceSecret: string = '';

  private foreground: boolean = false;
  private scanning: boolean = false;
  private scanTimer: number = -1;
  private scanMode: 'pair' | 'auto' = 'auto';
  private candidates: Map<string, StackChanCandidate> = new Map();

  private gattClient: ble.GattClientDevice | null = null;
  private rxChar: ble.BLECharacteristic | null = null;
  private txChar: ble.BLECharacteristic | null = null;
  private bleConnected: boolean = false;
  private bleAuthenticated: boolean = false;
  private mtu: number = 23;
  private txMsgId: number = 0;
  private assembler: BleFrameAssembler = new BleFrameAssembler();
  private writeChain: Promise<void> = Promise.resolve();

  private pendingPairPin: string = '';
  private challengeReceived: boolean = false;
  private lastAuthedNonce: string = '';
  private pendingPairOp: PendingOp | null = null;
  private pendingProvOp: PendingOp | null = null;
  private pendingModeOp: PendingOp | null = null;

  private relayWs: webSocket.WebSocket | null = null;
  private relayWsOpen: boolean = false;
  private relayWsTimer: number = -1;
  private sessionEpoch: number = 0;

  private scanCallback: (results: Array<ble.ScanResult>) => void = (results: Array<ble.ScanResult>) => {
    this.handleScanResults(results);
  };

  init(context: common.UIAbilityContext): void {
    if (this.context !== null) { return; }
    this.context = context;
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: PREFS_NAME });
      this.boundName = this.prefs.getSync(KEY_BOUND_NAME, '') as string;
      this.pairKey = this.prefs.getSync(KEY_PAIR_KEY, '') as string;
      this.autoConnect = this.prefs.getSync(KEY_AUTO_CONNECT, true) as boolean;
      this.deviceId = this.prefs.getSync(KEY_DEVICE_ID, '') as string;
      this.deviceSecret = this.prefs.getSync(KEY_DEVICE_SECRET, '') as string;
    } catch (_) {
      this.prefs = null;
    }
    this.syncUiStorage('idle', this.isBound() ? '待连接（拔电自动进入蓝牙）' : '未绑定 StackChan');
  }

  isBound(): boolean {
    return this.boundName.length > 0 && this.pairKey.length === 64;
  }

  private savePrefs(): void {
    if (this.prefs === null) { return; }
    try {
      this.prefs.putSync(KEY_BOUND_NAME, this.boundName);
      this.prefs.putSync(KEY_PAIR_KEY, this.pairKey);
      this.prefs.putSync(KEY_AUTO_CONNECT, this.autoConnect);
      this.prefs.putSync(KEY_DEVICE_ID, this.deviceId);
      this.prefs.putSync(KEY_DEVICE_SECRET, this.deviceSecret);
      this.prefs.flush().catch(() => {});
    } catch (_) {}
  }

  private syncUiStorage(state: string, statusText: string): void {
    AppStorage.setOrCreate('scBleState', state);
    AppStorage.setOrCreate('scBleStatusText', statusText);
    AppStorage.setOrCreate('scBleBoundName', this.boundName);
    AppStorage.setOrCreate('scBleAutoConnect', this.autoConnect);
    AppStorage.setOrCreate('scBleRelayOnline', this.bleAuthenticated && this.relayWsOpen);
    if (!AppStorage.has('scBleBattery')) {
      AppStorage.setOrCreate('scBleBattery', -1);
      AppStorage.setOrCreate('scBleCharging', false);
    }
    if (!AppStorage.has('scBleCandidatesJson')) {
      AppStorage.setOrCreate('scBleCandidatesJson', '[]');
    }
  }

  private publishCandidates(): void {
    const arr: StackChanCandidate[] = [];
    this.candidates.forEach((v: StackChanCandidate) => { arr.push(v); });
    arr.sort((a: StackChanCandidate, b: StackChanCandidate) => b.rssi - a.rssi);
    AppStorage.setOrCreate('scBleCandidatesJson', JSON.stringify(arr));
  }

  setAutoConnect(enabled: boolean): void {
    this.autoConnect = enabled;
    this.savePrefs();
    AppStorage.setOrCreate('scBleAutoConnect', enabled);
    if (enabled && this.foreground && this.isBound() && !this.bleConnected) {
      this.tryAutoReconnectSilent();
    } else if (!enabled) {
      this.disconnectAll('已暂停自动蓝牙中转');
    }
  }

  foregroundChanged(foreground: boolean): void {
    this.foreground = foreground;
    if (foreground) {
      if (this.autoConnect && this.isBound() && (!this.bleConnected || !this.relayWsOpen)) {
        this.tryAutoReconnectSilent();
      }
    } else {
      // 退到后台立即停止扫描省电；现有连接交给系统自然管理，下次回到前台自动恢复
      this.stopScan();
    }
  }

  private async hasBluetoothPermission(): Promise<boolean> {
    if (this.context === null) { return false; }
    try {
      const bundleInfo = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId = bundleInfo.appInfo.accessTokenId;
      const atManager = abilityAccessCtrl.createAtManager();
      const status = atManager.checkAccessTokenSync(tokenId, 'ohos.permission.ACCESS_BLUETOOTH');
      return status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_) {
      return false;
    }
  }

  async ensureBluetoothPermission(): Promise<boolean> {
    if (this.context === null) { return false; }
    if (await this.hasBluetoothPermission()) { return true; }
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const perms: Array<Permissions> = ['ohos.permission.ACCESS_BLUETOOTH'];
      const res = await atManager.requestPermissionsFromUser(this.context, perms);
      return res.authResults.length > 0 && res.authResults[0] === 0;
    } catch (e) {
      hilog.warn(LOG_DOMAIN, LOG_TAG, 'BT permission request failed: %{public}d', (e as BusinessError).code ?? 0);
      return false;
    }
  }

  private isBluetoothOn(): boolean {
    try {
      return access.getState() === access.BluetoothState.STATE_ON;
    } catch (_) {
      return false;
    }
  }

  private async tryAutoReconnectSilent(): Promise<void> {
    if (!this.isBound() || this.scanning) { return; }
    if (this.bleConnected && this.bleAuthenticated) {
      if (!this.relayWsOpen) {
        this.openRelayWebSocket();
      }
      return;
    }
    if (!(await this.hasBluetoothPermission())) { return; }
    if (!this.isBluetoothOn()) {
      this.syncUiStorage('idle', '蓝牙未开启，打开蓝牙后自动重连');
      return;
    }
    this.startScanInternal('auto', 9000);
  }

  async startScanForPairing(): Promise<void> {
    const granted = await this.ensureBluetoothPermission();
    if (!granted) {
      this.syncUiStorage('error', '未授予蓝牙权限，请在系统设置中允许访问蓝牙');
      throw new Error('未授予蓝牙权限');
    }
    if (!this.isBluetoothOn()) {
      this.syncUiStorage('error', '请先开启手机蓝牙');
      throw new Error('请先开启手机蓝牙');
    }
    this.candidates.clear();
    this.publishCandidates();
    this.startScanInternal('pair', 12000);
  }

  async reconnectBoundNow(): Promise<void> {
    if (!this.isBound()) {
      throw new Error('尚未绑定 StackChan');
    }
    const granted = await this.ensureBluetoothPermission();
    if (!granted) {
      this.syncUiStorage('error', '未授予蓝牙权限');
      throw new Error('未授予蓝牙权限');
    }
    if (!this.isBluetoothOn()) {
      this.syncUiStorage('error', '请先开启手机蓝牙');
      throw new Error('请先开启手机蓝牙');
    }
    this.disconnectAll('正在重新扫描连接…');
    this.startScanInternal('auto', 10000);
  }

  private startScanInternal(mode: 'pair' | 'auto', durationMs: number): void {
    this.stopScan();
    this.scanMode = mode;
    this.scanning = true;
    this.syncUiStorage('scanning', mode === 'pair' ? '正在扫描附近 StackChan…' : ('正在寻找 ' + this.boundName + '…'));
    try {
      ble.on('BLEDeviceFind', this.scanCallback);
      const filter: ble.ScanFilter = { serviceUuid: STACKCHAN_BLE_SERVICE_UUID };
      const opts: ble.ScanOptions = {
        interval: 200,
        dutyMode: ble.ScanDuty.SCAN_MODE_LOW_LATENCY,
        matchMode: ble.MatchMode.MATCH_MODE_AGGRESSIVE
      };
      ble.startBLEScan([filter], opts);
    } catch (e) {
      this.scanning = false;
      const code = (e as BusinessError).code ?? 0;
      this.syncUiStorage('error', '蓝牙扫描启动失败（错误码 ' + code.toString() + '）');
      return;
    }

    this.scanTimer = setTimeout(() => {
      this.scanTimer = -1;
      this.stopScan();
      if (!this.bleConnected) {
        if (mode === 'pair') {
          const found = this.candidates.size;
          this.syncUiStorage('idle', found > 0 ? ('已发现 ' + found.toString() + ' 台设备，请选择并输入 6 位码') : '未发现 StackChan，请确认已拔电或进入配对模式');
        } else {
          this.syncUiStorage('idle', '暂未发现 ' + this.boundName + '（插电 Wi-Fi 时蓝牙关闭属正常）');
        }
      }
    }, durationMs);
  }

  stopScan(): void {
    if (this.scanTimer >= 0) {
      clearTimeout(this.scanTimer);
      this.scanTimer = -1;
    }
    if (!this.scanning) { return; }
    this.scanning = false;
    try { ble.off('BLEDeviceFind', this.scanCallback); } catch (_) {}
    try { ble.stopBLEScan(); } catch (_) {}
  }

  private handleScanResults(results: Array<ble.ScanResult>): void {
    let changed = false;
    for (let i = 0; i < results.length; i++) {
      const item = results[i];
      const addr = item.deviceId;
      if (!addr) { continue; }
      const name = (item.deviceName && item.deviceName.length > 0) ? item.deviceName : 'StackChan';
      this.candidates.set(addr, {
        bleAddress: addr,
        deviceName: name,
        rssi: item.rssi
      });
      changed = true;

      if (this.scanMode === 'auto' && this.isBound() && name === this.boundName) {
        this.stopScan();
        this.connectGatt(addr, name, '');
        return;
      }
    }
    if (changed) {
      this.publishCandidates();
    }
  }

  async connectAndPair(bleAddress: string, deviceName: string, pin: string): Promise<void> {
    const cleanPin = pin.trim();
    if (cleanPin.length !== 6) {
      throw new Error('请输入屏幕显示的 6 位数字配对码');
    }
    this.stopScan();
    this.disconnectAll('正在连接并配对…');

    return new Promise<void>((resolve: () => void, reject: (err: Error) => void) => {
      const timer = setTimeout(() => {
        if (this.pendingPairOp !== null) {
          this.pendingPairOp = null;
          this.pendingPairPin = '';
          this.disconnectAll('配对超时，请确认设备仍在配对界面');
          reject(new Error('配对超时'));
        }
      }, 15000);
      this.pendingPairOp = { resolve, reject, timer };
      this.pendingPairPin = cleanPin;
      this.connectGatt(bleAddress, deviceName, cleanPin);
    });
  }

  private connectGatt(bleAddress: string, deviceName: string, pairPin: string): void {
    this.closeGattOnly();
    const epoch = ++this.sessionEpoch;
    this.pendingPairPin = pairPin;
    this.challengeReceived = false;
    this.lastAuthedNonce = '';
    this.assembler.reset();
    this.mtu = 23;
    this.syncUiStorage('connecting', '正在连接 ' + deviceName + '…');

    try {
      const client = ble.createGattClientDevice(bleAddress);
      this.gattClient = client;

      client.on('BLEMtuChange', (newMtu: number) => {
        if (epoch !== this.sessionEpoch) { return; }
        if (newMtu >= 23) {
          this.mtu = newMtu;
        }
      });

      client.on('BLECharacteristicChange', (char: ble.BLECharacteristic) => {
        if (epoch !== this.sessionEpoch) { return; }
        const raw = char.characteristicValue;
        if (!raw || raw.byteLength === 0) { return; }
        const decoded = this.assembler.feed(new Uint8Array(raw));
        if (decoded !== null) {
          this.handleDecodedMessage(decoded.isCtrl, decoded.payload, epoch);
        }
      });

      client.on('BLEConnectionStateChange', (state: ble.BLEConnectionChangeState) => {
        if (epoch !== this.sessionEpoch) { return; }
        if (state.state === constant.ProfileConnectionState.STATE_CONNECTED) {
          this.bleConnected = true;
          this.onGattConnected(client, epoch);
        } else if (state.state === constant.ProfileConnectionState.STATE_DISCONNECTED) {
          this.bleConnected = false;
          this.bleAuthenticated = false;
          this.closeRelayWebSocket();
          this.failPendingOps('蓝牙连接已断开');
          this.syncUiStorage('idle', this.isBound() ? '蓝牙已断开（回到前台可自动重连）' : '蓝牙已断开');
        }
      });

      client.connect();
    } catch (e) {
      const code = (e as BusinessError).code ?? 0;
      this.syncUiStorage('error', '蓝牙连接失败（错误码 ' + code.toString() + '）');
      this.failPendingOps('蓝牙连接失败');
    }
  }

  private async onGattConnected(client: ble.GattClientDevice, epoch: number): Promise<void> {
    this.syncUiStorage('authenticating', '已连接，正在发现服务与握手…');
    try {
      await this.delayMs(300);
      if (epoch !== this.sessionEpoch) { return; }

      let foundRx: ble.BLECharacteristic | null = null;
      let foundTx: ble.BLECharacteristic | null = null;
      let discoveredSummary = '';

      for (let attempt = 0; attempt < 3; attempt++) {
        const services = await client.getServices();
        if (epoch !== this.sessionEpoch) { return; }

        const svcIds: string[] = [];
        for (let i = 0; i < services.length; i++) {
          const su = normalizeUuid(services[i].serviceUuid);
          svcIds.push(su);
          if (su !== STACKCHAN_BLE_SERVICE_UUID) { continue; }
          const chars = services[i].characteristics;
          for (let j = 0; j < chars.length; j++) {
            const cu = normalizeUuid(chars[j].characteristicUuid);
            if (cu === STACKCHAN_BLE_RX_UUID) { foundRx = chars[j]; }
            if (cu === STACKCHAN_BLE_TX_UUID) { foundTx = chars[j]; }
          }
        }
        discoveredSummary = svcIds.join(',');
        hilog.info(LOG_DOMAIN, LOG_TAG, 'getServices attempt=%{public}d count=%{public}d svcs=%{public}s rx=%{public}s tx=%{public}s',
          attempt, services.length, discoveredSummary, foundRx !== null ? 'ok' : 'no', foundTx !== null ? 'ok' : 'no');

        if (foundRx !== null && foundTx !== null) { break; }
        if (attempt < 2) {
          await this.delayMs(400);
          if (epoch !== this.sessionEpoch) { return; }
        }
      }

      if (foundRx === null || foundTx === null) {
        throw new Error('未找到 StackChan BLE 服务特征值（svcs: ' + (discoveredSummary || 'empty') + '）');
      }
      this.rxChar = foundRx;
      this.txChar = foundTx;

      try {
        client.setBLEMtuSize(247);
      } catch (_) {}
      await this.delayMs(200);
      if (epoch !== this.sessionEpoch) { return; }

      await client.setCharacteristicChangeNotification(foundTx, true);
      if (epoch !== this.sessionEpoch) { return; }

      // 等待固件 onSubscribe 自动推送 challenge；仅在 400ms 内未收到时发 hello_ble 兜底
      await this.delayMs(400);
      if (epoch !== this.sessionEpoch || this.challengeReceived || this.bleAuthenticated) { return; }
      await this.sendBleJson('{"ctrl":"hello_ble"}', true);
    } catch (e) {
      const msg = (e as Error).message || 'GATT 服务初始化失败';
      hilog.error(LOG_DOMAIN, LOG_TAG, 'onGattConnected error: %{public}s', msg);
      this.syncUiStorage('error', msg);
      this.failPendingOps(msg);
      this.closeGattOnly();
    }
  }

  private sendBleJson(jsonText: string, isCtrl: boolean): Promise<void> {
    const task = this.writeChain.then(async () => {
      if (this.gattClient === null || this.rxChar === null || !this.bleConnected) {
        throw new Error('蓝牙未连接');
      }
      const bytes = new util.TextEncoder().encodeInto(jsonText);
      const frames = encodeBleFrames(bytes, isCtrl, this.txMsgId++, this.mtu);
      const client = this.gattClient;
      const rx = this.rxChar;

      for (let i = 0; i < frames.length; i++) {
        if (!this.bleConnected || this.gattClient !== client) {
          throw new Error('蓝牙写入中断');
        }
        const f = frames[i];
        const copyBuf = new ArrayBuffer(f.length);
        new Uint8Array(copyBuf).set(f);
        const charOut: ble.BLECharacteristic = {
          serviceUuid: rx.serviceUuid,
          characteristicUuid: rx.characteristicUuid,
          characteristicValue: copyBuf,
          descriptors: []
        };
        await client.writeCharacteristicValue(charOut, ble.GattWriteType.WRITE_NO_RESPONSE);
        if (frames.length > 1) {
          await this.delayMs(12);
        }
      }
    });
    this.writeChain = task.catch(() => {});
    return task;
  }

  private async computeHmacSha256Hex(keyStr: string, msgStr: string): Promise<string> {
    const encoder = new util.TextEncoder();
    const keyBytes = encoder.encodeInto(keyStr);
    const msgBytes = encoder.encodeInto(msgStr);

    const symGen = cryptoFramework.createSymKeyGenerator('HMAC');
    const symKey = await symGen.convertKey({ data: keyBytes });
    const mac = cryptoFramework.createMac('SHA256');
    await mac.init(symKey);
    await mac.update({ data: msgBytes });
    const out = await mac.doFinal();
    return bytesToHex(out.data);
  }

  private handleDecodedMessage(isCtrl: boolean, payload: Uint8Array, epoch: number): void {
    const decoder = util.TextDecoder.create('utf-8');
    const text = decoder.decodeToString(payload);
    if (isCtrl) {
      this.handleCtrlJson(text, epoch);
      return;
    }
    if (!this.bleAuthenticated) { return; }

    // 只读旁路提取电量供设置页展示
    try {
      const peek = JSON.parse(text) as TelemetryPeek;
      if (peek.type === 'telemetry') {
        if (typeof peek.battery_pct === 'number') {
          AppStorage.setOrCreate('scBleBattery', peek.battery_pct);
        }
        if (typeof peek.charging === 'boolean') {
          AppStorage.setOrCreate('scBleCharging', peek.charging);
        }
      }
    } catch (_) {}

    if (this.relayWs !== null && this.relayWsOpen) {
      this.relayWs.send(text).catch(() => {});
    }
  }

  private async handleCtrlJson(text: string, epoch: number): Promise<void> {
    let msg: CtrlMsg = {};
    try {
      msg = JSON.parse(text) as CtrlMsg;
    } catch (_) {
      return;
    }
    const ctrl = msg.ctrl || '';

    if (ctrl === 'challenge') {
      this.challengeReceived = true;
      if (this.bleAuthenticated) {
        return;
      }
      const nonce = msg.nonce || '';
      if (this.pendingPairPin.length === 6) {
        if (!msg.pairing) {
          this.failPendingOps('StackChan 未处于配对窗口，请在设备屏幕打开「配对手机」');
          this.disconnectAll('设备未开启配对窗口');
          return;
        }
        if (nonce.length > 0 && nonce === this.lastAuthedNonce) { return; }
        this.lastAuthedNonce = nonce;
        const pairPayload: Record<string, string> = { 'ctrl': 'pair_req', 'pin': this.pendingPairPin };
        await this.sendBleJson(JSON.stringify(pairPayload), true).catch(() => {});
        return;
      }

      if (!this.isBound() || nonce.length === 0) {
        this.disconnectAll('本机未保存配对密钥，请先配对');
        return;
      }
      if (nonce === this.lastAuthedNonce) { return; }
      this.lastAuthedNonce = nonce;
      try {
        const digest = await this.computeHmacSha256Hex(this.pairKey, nonce);
        if (epoch !== this.sessionEpoch || this.bleAuthenticated) { return; }
        const authPayload: Record<string, string> = { 'ctrl': 'auth', 'hmac': digest };
        await this.sendBleJson(JSON.stringify(authPayload), true);
      } catch (_) {
        this.disconnectAll('蓝牙鉴权计算失败');
      }
      return;
    }

    if (ctrl === 'pair_ok') {
      const newKey = msg.pair_key || '';
      const devName = msg.name || 'StackChan';
      if (newKey.length !== 64) {
        this.failPendingOps('设备返回配对密钥无效');
        return;
      }
      this.boundName = devName;
      this.pairKey = newKey;
      if (msg.device_id && msg.device_id.length > 0) { this.deviceId = msg.device_id; }
      if (msg.device_secret && msg.device_secret.length > 0) { this.deviceSecret = msg.device_secret; }
      this.savePrefs();

      this.pendingPairPin = '';
      this.bleAuthenticated = true;
      this.resolveOp(this.pendingPairOp);
      this.pendingPairOp = null;

      this.syncUiStorage('relaying', '已配对 ' + devName + '，正在建立云端中转…');
      this.openRelayWebSocket();
      return;
    }

    if (ctrl === 'pair_err') {
      const reason = msg.reason || 'bad_pin';
      const tip = reason === 'too_many_attempts'
        ? '配对码错误次数过多，设备已关闭配对窗口'
        : (reason === 'pairing_not_open' ? '设备未开启配对模式' : '6 位配对码错误，请核对屏幕');
      this.pendingPairPin = '';
      this.syncUiStorage('error', tip);
      this.failPendingOps(tip);
      return;
    }

    if (ctrl === 'auth_ok') {
      if (msg.device_id && msg.device_id.length > 0) { this.deviceId = msg.device_id; }
      if (msg.device_secret && msg.device_secret.length > 0) { this.deviceSecret = msg.device_secret; }
      this.savePrefs();
      this.bleAuthenticated = true;
      this.syncUiStorage('relaying', '蓝牙已认证，正在连接 Tentacle 云端…');
      this.openRelayWebSocket();
      return;
    }

    if (ctrl === 'auth_err') {
      this.bleAuthenticated = false;
      this.disconnectAll('蓝牙鉴权失败，请解除绑定后重新配对');
      return;
    }

    if (ctrl === 'prov_ok') {
      this.resolveOp(this.pendingProvOp);
      this.pendingProvOp = null;
      return;
    }

    if (ctrl === 'net_mode_ok') {
      this.resolveOp(this.pendingModeOp);
      this.pendingModeOp = null;
      return;
    }
  }

  private openRelayWebSocket(): void {
    this.closeRelayWebSocket();
    if (!this.bleConnected || !this.bleAuthenticated) { return; }

    const api = TentacleApi.getInstance();
    if (!api.hasSavedServer()) {
      this.syncUiStorage('relaying', '蓝牙已连（App 尚未连接 Tentacle 服务器，仅可配网）');
      return;
    }
    if (this.deviceId.length === 0 || this.deviceSecret.length === 0) {
      this.syncUiStorage('relaying', '蓝牙已连（StackChan 缺少云端密钥，请先通过配网写入）');
      return;
    }

    const url = api.getStackChanWsUrl();
    const ws = webSocket.createWebSocket();
    this.relayWs = ws;
    const epoch = this.sessionEpoch;

    ws.on('open', (err: BusinessError) => {
      if (epoch !== this.sessionEpoch || this.relayWs !== ws) { return; }
      if (err) { return; }
      this.relayWsOpen = true;
      this.syncUiStorage('relaying', '蓝牙中转在线（' + this.boundName + ' ↔ 云端）');
    });

    ws.on('message', (err: BusinessError, value: string | ArrayBuffer) => {
      if (epoch !== this.sessionEpoch || this.relayWs !== ws || err) { return; }
      if (typeof value === 'string') {
        this.sendBleJson(value, false).catch(() => {});
      }
    });

    ws.on('close', () => {
      if (this.relayWs !== ws) { return; }
      this.relayWsOpen = false;
      AppStorage.setOrCreate('scBleRelayOnline', false);
      if (this.bleConnected && this.bleAuthenticated && epoch === this.sessionEpoch) {
        this.syncUiStorage('relaying', '云端中转断开，3 秒后重连…');
        this.scheduleRelayWsReconnect(epoch);
      }
    });

    ws.on('error', () => {
      // close 回调会负责清理与重连
    });

    const opts: webSocket.WebSocketRequestOptions = {
      header: api.buildStackChanWsHeader(this.deviceId, this.deviceSecret)
    };
    ws.connect(url, opts).catch(() => {
      if (this.relayWs !== ws) { return; }
      this.relayWsOpen = false;
      this.scheduleRelayWsReconnect(epoch);
    });
  }

  private scheduleRelayWsReconnect(epoch: number): void {
    if (this.relayWsTimer >= 0) { return; }
    this.relayWsTimer = setTimeout(() => {
      this.relayWsTimer = -1;
      if (epoch === this.sessionEpoch && this.bleConnected && this.bleAuthenticated && this.foreground) {
        this.openRelayWebSocket();
      }
    }, 3000);
  }

  private closeRelayWebSocket(): void {
    if (this.relayWsTimer >= 0) {
      clearTimeout(this.relayWsTimer);
      this.relayWsTimer = -1;
    }
    if (this.relayWs !== null) {
      try { this.relayWs.close(); } catch (_) {}
      this.relayWs = null;
    }
    this.relayWsOpen = false;
    AppStorage.setOrCreate('scBleRelayOnline', false);
  }

  async provisionStackChan(payload: StackChanProvPayload): Promise<void> {
    if (!this.bleConnected || !this.bleAuthenticated) {
      throw new Error('请先通过蓝牙连接已配对的 StackChan');
    }
    const obj: Record<string, string> = { 'ctrl': 'prov_set' };
    if (payload.wifiSsid && payload.wifiSsid.trim().length > 0) {
      obj['wifi_ssid'] = payload.wifiSsid.trim();
      obj['wifi_pass'] = payload.wifiPass || '';
    }
    if (payload.serverUrl && payload.serverUrl.trim().length > 0) {
      obj['server_url'] = payload.serverUrl.trim();
    }
    if (payload.deviceCookie && payload.deviceCookie.trim().length > 0) {
      obj['device_cookie'] = payload.deviceCookie.trim();
    }

    return new Promise<void>((resolve: () => void, reject: (err: Error) => void) => {
      const timer = setTimeout(() => {
        if (this.pendingProvOp !== null) {
          this.pendingProvOp = null;
          reject(new Error('写入配网超时'));
        }
      }, 8000);
      this.pendingProvOp = { resolve, reject, timer };
      this.sendBleJson(JSON.stringify(obj), true).catch((e: Error) => {
        if (this.pendingProvOp !== null) {
          clearTimeout(this.pendingProvOp.timer);
          this.pendingProvOp = null;
          reject(e);
        }
      });
    });
  }

  async setDeviceNetMode(mode: 'auto' | 'wifi' | 'ble'): Promise<void> {
    if (!this.bleConnected || !this.bleAuthenticated) {
      throw new Error('请先通过蓝牙连接 StackChan');
    }
    return new Promise<void>((resolve: () => void, reject: (err: Error) => void) => {
      const timer = setTimeout(() => {
        if (this.pendingModeOp !== null) {
          this.pendingModeOp = null;
          reject(new Error('切换模式超时'));
        }
      }, 6000);
      this.pendingModeOp = { resolve, reject, timer };
      const modePayload: Record<string, string> = { 'ctrl': 'set_net_mode', 'mode': mode };
      this.sendBleJson(JSON.stringify(modePayload), true).catch((e: Error) => {
        if (this.pendingModeOp !== null) {
          clearTimeout(this.pendingModeOp.timer);
          this.pendingModeOp = null;
          reject(e);
        }
      });
    });
  }

  unbind(): void {
    this.disconnectAll('已解除 StackChan 蓝牙绑定');
    this.boundName = '';
    this.pairKey = '';
    this.deviceId = '';
    this.deviceSecret = '';
    this.savePrefs();
    AppStorage.setOrCreate('scBleBattery', -1);
    this.syncUiStorage('idle', '未绑定 StackChan');
  }

  disconnectAll(statusText: string): void {
    this.sessionEpoch++;
    this.stopScan();
    this.closeRelayWebSocket();
    this.closeGattOnly();
    this.pendingPairPin = '';
    this.failPendingOps(statusText);
    this.syncUiStorage('idle', statusText);
  }

  private closeGattOnly(): void {
    this.bleConnected = false;
    this.bleAuthenticated = false;
    this.rxChar = null;
    this.txChar = null;
    this.assembler.reset();
    if (this.gattClient !== null) {
      try { this.gattClient.disconnect(); } catch (_) {}
      try { this.gattClient.close(); } catch (_) {}
      this.gattClient = null;
    }
  }

  private resolveOp(op: PendingOp | null): void {
    if (op === null) { return; }
    clearTimeout(op.timer);
    op.resolve();
  }

  private failPendingOps(reason: string): void {
    const err = new Error(reason);
    if (this.pendingPairOp !== null) {
      clearTimeout(this.pendingPairOp.timer);
      const op = this.pendingPairOp;
      this.pendingPairOp = null;
      op.reject(err);
    }
    if (this.pendingProvOp !== null) {
      clearTimeout(this.pendingProvOp.timer);
      const op = this.pendingProvOp;
      this.pendingProvOp = null;
      op.reject(err);
    }
    if (this.pendingModeOp !== null) {
      clearTimeout(this.pendingModeOp.timer);
      const op = this.pendingModeOp;
      this.pendingModeOp = null;
      op.reject(err);
    }
  }

  private delayMs(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => { resolve(); }, ms);
    });
  }
}
