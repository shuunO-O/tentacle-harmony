/**
 * StackChan BLE 分帧协议（与固件 src/ble_transport.cpp 1:1 严格对齐）。
 * 保持纯 ArkTS/TS，无系统 Kit 依赖，便于 Node 隔离单测。
 */

export const STACKCHAN_BLE_SERVICE_UUID: string = '7c540001-9a6e-4c2b-8f1d-000000000001';
export const STACKCHAN_BLE_RX_UUID: string = '7c540002-9a6e-4c2b-8f1d-000000000001';
export const STACKCHAN_BLE_TX_UUID: string = '7c540003-9a6e-4c2b-8f1d-000000000001';

export const BLE_FRAME_HEADER_SIZE: number = 6;
export const BLE_FLAG_START: number = 0x01;
export const BLE_FLAG_END: number = 0x02;
export const BLE_FLAG_CTRL: number = 0x04;
export const BLE_MAX_CHUNKS: number = 128;
export const BLE_MAX_MESSAGE_BYTES: number = 65536;

export interface BleDecodedMessage {
  isCtrl: boolean;
  payload: Uint8Array;
}

export interface StackChanCandidate {
  bleAddress: string;
  deviceName: string;
  rssi: number;
}

export interface StackChanProvPayload {
  wifiSsid?: string;
  wifiPass?: string;
  serverUrl?: string;
  deviceCookie?: string;
}

export function encodeBleFrames(
  payload: Uint8Array,
  isCtrl: boolean,
  msgId: number,
  mtu: number
): Uint8Array[] {
  const effMtu = mtu >= 23 ? mtu : 23;
  const maxChunk = Math.max(14, effMtu - 3 - BLE_FRAME_HEADER_SIZE);
  const total = payload.length === 0 ? 1 : Math.ceil(payload.length / maxChunk);
  if (total > BLE_MAX_CHUNKS) {
    throw new Error('BLE 消息过大，超出分片上限');
  }

  const frames: Uint8Array[] = [];
  const idByte = msgId & 0xFF;

  for (let seq = 0; seq < total; seq++) {
    const offset = seq * maxChunk;
    const end = Math.min(payload.length, offset + maxChunk);
    const sliceLen = Math.max(0, end - offset);
    const frame = new Uint8Array(BLE_FRAME_HEADER_SIZE + sliceLen);

    let flags = isCtrl ? BLE_FLAG_CTRL : 0;
    if (seq === 0) { flags |= BLE_FLAG_START; }
    if (seq + 1 === total) { flags |= BLE_FLAG_END; }

    frame[0] = flags;
    frame[1] = idByte;
    frame[2] = seq & 0xFF;
    frame[3] = (seq >> 8) & 0xFF;
    frame[4] = total & 0xFF;
    frame[5] = (total >> 8) & 0xFF;

    for (let i = 0; i < sliceLen; i++) {
      frame[BLE_FRAME_HEADER_SIZE + i] = payload[offset + i];
    }
    frames.push(frame);
  }
  return frames;
}

export class BleFrameAssembler {
  private active: boolean = false;
  private isCtrl: boolean = false;
  private msgId: number = 0;
  private expectedSeq: number = 0;
  private total: number = 0;
  private parts: Uint8Array[] = [];
  private totalBytes: number = 0;

  reset(): void {
    this.active = false;
    this.isCtrl = false;
    this.msgId = 0;
    this.expectedSeq = 0;
    this.total = 0;
    this.parts = [];
    this.totalBytes = 0;
  }

  feed(packet: Uint8Array): BleDecodedMessage | null {
    if (packet.length < BLE_FRAME_HEADER_SIZE) {
      return null;
    }
    const flags = packet[0];
    const msgId = packet[1];
    const seq = packet[2] | (packet[3] << 8);
    const total = packet[4] | (packet[5] << 8);
    const isStart = (flags & BLE_FLAG_START) !== 0;
    const isEnd = (flags & BLE_FLAG_END) !== 0;
    const isCtrl = (flags & BLE_FLAG_CTRL) !== 0;

    if (total === 0 || total > BLE_MAX_CHUNKS || seq >= total) {
      this.reset();
      return null;
    }

    if (isStart) {
      if (seq !== 0) {
        this.reset();
        return null;
      }
      this.active = true;
      this.isCtrl = isCtrl;
      this.msgId = msgId;
      this.expectedSeq = 0;
      this.total = total;
      this.parts = [];
      this.totalBytes = 0;
    }

    if (!this.active || msgId !== this.msgId || seq !== this.expectedSeq ||
      total !== this.total || isCtrl !== this.isCtrl) {
      this.reset();
      return null;
    }

    const chunk = packet.slice(BLE_FRAME_HEADER_SIZE);
    if (this.totalBytes + chunk.length > BLE_MAX_MESSAGE_BYTES) {
      this.reset();
      return null;
    }
    this.parts.push(chunk);
    this.totalBytes += chunk.length;
    this.expectedSeq++;

    if (isEnd || this.expectedSeq >= this.total) {
      const merged = new Uint8Array(this.totalBytes);
      let cursor = 0;
      for (let i = 0; i < this.parts.length; i++) {
        merged.set(this.parts[i], cursor);
        cursor += this.parts[i].length;
      }
      const ctrl = this.isCtrl;
      this.reset();
      return { isCtrl: ctrl, payload: merged };
    }
    return null;
  }
}

export function bytesToHex(bytes: Uint8Array): string {
  const hexChars = '0123456789abcdef';
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i];
    out += hexChars.charAt((b >> 4) & 0x0F);
    out += hexChars.charAt(b & 0x0F);
  }
  return out;
}

export function normalizeUuid(uuid: string): string {
  return uuid.trim().toLowerCase();
}
