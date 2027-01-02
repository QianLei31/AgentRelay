import { mkdtemp, mkdir, writeFile, rm, symlink, link } from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { it, expect, onTestFinished } from 'vitest';
import { readClaudeFile } from './files.js';

async function fixture() {
  const root = await mkdtemp(path.join(os.tmpdir(), 'agentrelay-claude-files-')), project = path.join(root, 'project');
  await mkdir(project); onTestFinished(() => rm(root, { recursive: true, force: true }));
  return { root, project };
}
it('previews project source, markdown, and HTML with typed kinds and bounded text response', async () => {
  const { project } = await fixture();
  await writeFile(path.join(project, 'main.py'), 'print("hello")');
  await writeFile(path.join(project, 'readme.md'), '# Title');
  await writeFile(path.join(project, 'page.html'), '<script>never executed</script>');
  await writeFile(path.join(project, 'legacy.htm'), '<h1>Legacy</h1>');
  await writeFile(path.join(project, 'large.txt'), 'a'.repeat(2 * 1024 * 1024));
  await writeFile(path.join(project, 'bundle.html'), '<html>' + 'b'.repeat(2 * 1024 * 1024) + '</html>');
  expect(await readClaudeFile(project, 'main.py')).toMatchObject({ kind: 'text', text: 'print("hello")', truncated: false });
  expect(await readClaudeFile(project, 'readme.md')).toMatchObject({ kind: 'markdown', text: '# Title', truncated: false });
  expect(await readClaudeFile(project, 'page.html')).toMatchObject({ kind: 'html', text: '<script>never executed</script>', truncated: false });
  expect(await readClaudeFile(project, 'legacy.htm')).toMatchObject({ kind: 'html', text: '<h1>Legacy</h1>', truncated: false });
  const large = await readClaudeFile(project, 'large.txt');
  expect(large.truncated).toBe(true); expect(large.text!.length).toBe(1024 * 1024);
  const bundle = await readClaudeFile(project, 'bundle.html');
  expect(bundle.kind).toBe('html');
  expect(bundle.truncated).toBe(false);
  expect(bundle.text!.length).toBe(2 * 1024 * 1024 + '<html></html>'.length);
});
it('denies traversal, hidden credentials, symlink escapes and hardlinks', async () => {
  const { root, project } = await fixture();
  await writeFile(path.join(root, 'private.txt'), 'SECRET');
  await writeFile(path.join(project, '.env'), 'TOKEN=SECRET');
  await symlink(root, path.join(project, 'shortcut'), process.platform === 'win32' ? 'junction' : 'dir');
  await link(path.join(root, 'private.txt'), path.join(project, 'copy.txt'));
  for (const name of ['../private.txt', '.env', 'shortcut/private.txt', 'copy.txt']) {
    await expect(readClaudeFile(project, name)).rejects.toMatchObject({ status: 403 });
  }
});
it('accepts bounded image headers and refuses disguised or oversized image dimensions', async () => {
  const { project } = await fixture();
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/a9sAAAAASUVORK5CYII=', 'base64');
  await writeFile(path.join(project, 'ok.png'), png);
  expect((await readClaudeFile(project, 'ok.png')).url).toMatch(/^data:image\/png;base64,/);
  const big = Buffer.from(png); big.writeUInt32BE(100000, 16);
  await writeFile(path.join(project, 'big.png'), big);
  await expect(readClaudeFile(project, 'big.png')).rejects.toMatchObject({ code: 'image_dimensions' });
  await writeFile(path.join(project, 'bad.png'), '<svg onload="bad"/>');
  await expect(readClaudeFile(project, 'bad.png')).rejects.toMatchObject({ code: 'invalid_image' });
});
