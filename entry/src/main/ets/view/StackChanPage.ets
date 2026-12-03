/**
 * StackChan 独立管理页：蓝牙中转连接 / 6 位码配对 / 远程网络策略 / BLE 配网
 */

import { StackChanCandidate, StackChanProvPayload } from '../model/StackChanBleProtocol';
import { notifyToast } from '../model/UiToast';
import { StackChanBleRelay } from '../service/StackChanBleRelay';
import { TentacleApi } from '../service/TentacleApi';
import { ActionButton, AppCard, SectionTitle, StatusPill } from '../components/UiKit';

interface NetModeOption {
  key: 'auto' | 'wifi' | 'ble';
  label: string;
}

const NET_MODES: NetModeOption[] = [
  { key: 'auto', label: '自动(插电Wi-Fi)' },
  { key: 'wifi', label: '仅 Wi-Fi' },
  { key: 'ble', label: '仅 BLE' }
];

@Component
export struct StackChanPage {
  @StorageProp('scBleState') bleState: string = 'idle';
  @StorageProp('scBleStatusText') statusText: string = '未绑定 StackChan';
  @StorageProp('scBleBoundName') boundName: string = '';
  @StorageProp('scBleAutoConnect') autoConnect: boolean = true;
  @StorageProp('scBleRelayOnline') relayOnline: boolean = false;
  @StorageProp('scBleBattery') batteryPct: number = -1;
  @StorageProp('scBleCharging') charging: boolean = false;
  @StorageProp('scBleCandidatesJson') candidatesJson: string = '[]';

  @State selectedAddr: string = '';
  @State selectedName: string = '';
  @State pinInput: string = '';
  @State busy: boolean = false;
  @State wifiSsid: string = '';
  @State wifiPass: string = '';
  @State syncServer: boolean = true;

  private parseCandidates(): StackChanCandidate[] {
    try {
      const list = JSON.parse(this.candidatesJson) as StackChanCandidate[];
      return Array.isArray(list) ? list : [];
    } catch (_) {
      return [];
    }
  }

  private async scanDevices(): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      await StackChanBleRelay.getInstance().startScanForPairing();
    } catch (e) {
      notifyToast((e as Error).message || '扫描失败', 'danger');
    } finally {
      this.busy = false;
    }
  }

  private async submitPair(): Promise<void> {
    if (this.busy || this.selectedAddr.length === 0) { return; }
    this.busy = true;
    try {
      await StackChanBleRelay.getInstance().connectAndPair(this.selectedAddr, this.selectedName, this.pinInput);
      this.pinInput = '';
      this.selectedAddr = '';
      this.selectedName = '';
      notifyToast('StackChan 蓝牙配对成功', 'ok');
    } catch (e) {
      notifyToast((e as Error).message || '配对失败', 'danger');
    } finally {
      this.busy = false;
    }
  }

  private async reconnectNow(): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      await StackChanBleRelay.getInstance().reconnectBoundNow();
    } catch (e) {
      notifyToast((e as Error).message || '重连失败', 'danger');
    } finally {
      this.busy = false;
    }
  }

  private async switchMode(mode: 'auto' | 'wifi' | 'ble'): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    try {
      await StackChanBleRelay.getInstance().setDeviceNetMode(mode);
      notifyToast('已发送设备网络策略切换', 'ok');
    } catch (e) {
      notifyToast((e as Error).message || '切换失败', 'danger');
    } finally {
      this.busy = false;
    }
  }

  private async submitProvision(): Promise<void> {
    if (this.busy) { return; }
    const ssid = this.wifiSsid.trim();
    if (ssid.length === 0 && !this.syncServer) {
      notifyToast('请填写 Wi-Fi 名称或勾选同步服务器地址', 'danger');
      return;
    }
    this.busy = true;
    try {
      const api = TentacleApi.getInstance();
      const payload: StackChanProvPayload = {};
      if (ssid.length > 0) {
        payload.wifiSsid = ssid;
        payload.wifiPass = this.wifiPass;
      }
      if (this.syncServer && api.hasSavedServer()) {
        payload.serverUrl = api.getStackChanWsUrl();
        const cookie = api.getDeviceCookie();
        if (cookie.length > 0) {
          payload.deviceCookie = cookie;
        }
      }
      await StackChanBleRelay.getInstance().provisionStackChan(payload);
      this.wifiPass = '';
      notifyToast('已通过蓝牙写入 StackChan 配置', 'ok');
    } catch (e) {
      notifyToast((e as Error).message || '蓝牙配网失败', 'danger');
    } finally {
      this.busy = false;
    }
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 12 }) {
          // 1. 蓝牙中转状态总览卡片
          AppCard() {
            Column({ space: 12 }) {
              Row({ space: 8 }) {
                Column() {
                  SectionTitle({ title: '蓝牙中转状态' })
                }.layoutWeight(1)
                StatusPill({
                  label: this.relayOnline ? '中转在线' : (this.bleState === 'error' ? '异常' : (this.boundName.length > 0 ? '已绑定' : '未绑定')),
                  tone: this.relayOnline ? 'ok' : (this.bleState === 'error' ? 'danger' : 'default')
                })
              }.width('100%').alignItems(VerticalAlign.Center)

              Text(this.statusText)
                .fontSize(12.5)
                .fontColor($r('app.color.tentacle_text_dim'))
                .width('100%')

              if (this.boundName.length > 0) {
                Row() {
                  Column({ space: 3 }) {
                    Text(this.boundName)
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.tentacle_text'))
                    Text(this.batteryPct >= 0
                      ? ('实时电量 ' + this.batteryPct.toString() + '%' + (this.charging ? ' · 充电中' : ' · 电池供电'))
                      : '拔电后自动切 80MHz 蓝牙，App 在前台时自动重连')
                      .fontSize(11.5)
                      .fontColor($r('app.color.tentacle_text_faint'))
                  }.alignItems(HorizontalAlign.Start).layoutWeight(1)

                  Toggle({ type: ToggleType.Switch, isOn: this.autoConnect })
                    .selectedColor($r('app.color.tentacle_accent'))
                    .onChange((val: boolean) => {
                      if (val !== this.autoConnect) {
                        StackChanBleRelay.getInstance().setAutoConnect(val);
                      }
                    })
                }.width('100%')

                Row({ space: 8 }) {
                  ActionButton({
                    label: this.bleState === 'scanning' ? '扫描中…' : '立即重连',
                    tone: 'primary',
                    compact: true,
                    isEnabled: !this.busy,
                    onTap: () => { this.reconnectNow(); }
                  })
                  if (this.bleState === 'relaying' || this.bleState === 'connecting' || this.bleState === 'authenticating') {
                    ActionButton({
                      label: '断开连接',
                      tone: 'secondary',
                      compact: true,
                      isEnabled: !this.busy,
                      onTap: () => {
                        StackChanBleRelay.getInstance().disconnectAll('已手动断开蓝牙中转');
                      }
                    })
                  }
                  ActionButton({
                    label: '解除绑定',
                    tone: 'secondary',
                    compact: true,
                    isEnabled: !this.busy,
                    onTap: () => {
                      StackChanBleRelay.getInstance().unbind();
                      notifyToast('已解除 StackChan 蓝牙绑定', 'ok');
                    }
                  })
                }.width('100%')
              }
            }.width('100%')
          }

          // 2. 未绑定：扫描与 6 位码配对卡片
          if (this.boundName.length === 0) {
            AppCard() {
              Column({ space: 12 }) {
                SectionTitle({ title: '配对新 StackChan' })
                Text('长按 StackChan 屏幕 2.5 秒打开菜单 → 点击「配对手机」获取 6 位数字配对码（60 秒有效）。')
                  .fontSize(12)
                  .fontColor($r('app.color.tentacle_text_dim'))
                  .width('100%')

                Row({ space: 8 }) {
                  ActionButton({
                    label: this.bleState === 'scanning' ? '正在扫描…' : '扫描附近 StackChan',
                    tone: 'primary',
                    compact: true,
                    isEnabled: !this.busy,
                    onTap: () => { this.scanDevices(); }
                  })
                }.width('100%')

                ForEach(this.parseCandidates(), (item: StackChanCandidate) => {
                  Row() {
                    Column({ space: 2 }) {
                      Text(item.deviceName)
                        .fontSize(14)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.tentacle_text'))
                      Text('蓝牙信号 ' + item.rssi.toString() + ' dBm')
                        .fontSize(11)
                        .fontColor($r('app.color.tentacle_text_faint'))
                    }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                    Text(this.selectedAddr === item.bleAddress ? '已选中' : '选择')
                      .fontSize(12.5)
                      .fontWeight(this.selectedAddr === item.bleAddress ? FontWeight.Medium : FontWeight.Normal)
                      .fontColor(this.selectedAddr === item.bleAddress
                        ? $r('app.color.tentacle_accent') : $r('app.color.tentacle_text_dim'))
                  }
                  .width('100%')
                  .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                  .borderRadius(10)
                  .backgroundColor($r('app.color.tentacle_bg_hover'))
                  .border({
                    width: this.selectedAddr === item.bleAddress ? 1 : 0,
                    color: $r('app.color.tentacle_accent')
                  })
                  .onClick(() => {
                    this.selectedAddr = item.bleAddress;
                    this.selectedName = item.deviceName;
                  })
                }, (item: StackChanCandidate) => item.bleAddress)

                if (this.selectedAddr.length > 0) {
                  Row({ space: 8 }) {
                    TextInput({ text: this.pinInput, placeholder: '输入屏幕 6 位数字码' })
                      .type(InputType.Number)
                      .maxLength(6)
                      .onChange((v: string) => { this.pinInput = v; })
                      .backgroundColor($r('app.color.tentacle_bg_input'))
                      .fontColor($r('app.color.tentacle_text'))
                      .caretColor($r('app.color.tentacle_accent'))
                      .border({ width: 0.5, color: $r('app.color.tentacle_border') })
                      .borderRadius(10)
                      .height(40)
                      .layoutWeight(1)
                    ActionButton({
                      label: this.busy ? '配对中…' : '确认配对',
                      tone: 'primary',
                      compact: true,
                      isEnabled: !this.busy && this.pinInput.trim().length === 6,
                      onTap: () => { this.submitPair(); }
                    })
                  }.width('100%')
                }
              }.width('100%')
            }
          }

          // 3. 已连接时：网络策略与蓝牙配网
          if (this.boundName.length > 0 && this.bleState === 'relaying') {
            AppCard() {
              Column({ space: 10 }) {
                SectionTitle({ title: '远程切换网络策略' })
                Text('默认「自动」：插电尝试 Wi-Fi（15 秒无网回落蓝牙），拔电 3 秒防抖自动切 80MHz 蓝牙省电。')
                  .fontSize(11.5)
                  .fontColor($r('app.color.tentacle_text_faint'))
                  .width('100%')
                Row({ space: 6 }) {
                  ForEach(NET_MODES, (opt: NetModeOption) => {
                    Text(opt.label)
                      .fontSize(12)
                      .fontColor($r('app.color.tentacle_text'))
                      .textAlign(TextAlign.Center)
                      .layoutWeight(1)
                      .height(36)
                      .borderRadius(10)
                      .backgroundColor($r('app.color.tentacle_bg_hover'))
                      .onClick(() => { this.switchMode(opt.key); })
                  }, (opt: NetModeOption) => opt.key)
                }.width('100%')
              }.width('100%')
            }

            AppCard() {
              Column({ space: 10 }) {
                SectionTitle({ title: '蓝牙配网（写入 Wi-Fi）' })
                Text('通过已鉴权蓝牙通道写入 2.4GHz Wi-Fi（留空则仅同步服务器与门禁凭证）。')
                  .fontSize(12)
                  .fontColor($r('app.color.tentacle_text_dim'))
                  .width('100%')
                TextInput({ text: this.wifiSsid, placeholder: 'Wi-Fi 名称（2.4GHz SSID）' })
                  .onChange((v: string) => { this.wifiSsid = v; })
                  .backgroundColor($r('app.color.tentacle_bg_input'))
                  .fontColor($r('app.color.tentacle_text'))
                  .caretColor($r('app.color.tentacle_accent'))
                  .border({ width: 0.5, color: $r('app.color.tentacle_border') })
                  .borderRadius(10)
                  .height(40)
                  .width('100%')
                TextInput({ text: this.wifiPass, placeholder: 'Wi-Fi 密码' })
                  .type(InputType.Password)
                  .onChange((v: string) => { this.wifiPass = v; })
                  .backgroundColor($r('app.color.tentacle_bg_input'))
                  .fontColor($r('app.color.tentacle_text'))
                  .caretColor($r('app.color.tentacle_accent'))
                  .border({ width: 0.5, color: $r('app.color.tentacle_border') })
                  .borderRadius(10)
                  .height(40)
                  .width('100%')
                Row() {
                  Text('同步当前 Tentacle 服务器地址与设备门禁 Cookie')
                    .fontSize(12.5)
                    .fontColor($r('app.color.tentacle_text_dim'))
                    .layoutWeight(1)
                  Toggle({ type: ToggleType.Switch, isOn: this.syncServer })
                    .selectedColor($r('app.color.tentacle_accent'))
                    .onChange((v: boolean) => { this.syncServer = v; })
                }.width('100%')
                ActionButton({
                  label: this.busy ? '写入中…' : '写入 StackChan',
                  tone: 'primary',
                  compact: true,
                  isEnabled: !this.busy,
                  onTap: () => { this.submitProvision(); }
                })
              }.width('100%')
            }
          }

          // 4. 机身快捷操作说明
          AppCard() {
            Column({ space: 6 }) {
              SectionTitle({ title: '机身操作速查' })
              Text('• 长按 StackChan 屏幕 2.5 秒：打开触屏菜单（切换模式 / 配对 / 状态 / 重启）')
                .fontSize(11.5).fontColor($r('app.color.tentacle_text_faint')).width('100%')
              Text('• 电池供电久置：Sleep 自动断舵机供电，2 分钟后自动息屏；摸头、轻触屏幕或收到云端指令即刻唤醒')
                .fontSize(11.5).fontColor($r('app.color.tentacle_text_faint')).width('100%')
              Text('• 指示灯含义：右上角绿点 = Wi-Fi 在线，蓝点常亮 = 蓝牙中转在线，蓝点呼吸 = 蓝牙待机')
                .fontSize(11.5).fontColor($r('app.color.tentacle_text_faint')).width('100%')
            }.width('100%')
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 8, bottom: 20 })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.tentacle_bg'))
  }
}
