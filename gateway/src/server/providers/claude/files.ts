import fs from 'node:fs/promises';
import path from 'node:path';
import { assertLocalPath, FileAccessError, FileAccessPolicy } from '../../file-access.js';
import { fail } from './state.js';

const textExtensions = new Set(['.md', '.markdown', '.txt', '.csv', '.tsv', '.json', '.log', '.py', '.ts', '.tsx',
  '.js', '.jsx', '.mjs', '.cjs', '.kt', '.java', '.cs', '.c', '.cpp', '.cc', '.cxx', '.h', '.hpp', '.v', '.sv',
  '.sp', '.cir', '.yaml', '.yml', '.toml', '.sh', '.ps1', '.sql', '.html', '.htm', '.css', '.scss', '.xml',
  '.gradle', '.kts', '.rs', '.go', '.m', '.r', '.ini', '.cfg', '.bat', '.cmake']);
const imageTypes: Record<string, string> = { '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
  '.webp': 'image/webp', '.gif': 'image/gif', '.bmp': 'image/bmp', '.avif': 'image/avif' };
const maxText = 1024 * 1024, maxHtml = 8 * 1024 * 1024, maxImage = 8 * 1024 * 1024;
export interface ClaudeFile {
  path: string; name: string; kind: 'text' | 'markdown' | 'html' | 'image'; truncated: boolean; text?: string; url?: string;
}
function inside(root: string, file: string): boolean {
  const relative = path.relative(root, file);
  return relative !== '' && relative !== '..' && !relative.startsWith('..' + path.sep) && !path.isAbsolute(relative);
}
function allowedName(root: string, file: string): boolean {
  const parts = path.relative(root, file).split(path.sep);
  return parts.every(part => !part.startsWith('.') && !/^(?:credentials?|secrets?|tokens?)(?:[._-]|$)/i.test(part)
    && !/^id_(?:rsa|ed25519|ecdsa)(?:\.|$)/i.test(part));
}
/** Claude previews have their own project scope; never route them through the general owner file API. */
export async function readClaudeFile(rootValue: string, requested: unknown, privateDirectory?: string): Promise<ClaudeFile> {
  if (typeof requested !== 'string' || !requested || requested.length > 4096 || /[\x00-\x1f]/.test(requested)) {
    return fail(422, 'invalid_path', '文件路径无效。');
  }
  try { assertLocalPath(rootValue); }
  catch { return fail(403, 'file_outside_project', '项目路径无效。'); }
  const root = await fs.realpath(rootValue);
  const file = path.resolve(root, requested);
  if (root === path.parse(root).root || (process.platform === 'win32' && (path.isAbsolute(requested) ? requested.slice(2) : requested).includes(':'))) {
    return fail(403, 'file_outside_project', '文件路径超出项目范围。');
  }
  try { assertLocalPath(file); }
  catch { return fail(403, 'file_outside_project', '文件路径超出项目范围。'); }
  if (!inside(root, file) || !allowedName(root, file)) return fail(403, 'file_outside_project', '只能预览这条 Claude 会话所在项目中的普通文件。');
  const extension = path.extname(file).toLowerCase(), mime = imageTypes[extension];
  if (!mime && !textExtensions.has(extension) && !['makefile', 'dockerfile', 'license'].includes(path.basename(file).toLowerCase())) {
    return fail(422, 'unsupported_file', '目前支持常见代码、文本和图片预览，请在电脑打开此文件。');
  }
  const opened = await new FileAccessPolicy(async () => [root], privateDirectory ?? path.join(root, '.agentrelay-private')).open(file).catch(error => {
    if (error instanceof FileAccessError) return fail(403, 'file_outside_project', '不能预览链接、凭证或网关私有文件。');
    if ((error as NodeJS.ErrnoException)?.code === 'ENOENT') return fail(404, 'file_not_found', '项目中的文件不存在。');
    throw error;
  });
  try {
    const info = opened.info;
    if (mime && info.size > maxImage) return fail(413, 'file_too_large', '图片超过 8 MiB，请在电脑查看。');
    const isHtml = extension === '.html' || extension === '.htm';
    const data = await opened.read(mime ? maxImage : isHtml ? maxHtml : maxText), name = path.basename(file);
    if (mime) {
      if (!matchesImage(data, mime)) return fail(422, 'invalid_image', '文件内容与图片格式不匹配。');
      const size = imageSize(data, mime);
      if (!size || size[0] < 1 || size[1] < 1 || size[0] > 8192 || size[1] > 8192 || size[0] * size[1] > 24 * 1024 * 1024) {
        return fail(422, 'image_dimensions', '图片尺寸无法确认或超出预览上限，请在电脑查看。');
      }
      return { path: file, name, kind: 'image', truncated: false, url: `data:${mime};base64,${data.toString('base64')}` };
    }
    if (data.subarray(0, 8192).includes(0)) return fail(422, 'binary_file', '此文件包含二进制内容，不能作为代码预览。');
    const kind = extension === '.md' || extension === '.markdown' ? 'markdown'
      : extension === '.html' || extension === '.htm' ? 'html' : 'text';
    return { path: file, name, kind,
      truncated: info.size > data.length, text: data.toString('utf8').replace(/^\uFEFF/, '') };
  } finally { await opened.close(); }
}
function matchesImage(data: Buffer, mime: string): boolean {
  if (mime === 'image/png') return data.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));
  if (mime === 'image/jpeg') return data[0] === 255 && data[1] === 216 && data[2] === 255;
  if (mime === 'image/gif') return /^GIF8[79]a$/.test(data.subarray(0, 6).toString('ascii'));
  if (mime === 'image/bmp') return data.subarray(0, 2).toString('ascii') === 'BM';
  if (mime === 'image/webp') return data.subarray(0, 4).toString('ascii') === 'RIFF' && data.subarray(8, 12).toString('ascii') === 'WEBP';
  return data.subarray(4, 8).toString('ascii') === 'ftyp' && /avif|avis/.test(data.subarray(8, 40).toString('ascii'));
}
export function imageSize(data: Buffer, mime: string): [number, number] | undefined {
  if (mime === 'image/png' && data.length >= 24) return [data.readUInt32BE(16), data.readUInt32BE(20)];
  if (mime === 'image/gif' && data.length >= 10) return [data.readUInt16LE(6), data.readUInt16LE(8)];
  if (mime === 'image/bmp' && data.length >= 26) return [Math.abs(data.readInt32LE(18)), Math.abs(data.readInt32LE(22))];
  if (mime === 'image/jpeg') {
    for (let offset = 2; offset + 9 < data.length;) {
      if (data[offset] !== 255) return;
      const marker = data[offset + 1]!;
      if (marker === 255) { offset++; continue; }
      if (marker === 217 || marker === 218) return;
      const length = data.readUInt16BE(offset + 2);
      if (length < 2 || offset + length + 2 > data.length) return;
      if ([192, 193, 194, 195, 197, 198, 199, 201, 202, 203, 205, 206, 207].includes(marker) && length >= 8) {
        return [data.readUInt16BE(offset + 7), data.readUInt16BE(offset + 5)];
      }
      offset += length + 2;
    }
  }
  if (mime === 'image/webp' && data.length >= 30) {
    const chunk = data.subarray(12, 16).toString('ascii');
    if (chunk === 'VP8X') return [data.readUIntLE(24, 3) + 1, data.readUIntLE(27, 3) + 1];
    if (chunk === 'VP8 ' && data.subarray(23, 26).equals(Buffer.from([157, 1, 42]))) {
      return [data.readUInt16LE(26) & 16383, data.readUInt16LE(28) & 16383];
    }
    if (chunk === 'VP8L' && data[20] === 47) {
      return [(data[21]! | ((data[22]! & 63) << 8)) + 1,
        ((data[22]! >> 6) | (data[23]! << 2) | ((data[24]! & 15) << 10)) + 1];
    }
  }
  if (mime === 'image/avif') {
    const location = data.indexOf(Buffer.from('ispe'));
    if (location >= 4 && location + 16 <= data.length && data.readUInt32BE(location - 4) >= 20) {
      return [data.readUInt32BE(location + 8), data.readUInt32BE(location + 12)];
    }
  }
  return undefined;
}
