import type { ClaudeManager } from './manager.js';

export const WSL_PROTOCOL_VERSION = 1;
export const WSL_REQUEST_BYTES = 1024 * 1024;
export const WSL_FRAME_BYTES = 20 * 1024 * 1024;
export const WSL_PENDING_LIMIT = 64;
export const wslMethods = ['status', 'models', 'projects', 'list', 'history', 'file', 'create', 'send', 'respond', 'stop', 'release', 'desktop', 'getOperation'] as const;
export type WslMethod = typeof wslMethods[number];
export type ClaudeBackend = Pick<ClaudeManager, WslMethod | 'close'>;
export function isWslMethod(value: unknown): value is WslMethod {
  return typeof value === 'string' && (wslMethods as readonly string[]).includes(value);
}
export interface WslRequest { v: 1; id: string; method: WslMethod | 'initialize' | 'configure' | 'close'; params: unknown[]; runtimeKey?: string }
export interface WslResponse {
  v: 1; id: string; result?: unknown;
  error?: { status?: number; code: string; message: string; definite: boolean };
}
/** A bounded byte decoder; split UTF-8 sequences are decoded only after a full line. */
export class JsonLineDecoder {
  private parts: Buffer[] = [];
  private size = 0;
  constructor(private readonly maximum: number, private readonly receive: (value: unknown) => void) {}
  push(chunk: Buffer): void {
    for (let offset = 0; offset < chunk.length;) {
      const newline = chunk.indexOf(10, offset);
      const end = newline === -1 ? chunk.length : newline;
      const part = chunk.subarray(offset, end);
      const length = this.size + part.length;
      if (length > this.maximum) throw new Error('WSL protocol frame is too large.');
      if (newline < 0) {
        this.parts.push(Buffer.from(part));
        this.size = length;
        return;
      }
      const line = this.size ? Buffer.concat([...this.parts, part], length) : part;
      this.parts = [];
      this.size = 0;
      offset = newline + 1;
      if (length) this.receive(JSON.parse(line.toString('utf8')));
    }
  }
}
