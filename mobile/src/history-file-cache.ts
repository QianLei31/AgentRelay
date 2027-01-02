import type { PreviewSanitizedNulls } from '../../gateway/src/shared/file-preview';

export type LoadedHistoryFile =
  | { type: 'image'; url: string }
  | { type: 'text'; name: string; text: string; truncated: boolean; kind?: 'text' | 'markdown' | 'html'; sanitizedNulls?: PreviewSanitizedNulls }
  | { type: 'html'; name: string; text: string; truncated: boolean; sanitizedNulls?: PreviewSanitizedNulls };

export type DocumentPreviewErrorKind = 'format' | 'forbidden' | 'not_found' | 'too_large' | 'network';

export interface DocumentPreviewError {
  kind: DocumentPreviewErrorKind;
  message: string;
  detail?: string;
  retryable: boolean;
  code?: string;
}

export function normalizeSanitizedNulls(value: unknown): PreviewSanitizedNulls | undefined {
  if (!value || typeof value !== 'object') return undefined;
  const candidate = value as Record<string, unknown>;
  const { count, firstOffset, firstLine, firstColumn } = candidate;
  if (!Number.isSafeInteger(count) || (count as number) < 1) return undefined;
  if (!Number.isSafeInteger(firstOffset) || (firstOffset as number) < 0) return undefined;
  if (!Number.isSafeInteger(firstLine) || (firstLine as number) < 1) return undefined;
  if (!Number.isSafeInteger(firstColumn) || (firstColumn as number) < 1) return undefined;
  return {
    count: count as number,
    firstOffset: firstOffset as number,
    firstLine: firstLine as number,
    firstColumn: firstColumn as number,
  };
}

export function formatSanitizedNullsNotice(info: PreviewSanitizedNulls): string {
  return `预览副本已替换 ${info.count} 处异常空字符（首处位于第 ${info.firstLine} 行第 ${info.firstColumn} 列，字节偏移 ${info.firstOffset}），电脑原文件未改动。`;
}

function safeOptionalDetail(rawMessage: string | undefined, primaryMessage: string): string | undefined {
  if (!rawMessage) return undefined;
  const trimmed = rawMessage.trim();
  if (!trimmed || trimmed.length > 140) return undefined;
  // Never expose raw local paths or generic ASCII debug strings in user-facing subtitles.
  if (/[A-Za-z]:[\\/]/.test(trimmed) || /(?:^|\s)\/(?:home|Users|var|etc|tmp)\//.test(trimmed)) return undefined;
  if (!/[\u4e00-\u9fff]/.test(trimmed)) return undefined;
  const normalize = (value: string) => value.replace(/[。！!.,，\s]+$/g, '');
  if (normalize(trimmed) === normalize(primaryMessage)) return undefined;
  return trimmed;
}

export function classifyDocumentPreviewError(error: unknown): DocumentPreviewError {
  const err = (error && typeof error === 'object' ? error : {}) as {
    code?: unknown;
    message?: unknown;
    reason?: unknown;
    httpStatus?: unknown;
    data?: { reason?: unknown; httpStatus?: unknown };
  };
  const code = typeof err.code === 'string' ? err.code.trim() : undefined;
  const codeLower = code?.toLowerCase();
  const rawReason = typeof err.data?.reason === 'string'
    ? err.data.reason
    : typeof err.reason === 'string' ? err.reason : undefined;
  const reason = rawReason?.trim().toLowerCase();
  const httpStatus = typeof err.data?.httpStatus === 'number'
    ? err.data.httpStatus
    : typeof err.httpStatus === 'number' ? err.httpStatus : undefined;
  const rawMessage = typeof err.message === 'string' ? err.message.trim() : undefined;

  // 1. Format / binary / encoding anomaly — never promote Retry.
  if (reason === 'binary' || reason === 'invalid_utf8' || reason === 'format'
    || code === 'DOCUMENT_BINARY' || code === 'DOCUMENT_INVALID_UTF8' || code === 'DOCUMENT_FORMAT'
    || code === 'INVALID_ATTACHMENT' || code === 'INVALID_REQUEST'
    || codeLower === 'binary_file' || codeLower === 'unsupported_file' || codeLower === 'invalid_path' || codeLower === 'invalid_utf8'
    || httpStatus === 422 || httpStatus === 400
    || (rawMessage && /不是可预览的文本|二进制|不符合文本预览|编码异常|不支持此文档/.test(rawMessage))) {
    const message = '文件内容异常或为二进制，请在电脑查看';
    const detail = code === 'DOCUMENT_INVALID_UTF8' || reason === 'invalid_utf8' || codeLower === 'invalid_utf8'
      ? '文件内容不是有效的 UTF-8 文本。'
      : safeOptionalDetail(rawMessage, message);
    return { kind: 'format', message, ...(detail ? { detail } : {}), retryable: false, ...(code ? { code } : {}) };
  }

  // 2. Forbidden / path denied — never promote Retry.
  if (reason === 'forbidden'
    || code === 'DOCUMENT_FORBIDDEN' || code === 'FORBIDDEN' || code === 'LAN_PIN_MISMATCH'
    || codeLower === 'file_outside_project' || codeLower === 'forbidden'
    || httpStatus === 403
    || (rawMessage && /项目范围之外|超出项目范围|无权|不能预览链接|凭证|证书指纹/.test(rawMessage))) {
    const message = code === 'LAN_PIN_MISMATCH'
      ? '电脑证书指纹不符，请在电脑核对后重新配对'
      : '当前无权读取该文件，请在电脑查看';
    const detail = safeOptionalDetail(rawMessage, message);
    return { kind: 'forbidden', message, ...(detail ? { detail } : {}), retryable: false, ...(code ? { code } : {}) };
  }

  // 3. Not found — missing/moved/deleted, no primary Retry CTA.
  if (reason === 'not_found'
    || code === 'DOCUMENT_NOT_FOUND' || code === 'NOT_FOUND'
    || codeLower === 'file_not_found' || codeLower === 'not_found'
    || httpStatus === 404
    || (rawMessage && /文件不存在|未找到该文件/.test(rawMessage))) {
    const message = '电脑上未找到该文件，可能已移动或删除';
    const detail = safeOptionalDetail(rawMessage, message);
    return { kind: 'not_found', message, ...(detail ? { detail } : {}), retryable: false, ...(code ? { code } : {}) };
  }

  // 4. Too large — size limit reached, no primary Retry CTA.
  if (reason === 'too_large'
    || code === 'DOCUMENT_TOO_LARGE' || code === 'IMAGE_TOO_LARGE' || code === 'TOO_LARGE'
    || codeLower === 'file_too_large' || codeLower === 'too_large'
    || httpStatus === 413
    || (rawMessage && /文件过大|预览太大|超过.*预览|太大/.test(rawMessage))) {
    const message = '文件过大，请在电脑查看';
    const detail = safeOptionalDetail(rawMessage, message);
    return { kind: 'too_large', message, ...(detail ? { detail } : {}), retryable: false, ...(code ? { code } : {}) };
  }

  // 5. Transient network / transfer / session interruption — primary Retry CTA.
  const message = code === 'SESSION_EXPIRED'
    ? '配对会话已失效，请重新连接后重试'
    : code === 'GATEWAY_CHANGED'
    ? '配对电脑已变化，请重试或重新打开对话'
    : '文件传输中断或连接暂不可用，请重试';
  const detail = safeOptionalDetail(rawMessage, message);
  return { kind: 'network', message, ...(detail ? { detail } : {}), retryable: true, ...(code ? { code } : {}) };
}

export type ImageTransferStage = 'request' | 'ttfb' | 'transfer' | 'decode';

export interface ImagePreviewError extends DocumentPreviewError {
  stage?: ImageTransferStage;
  failureReason?: string;
  bytesRead?: number;
  totalBytes?: number;
}

const IMAGE_STAGE_LABELS: Record<ImageTransferStage, string> = {
  request: '连接请求',
  ttfb: '等待首字节',
  transfer: '传输中',
  decode: '解析渲染',
};

export function formatTransferBytes(bytes: number): string {
  const safe = Number.isFinite(bytes) ? Math.max(0, Math.floor(bytes)) : 0;
  if (safe < 1024) return `${safe} B`;
  if (safe < 1024 * 1024) return `${Math.min(1023, Math.max(1, Math.round(safe / 1024)))} KB`;
  return `${(safe / (1024 * 1024)).toFixed(1)} MB`;
}

/** Deterministic opaque correlation ID matching Android `mediaProgressKey(gateway, path)` with zero PII. */
export function mediaProgressKey(gateway: string, path: string): string {
  const input = `${gateway}\0${path}`;
  let h1 = 0x811c9dc5;
  let h2 = 0x9e3779b9;
  for (let i = 0; i < input.length; i++) {
    const code = input.charCodeAt(i);
    h1 = Math.imul(h1 ^ code, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ code, 0x85ebca6b) >>> 0;
  }
  return `m_${(h1 >>> 0).toString(16).padStart(8, '0')}${(h2 >>> 0).toString(16).padStart(8, '0')}`;
}

export function formatImageTransferProgress(event: {
  stage: ImageTransferStage;
  bytesRead: number;
  totalBytes?: number;
  attempt?: number;
  resumedBytes?: number;
  retrying?: boolean;
  statusText?: string;
}): string {
  const nativeText = typeof event.statusText === 'string' ? event.statusText.trim() : '';
  if (nativeText && nativeText.length <= 120
    && !/[A-Za-z]:[\\/]/.test(nativeText)
    && !/(?:^|\s)\/(?:home|Users|var|etc|tmp)\//.test(nativeText)) {
    return nativeText;
  }
  const stageLabel = IMAGE_STAGE_LABELS[event.stage] ?? '加载';
  if (event.retrying) {
    const attempt = Math.max(2, Math.floor(event.attempt ?? 2));
    if (event.bytesRead > 0) {
      const size = event.totalBytes && event.totalBytes > 0
        ? `${formatTransferBytes(event.bytesRead)} / ${formatTransferBytes(event.totalBytes)}`
        : formatTransferBytes(event.bytesRead);
      return `连接中断，正在第 ${attempt} 次续传（已传 ${size}）…`;
    }
    return `连接中断，正在第 ${attempt} 次重试…`;
  }
  if (event.stage === 'transfer') {
    if (event.totalBytes && event.totalBytes > 0) {
      const clamped = Math.min(Math.max(0, event.bytesRead), event.totalBytes);
      const pct = clamped === 0 ? '0%' : clamped >= event.totalBytes ? '100%'
        : (clamped * 100 / event.totalBytes) < 0.1 ? '<0.1%'
        : (clamped * 100 / event.totalBytes) < 10 ? `${(clamped * 100 / event.totalBytes).toFixed(1)}%`
        : `${Math.floor(clamped * 100 / event.totalBytes)}%`;
      return `${stageLabel} · ${formatTransferBytes(event.bytesRead)} / ${formatTransferBytes(event.totalBytes)} · ${pct}`;
    }
    return `${stageLabel} · 已接收 ${formatTransferBytes(event.bytesRead)}`;
  }
  if (event.stage === 'decode') return `${stageLabel} · 正在解码图片…`;
  if (event.stage === 'ttfb') return `${stageLabel} · 正在等待电脑响应…`;
  return `${stageLabel} · 正在连接电脑…`;
}

function normalizeImageStage(value: unknown): ImageTransferStage | undefined {
  return value === 'request' || value === 'ttfb' || value === 'transfer' || value === 'decode'
    ? value
    : undefined;
}

export function classifyImagePreviewError(error: unknown): ImagePreviewError {
  const err = (error && typeof error === 'object' ? error : {}) as {
    code?: unknown;
    message?: unknown;
    reason?: unknown;
    stage?: unknown;
    failureReason?: unknown;
    bytesRead?: unknown;
    totalBytes?: unknown;
    httpStatus?: unknown;
    data?: {
      reason?: unknown;
      stage?: unknown;
      failureReason?: unknown;
      bytesRead?: unknown;
      totalBytes?: unknown;
      httpStatus?: unknown;
    };
  };
  const code = typeof err.code === 'string' ? err.code.trim() : undefined;
  const rawReason = typeof err.data?.reason === 'string'
    ? err.data.reason
    : typeof err.reason === 'string' ? err.reason : undefined;
  const reason = rawReason?.trim().toLowerCase();
  const stage = normalizeImageStage(err.data?.stage ?? err.stage);
  const failureReason = typeof (err.data?.failureReason ?? err.failureReason) === 'string'
    ? String(err.data?.failureReason ?? err.failureReason).trim().toLowerCase()
    : undefined;
  const rawBytes = err.data?.bytesRead ?? err.bytesRead;
  const bytesRead = typeof rawBytes === 'number' && Number.isFinite(rawBytes) && rawBytes >= 0 ? Math.floor(rawBytes) : undefined;
  const rawTotal = err.data?.totalBytes ?? err.totalBytes;
  const totalBytes = typeof rawTotal === 'number' && Number.isFinite(rawTotal) && rawTotal > 0 ? Math.floor(rawTotal) : undefined;
  const rawStatus = err.data?.httpStatus ?? err.httpStatus;
  const httpStatus = typeof rawStatus === 'number' && Number.isFinite(rawStatus) ? Math.floor(rawStatus) : undefined;
  const rawMessage = typeof err.message === 'string' ? err.message.trim() : undefined;
  const safeNativeMsg = safeOptionalDetail(rawMessage, '');

  const structured = Boolean(
    stage || failureReason || reason || (bytesRead !== undefined && bytesRead > 0)
    || (code && [
      'IMAGE_FORMAT', 'IMAGE_TOO_LARGE', 'TRANSFER_TIMEOUT', 'TRANSFER_INTERRUPTED',
      'FORBIDDEN', 'DOCUMENT_FORBIDDEN', 'NOT_FOUND', 'DOCUMENT_NOT_FOUND',
      'LAN_PIN_MISMATCH', 'SESSION_EXPIRED', 'GATEWAY_CHANGED', 'OFFLINE', 'NETWORK_TRANSIENT',
    ].includes(code))
    || safeNativeMsg,
  );
  if (!structured) {
    return { kind: 'network', message: '图片暂不可用，重试', retryable: true, ...(code ? { code } : {}) };
  }

  const bytesNote = bytesRead !== undefined && bytesRead > 0
    ? `（已传 ${totalBytes ? `${formatTransferBytes(bytesRead)} / ${formatTransferBytes(totalBytes)}` : formatTransferBytes(bytesRead)}）`
    : '';
  const stageLabel = stage ? IMAGE_STAGE_LABELS[stage] : undefined;
  const meta = {
    ...(stage ? { stage } : {}),
    ...(failureReason ? { failureReason } : {}),
    ...(bytesRead !== undefined ? { bytesRead } : {}),
    ...(totalBytes !== undefined ? { totalBytes } : {}),
    ...(code ? { code } : {}),
  };

  if (reason === 'format' || reason === 'binary' || failureReason === 'decode_failed' || failureReason === 'invalid_format'
    || code === 'IMAGE_FORMAT' || stage === 'decode' && failureReason !== 'network_changed' && failureReason !== 'transfer_stall'
    && failureReason !== 'too_large' && code !== 'GATEWAY_CHANGED' && code !== 'IMAGE_TOO_LARGE') {
    const message = safeNativeMsg ?? `${stageLabel ?? '解析渲染'}阶段失败${bytesNote}：图片损坏或格式不受支持，请在电脑查看`;
    return { kind: 'format', message, retryable: false, ...meta };
  }
  if (reason === 'too_large' || failureReason === 'too_large' || code === 'IMAGE_TOO_LARGE' || httpStatus === 413) {
    const message = safeNativeMsg ?? `图片过大${bytesNote}，超出手机预览限制，请在电脑查看原图`;
    return { kind: 'too_large', message, retryable: false, ...meta };
  }
  if (reason === 'forbidden' || failureReason === 'forbidden' || failureReason === 'pin_mismatch'
    || code === 'FORBIDDEN' || code === 'DOCUMENT_FORBIDDEN' || code === 'LAN_PIN_MISMATCH' || httpStatus === 403) {
    const message = safeNativeMsg ?? (code === 'LAN_PIN_MISMATCH' || failureReason === 'pin_mismatch'
      ? '电脑证书指纹不符，请重新核对配对'
      : '当前无权读取该图片，请在电脑查看');
    return { kind: 'forbidden', message, retryable: false, ...meta };
  }
  if (reason === 'not_found' || failureReason === 'not_found' || code === 'NOT_FOUND' || code === 'DOCUMENT_NOT_FOUND' || httpStatus === 404) {
    const message = safeNativeMsg ?? '电脑上未找到该图片，可能已移动或删除';
    return { kind: 'not_found', message, retryable: false, ...meta };
  }

  const causeText = failureReason === 'transfer_stall' ? '停顿超时'
    : failureReason === 'ttfb_timeout' ? '响应超时'
    : failureReason === 'connect_timeout' ? '连接超时'
    : failureReason === 'connection_reset' ? '连接重置'
    : failureReason === 'network_changed' ? '网络切换中断'
    : failureReason === 'incomplete_body' ? '传输未完整'
    : '传输中断';
  const base = safeNativeMsg ?? `${stageLabel ? `${stageLabel}阶段` : '图片'}${causeText}${bytesNote}`;
  const message = /重试/.test(base) ? base : `${base} · 重试`;
  return { kind: 'network', message, retryable: true, ...meta };
}
type Entry = {
  key: string; expires?: number; refs: number; started: boolean; bytes: number; used: number;
  load: () => Promise<LoadedHistoryFile>; promise: Promise<LoadedHistoryFile>;
  resolve: (value: LoadedHistoryFile) => void; reject: (error: unknown) => void;
  value?: LoadedHistoryFile;
};
const entries = new Map<string, Entry>();
const queue: Entry[] = [];
let running = 0;
const budget = 24 * 1024 * 1024;

function remove(entry: Entry) {
  if (entries.get(entry.key) !== entry) return;
  entries.delete(entry.key);
  if (entry.value?.type === 'image' && entry.value.url.startsWith('blob:')) URL.revokeObjectURL(entry.value.url);
}
function prune() {
  let total = [...entries.values()].reduce((n, entry) => n + entry.bytes, 0);
  for (const entry of [...entries.values()].sort((a, b) => a.used - b.used)) {
    if (entries.size <= 24 && total <= budget) break;
    if (entry.refs || !entry.value) continue;
    total -= entry.bytes;
    remove(entry);
  }
}
function storeImage(value: LoadedHistoryFile): { value: LoadedHistoryFile; bytes: number } {
  if (value.type === 'text' || value.type === 'html') return { value, bytes: value.text.length * 2 };
  const match = /^data:(image\/(?:png|jpe?g|webp|gif|bmp|avif));base64,([A-Za-z0-9+/=\r\n]+)$/i.exec(value.url);
  if (!match || match[2].length > 1_500_000) throw new Error('图片超过手机预览限制，请在电脑查看原图。');
  const binary = atob(match[2]);
  const bytes = Uint8Array.from(binary, character => character.charCodeAt(0));
  return { value: { type: 'image', url: URL.createObjectURL(new Blob([bytes], { type: match[1] })) }, bytes: bytes.byteLength };
}
function drain() {
  while (running < 3 && queue.length) {
    const entry = queue.shift()!;
    if (!entry.refs || entries.get(entry.key) !== entry) {
      remove(entry); entry.reject(new Error('预览已关闭。')); continue;
    }
    entry.started = true; running++;
    void Promise.resolve().then(entry.load).then(raw => {
      const loaded = storeImage(raw);
      entry.value = loaded.value; entry.bytes = loaded.bytes; entry.used = Date.now(); entry.expires = Date.now() + 30_000;
      prune();
      if ([...entries.values()].reduce((n, item) => n + item.bytes, 0) > budget) throw new Error('当前图片较多，请关闭部分预览后重试。');
      entry.resolve(loaded.value);
      if (entries.get(entry.key) !== entry && loaded.value.type === 'image') URL.revokeObjectURL(loaded.value.url);
    }, error => { remove(entry); entry.reject(error); }).catch(error => {
      remove(entry); entry.reject(error);
    }).finally(() => { running--; prune(); drain(); });
  }
}

/** Releasing an unstarted request cancels it; running native reads are bounded and may finish into cache. */
export function acquireHistoryFile(key: string, load: () => Promise<LoadedHistoryFile>) {
  let entry = entries.get(key);
  if (entry?.value && !entry.refs && (entry.expires ?? 0) <= Date.now()) { remove(entry); entry = undefined; }
  if (!entry) {
    if (queue.length >= 32 || entries.size >= 48) return { promise: Promise.reject<LoadedHistoryFile>(new Error('图片请求较多，请稍后重试。')), release() {} };
    let resolve!: Entry['resolve'], reject!: Entry['reject'];
    const promise = new Promise<LoadedHistoryFile>((yes, no) => { resolve = yes; reject = no; });
    entry = { key, refs: 0, started: false, bytes: 0, used: Date.now(), load, promise, resolve, reject };
    entries.set(key, entry); queue.push(entry);
  }
  entry.refs++; entry.used = Date.now();
  const selected = entry;
  drain();
  let released = false;
  return { promise: entry.promise, release() {
    if (released) return; released = true;
    selected.refs = Math.max(0, selected.refs - 1);
    if (!selected.refs && !selected.started) {
      const index = queue.indexOf(selected);
      if (index >= 0) queue.splice(index, 1);
      remove(selected);
      selected.reject(new Error('预览已关闭。'));
    }
    prune(); drain();
  } };
}

if (typeof window !== 'undefined') window.addEventListener('agentrelay-forget', () => {
  for (const entry of entries.values()) remove(entry);
  for (const entry of queue.splice(0)) entry.reject(new Error('配对已解除。'));
});
