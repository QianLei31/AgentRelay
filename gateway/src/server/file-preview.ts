import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { pipeline } from 'node:stream/promises';
import { Router, type Request, type RequestHandler, type Response } from 'express';
import type { PreviewFile, PreviewSanitizedNulls } from '../shared/file-preview.js';
import { normalizePreviewPath, previewContentUrl } from '../shared/file-preview.js';
import { OfficePreviews, OfficePreviewError, officeExtensions } from './office-preview.js';
import { previewRevision, previewWatchRouter } from './preview-watch.js';
import { safePreviewResource, previewPolicy } from '../shared/preview-security.js';
import { FileAccessError, openLocalFile, type FileAccessPolicy, type OpenedLocalFile } from './file-access.js';

const MAX_TEXT_BYTES = 1024 * 1024;
const MAX_HTML_BYTES = 8 * 1024 * 1024;
const MAX_OFFICE_BYTES = 32 * 1024 * 1024;
const MAX_ISOLATED_NUL_COUNT = 8;
const MAX_ISOLATED_CONTROL_COUNT = 8;
const ISOLATED_NUL_DENOMINATOR = 200; // 1 / 200 = 0.005 (0.5%)
const MIN_SANITIZED_NON_NUL_BYTES = 4;
const images = new Set(['.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp', '.avif', '.svg']);
const knownTextExtensions = new Set([
  '.md', '.markdown', '.mdx', '.txt', '.csv', '.tsv', '.json', '.jsonl', '.log',
  '.yaml', '.yml', '.toml', '.ini', '.cfg', '.conf', '.xml', '.html', '.htm',
  '.css', '.scss', '.less', '.js', '.jsx', '.mjs', '.cjs', '.ts', '.tsx', '.mts', '.cts',
  '.py', '.kt', '.kts', '.java', '.c', '.cc', '.cpp', '.cxx', '.h', '.hpp', '.cs',
  '.go', '.rs', '.rb', '.php', '.sh', '.bash', '.zsh', '.ps1', '.bat', '.cmd',
  '.sql', '.r', '.m', '.tex', '.bib', '.rst', '.org', '.diff', '.patch',
  '.v', '.sv', '.sp', '.cir', '.gradle', '.cmake',
]);

function startsWithBytes(buffer: Buffer, signature: readonly number[]): boolean {
  if (buffer.length < signature.length) return false;
  for (let i = 0; i < signature.length; i++) {
    if (buffer[i] !== signature[i]) return false;
  }
  return true;
}

function hasBinaryMagic(buffer: Buffer): boolean {
  if (buffer.length === 0) return false;
  if (startsWithBytes(buffer, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return true; // PNG
  if (startsWithBytes(buffer, [0x25, 0x50, 0x44, 0x46, 0x2D])) return true; // %PDF-
  if (startsWithBytes(buffer, [0x7F, 0x45, 0x4C, 0x46])) return true; // ELF
  if (startsWithBytes(buffer, [0x50, 0x4B, 0x03, 0x04])
    || startsWithBytes(buffer, [0x50, 0x4B, 0x05, 0x06])
    || startsWithBytes(buffer, [0x50, 0x4B, 0x07, 0x08])) return true; // ZIP / OOXML / JAR
  if (startsWithBytes(buffer, [0x1F, 0x8B, 0x08])) return true; // GZIP
  if (startsWithBytes(buffer, [0xFF, 0xD8, 0xFF])) return true; // JPEG
  if (startsWithBytes(buffer, [0x47, 0x49, 0x46, 0x38, 0x37, 0x61])
    || startsWithBytes(buffer, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61])) return true; // GIF87a / GIF89a
  if (buffer.length >= 12 && startsWithBytes(buffer, [0x52, 0x49, 0x46, 0x46])
    && buffer[8] === 0x57 && buffer[9] === 0x45 && buffer[10] === 0x42 && buffer[11] === 0x50) return true; // WEBP
  if (startsWithBytes(buffer, [0x00, 0x61, 0x73, 0x6D])) return true; // WASM
  if (startsWithBytes(buffer, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) return true; // 7z
  if (startsWithBytes(buffer, [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])) return true; // RAR
  if (startsWithBytes(buffer, [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])) return true; // XZ
  if (startsWithBytes(buffer, [0x28, 0xB5, 0x2F, 0xFD])) return true; // ZSTD
  if (startsWithBytes(buffer, [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])) return true; // OLE2
  if (startsWithBytes(buffer, [0xFE, 0xED, 0xFA, 0xCE])
    || startsWithBytes(buffer, [0xFE, 0xED, 0xFA, 0xCF])
    || startsWithBytes(buffer, [0xCE, 0xFA, 0xED, 0xFE])
    || startsWithBytes(buffer, [0xCF, 0xFA, 0xED, 0xFE])
    || startsWithBytes(buffer, [0xCA, 0xFE, 0xBA, 0xBE])) return true; // Mach-O / Java class
  if (startsWithBytes(buffer, [0x53, 0x51, 0x4C, 0x69, 0x74, 0x65, 0x20, 0x66, 0x6F, 0x72, 0x6D, 0x61, 0x74, 0x20, 0x33, 0x00])) return true; // SQLite3
  return false;
}

function looksLikeUtf16OrUtf32(buffer: Buffer): boolean {
  if (buffer.length >= 2 && ((buffer[0] === 0xFF && buffer[1] === 0xFE) || (buffer[0] === 0xFE && buffer[1] === 0xFF))) return true;
  if (buffer.length >= 4 && buffer[0] === 0x00 && buffer[1] === 0x00 && buffer[2] === 0xFE && buffer[3] === 0xFF) return true;
  const sampleLength = Math.min(buffer.length, 4096);
  if (sampleLength < 4) return false;
  let evenNuls = 0, oddNuls = 0;
  for (let i = 0; i < sampleLength; i++) {
    if (buffer[i] === 0x00) {
      if ((i & 1) === 0) evenNuls++;
      else oddNuls++;
    }
  }
  const pairs = Math.floor(sampleLength / 2);
  return (evenNuls >= 2 && evenNuls * 4 >= pairs && oddNuls * 20 <= pairs)
    || (oddNuls >= 2 && oddNuls * 4 >= pairs && evenNuls * 20 <= pairs);
}

/** Drop a split trailing multi-byte UTF-8 sequence ONLY when truncated at MAX_TEXT_BYTES. */
function trimIncompleteTrailingUtf8(buffer: Buffer): Buffer {
  if (buffer.length === 0) return buffer;
  let pos = buffer.length - 1;
  let continuations = 0;
  while (pos >= 0 && continuations < 3 && (buffer[pos]! & 0xC0) === 0x80) {
    pos--;
    continuations++;
  }
  if (pos < 0) return buffer;
  const lead = buffer[pos]!;
  let expectedLength = 0;
  if ((lead & 0x80) === 0x00) expectedLength = 1;
  else if ((lead & 0xE0) === 0xC0) expectedLength = 2;
  else if ((lead & 0xF0) === 0xE0) expectedLength = 3;
  else if ((lead & 0xF8) === 0xF0) expectedLength = 4;
  else return buffer;
  const actualLength = buffer.length - pos;
  return actualLength < expectedLength ? buffer.subarray(0, pos) : buffer;
}

type DecodedPreviewText =
  | { ok: true; text: string; sanitizedNulls?: PreviewSanitizedNulls }
  | { ok: false; reason: 'binary' | 'invalid_utf8' };

function decodePreviewBuffer(buffer: Buffer, extension: string, truncated: boolean): DecodedPreviewText {
  if (hasBinaryMagic(buffer) || looksLikeUtf16OrUtf32(buffer)) {
    return { ok: false, reason: 'binary' };
  }
  const decodeBuffer = truncated ? trimIncompleteTrailingUtf8(buffer) : buffer;
  const nulOffsets: number[] = [];
  let controlCount = 0;
  for (let i = 0; i < decodeBuffer.length; i++) {
    const byte = decodeBuffer[i]!;
    if (byte === 0x00) {
      nulOffsets.push(i);
    } else if (byte < 0x20 && byte !== 0x09 && byte !== 0x0A && byte !== 0x0D || byte === 0x7F) {
      controlCount++;
    }
  }
  const nulCount = nulOffsets.length;
  const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

  if (nulCount === 0) {
    const excessiveControls = controlCount > 0 && (
      decodeBuffer.length < 64
        ? controlCount * 10 > decodeBuffer.length
        : controlCount >= 4 && controlCount * 20 > decodeBuffer.length
    );
    if (excessiveControls) return { ok: false, reason: 'binary' };
    try {
      const text = decoder.decode(decodeBuffer).replace(/^\uFEFF/, '');
      return { ok: true, text };
    } catch {
      return { ok: false, reason: 'invalid_utf8' };
    }
  }

  // Isolated NUL sanitization is strictly gated to known text/markdown extensions with tiny NUL & control density.
  const denom = Math.max(decodeBuffer.length, ISOLATED_NUL_DENOMINATOR);
  if (!knownTextExtensions.has(extension)
    || decodeBuffer.length - nulCount < MIN_SANITIZED_NON_NUL_BYTES
    || nulCount > MAX_ISOLATED_NUL_COUNT
    || controlCount > MAX_ISOLATED_CONTROL_COUNT
    || nulCount * ISOLATED_NUL_DENOMINATOR > denom
    || (nulCount + controlCount) * ISOLATED_NUL_DENOMINATOR > denom) {
    return { ok: false, reason: 'binary' };
  }

  const slices: string[] = [];
  let start = 0;
  try {
    for (const offset of nulOffsets) {
      slices.push(decoder.decode(decodeBuffer.subarray(start, offset)));
      start = offset + 1;
    }
    slices.push(decoder.decode(decodeBuffer.subarray(start)));
  } catch {
    return { ok: false, reason: 'invalid_utf8' };
  }

  const prefix = slices[0]!.replace(/^\uFEFF/, '');
  const lines = prefix.split('\n');
  const firstLine = lines.length;
  const firstColumn = [...lines[lines.length - 1]!].length + 1;
  const text = slices.join('\uFFFD').replace(/^\uFEFF/, '');
  return {
    ok: true,
    text,
    sanitizedNulls: {
      count: nulCount,
      firstOffset: nulOffsets[0]!,
      firstLine,
      firstColumn,
    },
  };
}

/** A string is for trusted local callers/tests; HTTP always supplies a policy-opened handle. */
export async function readPreviewFile(source: string | OpenedLocalFile): Promise<PreviewFile> {
  const file = typeof source === 'string' ? await openLocalFile(normalizePreviewPath(source)) : source;
  try {
    const filePath = file.path, info = file.info;
    const extension = path.extname(filePath).toLowerCase();
    const result: PreviewFile = { path: filePath, name: path.basename(filePath), kind: 'text',
      contentUrl: previewContentUrl(filePath), revision: previewRevision(info), truncated: false };
    if (images.has(extension)) return { ...result, kind: 'image' };
    if (extension === '.pdf') return { ...result, kind: 'pdf' };
    if (officeExtensions.has(extension)) return { ...result, kind: 'office',
      previewUrl: `/api/file-preview/document?${new URLSearchParams({ path: filePath })}` };
    const isHtml = extension === '.html' || extension === '.htm';
    const buffer = await file.read(isHtml ? MAX_HTML_BYTES : MAX_TEXT_BYTES);
    const truncated = info.size > buffer.length;
    const decoded = decodePreviewBuffer(buffer, extension, truncated);
    if (!decoded.ok) return { ...result, kind: 'binary', reason: decoded.reason };
    return {
      ...result,
      text: decoded.text,
      truncated,
      ...(decoded.sanitizedNulls ? { sanitizedNulls: decoded.sanitizedNulls } : {}),
      kind: ['.md', '.markdown', '.mdx'].includes(extension) ? 'markdown'
        : ['.html', '.htm'].includes(extension) ? 'html' : 'text',
    };
  } finally { if (typeof source === 'string') await file.close(); }
}

/** Stream the already authorized descriptor, including PDF byte ranges. Takes ownership. */
export async function sendOpenedFile(req: Request, res: Response, file: OpenedLocalFile, resourceUrl?: string, plainHtml = false): Promise<void> {
  let stream: ReturnType<OpenedLocalFile['handle']['createReadStream']> | undefined;
  try {
    if (res.destroyed) return;
    const size = file.info.size;
    let start = 0, end = size - 1;
    const extension = path.extname(file.path).toLowerCase();
    res.type(plainHtml && ['.htm', '.html'].includes(extension) ? 'text/plain' : extension);
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Content-Security-Policy', `sandbox allow-scripts; frame-ancestors 'self'; ${previewPolicy(resourceUrl)}`);
    res.setHeader('Accept-Ranges', 'bytes');
    res.setHeader('Last-Modified', file.info.mtime.toUTCString());
    const range = req.get('range');
    // If-Range validators are not retained for no-store previews; send a complete response.
    if (range && !req.get('if-range')) {
      const match = /^bytes=(\d*)-(\d*)$/.exec(range);
      let valid = !!match && !!(match[1] || match[2]) && size > 0;
      if (match && valid) {
        if (!match[1]) {
          const suffix = Number(match[2]);
          valid = Number.isSafeInteger(suffix) && suffix > 0;
          start = Math.max(0, size - suffix);
        } else {
          start = Number(match[1]); end = match[2] ? Number(match[2]) : size - 1;
          valid = Number.isSafeInteger(start) && Number.isSafeInteger(end) && start < size && end >= start;
          end = Math.min(end, size - 1);
        }
      }
      if (!valid) { res.status(416).set('Content-Range', `bytes */${size}`).end(); return; }
      res.status(206).set('Content-Range', `bytes ${start}-${end}/${size}`);
    }
    res.setHeader('Content-Length', String(size ? end - start + 1 : 0));
    if (req.method === 'HEAD' || !size) { res.end(); return; }
    stream = file.handle.createReadStream({ autoClose: false, start, end });
    await pipeline(stream, res);
  } finally {
    stream?.destroy();
    await file.close();
  }
}

type PreviewAccess = Pick<FileAccessPolicy, 'authorize' | 'open'>;
const unavailable = async (): Promise<never> => { throw new FileAccessError('未配置文件预览范围。'); };

export function filePreviewRouter(authenticate: RequestHandler, office = new OfficePreviews(),
  authorized: (req: Request) => boolean = () => true,
  files: PreviewAccess = { authorize: unavailable, open: unavailable },
  grantAuthority: (req: Request) => () => boolean = req => () => authorized(req),
  phone?: { matches: (req: Request) => boolean; files: PreviewAccess },
  trustedOrigin?: (req: Request) => string | undefined): Router {
  const router = Router();
  const grants = new Map<string, { directory: string; document: string; expires: number; valid: () => boolean }>();
  const officePending = new Map<string, Promise<Buffer>>();
  const fileScope = (req: Request) => phone?.matches(req) ? phone.files : files;
  const renderOffice = (file: OpenedLocalFile): Promise<Buffer> => {
    const extension = path.extname(file.path).toLowerCase();
    if (!officeExtensions.has(extension)) throw new OfficePreviewError('不支持此文档格式。', 400);
    if (file.info.size > MAX_OFFICE_BYTES) throw new OfficePreviewError('文档超过 32 MiB，请下载原文件。', 413);
    const key = `${file.path}:${file.snapshotKey}`;
    const existing = officePending.get(key);
    if (existing) return existing;
    if (officePending.size >= 3) throw new OfficePreviewError('文档预览繁忙，请稍后重试。', 429);
    const work = (async () => {
      // LibreOffice requires a path. It gets only this private snapshot, never the
      // original workspace path checked earlier. Retain no completed source copy.
      const directory = await fs.mkdtemp(path.join(os.tmpdir(), 'codex-remote-preview-snapshot-'));
      try {
        await fs.chmod(directory, 0o700);
        const snapshot = path.join(directory, path.basename(file.path));
        const output = await fs.open(snapshot, 'wx', 0o600);
        try { await file.copyTo(output, MAX_OFFICE_BYTES); } finally { await output.close(); }
        return await office.read(snapshot);
      } finally { await fs.rm(directory, { recursive: true, force: true, maxRetries: 3 }); }
    })().finally(() => officePending.delete(key));
    officePending.set(key, work);
    return work;
  };
  const fail = (res: Response, error: unknown, fallback = 400) => {
    if (res.destroyed) return;
    if (res.headersSent) { res.destroy(); return; }
    if (error instanceof FileAccessError) {
      res.status(403).json({ error: error.message, reason: 'forbidden' });
      return;
    }
    if (error instanceof OfficePreviewError) {
      res.status(error.status).json(
        error.status === 413
          ? { error: error.message, reason: 'too_large' }
          : { error: error.message },
      );
      return;
    }
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      res.status(404).json({ error: '文件不存在，可能已移动或删除。', reason: 'not_found' });
      return;
    }
    res.status(fallback).json({ error: '文件不可用，请刷新重试。' });
  };
  router.use((_req, res, next) => { res.setHeader('Cache-Control', 'no-store'); next(); });
  router.get('/render/:grant/*relativePath', async (req, res) => {
    const grant = grants.get(String(req.params.grant));
    if (!grant || grant.expires <= Date.now() || !grant.valid()) {
      grants.delete(String(req.params.grant)); res.sendStatus(401); return;
    }
    const parts = req.params.relativePath;
    const filePath = path.resolve(grant.directory, Array.isArray(parts) ? parts.join('/') : parts ?? '');
    const permitted = (target: string) => {
      const within = path.relative(grant.directory, target);
      return within !== '..' && !within.startsWith(`..${path.sep}`) && !path.isAbsolute(within)
        && (within === grant.document || safePreviewResource(within));
    };
    if (!permitted(filePath)) { res.sendStatus(403); return; }
    let file: OpenedLocalFile | undefined;
    try {
      file = await files.open(filePath);
      if (!permitted(file.path)) { res.sendStatus(403); return; }
      if (!grant.valid()) { res.sendStatus(401); return; }
      res.setHeader('Access-Control-Allow-Origin', 'null');
      const origin = trustedOrigin?.(req);
      await sendOpenedFile(req, res, file, origin && `${origin}/api/file-preview/render/${req.params.grant}/`);
    } catch (error) { fail(res, error); }
    finally { await file?.close(); }
  });
  router.use(authenticate);
  router.use(async (req, res, next) => {
    try {
      const parts = req.path.startsWith('/content/') ? req.path.slice('/content/'.length) : undefined;
      const requested = normalizePreviewPath(parts === undefined ? (typeof req.query.path === 'string' ? req.query.path : '') : decodeURIComponent(parts));
      if (!requested || !path.isAbsolute(requested)) { res.status(400).json({ error: 'An absolute file path is required.' }); return; }
      res.locals.previewPath = requested;
      // A watch publishes revisions only. All content reads below open a fresh
      // authorized descriptor instead of reusing this pathname-only permission.
      if (req.path === '/watch') await fileScope(req).authorize(requested, true);
      next();
    } catch (error) { fail(res, error); }
  });
  router.use(previewWatchRouter(authorized, (requested, missing, req) => fileScope(req).authorize(requested, missing)));
  router.get('/document', async (req, res) => {
    let file: OpenedLocalFile | undefined;
    try {
      file = await fileScope(req).open(res.locals.previewPath as string);
      const pdf = await renderOffice(file);
      if (res.destroyed) return;
      res.setHeader('Content-Type', 'application/pdf');
      res.setHeader('X-Content-Type-Options', 'nosniff');
      res.setHeader('Content-Disposition', 'inline; filename="preview.pdf"');
      res.send(pdf);
    } catch (error) { fail(res, error, 422); }
    finally { await file?.close(); }
  });
  router.get('/', async (req, res) => {
    let file: OpenedLocalFile | undefined;
    try {
      file = await fileScope(req).open(res.locals.previewPath as string);
      const result = await readPreviewFile(file);
      if (result.kind === 'html' && phone?.matches(req)) result.kind = 'text';
      if (result.kind === 'html') {
        for (const [key, grant] of grants) if (grant.expires <= Date.now()) grants.delete(key);
        const key = randomUUID();
        if (grants.size >= 500) grants.delete(grants.keys().next().value!);
        grants.set(key, { directory: path.dirname(file.path), document: path.basename(file.path),
          expires: Date.now() + 15 * 60_000, valid: grantAuthority(req) });
        result.previewUrl = `/api/file-preview/render/${key}/${encodeURIComponent(result.name)}`;
      }
      if (!res.destroyed) res.json(result);
    } catch (error) { fail(res, error); }
    finally { await file?.close(); }
  });
  router.get('/content/*filePath', async (req, res) => {
    let file: OpenedLocalFile | undefined;
    try {
      file = await fileScope(req).open(res.locals.previewPath as string);
      await sendOpenedFile(req, res, file, undefined, phone?.matches(req));
    } catch (error) { fail(res, error); }
    finally { await file?.close(); }
  });
  return router;
}
