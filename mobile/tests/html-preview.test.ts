import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { historyFile } from '../src/history-media';
import { acquireHistoryFile } from '../src/history-file-cache';

test('historyFile recognizes local .html and .htm files across codex, antigravity, and claude', () => {
  assert.deepEqual(historyFile('E:/Reports/dashboard.html', '', 'codex'), { path: 'E:/Reports/dashboard.html', type: 'html' });
  assert.deepEqual(historyFile('report.htm', 'E:\\Projects\\Demo', 'codex'), { path: 'E:/Projects/Demo/report.htm', type: 'html' });
  assert.deepEqual(historyFile('file:///D:/Output/Chart%201.HTML', '', 'antigravity'), { path: 'D:/Output/Chart 1.HTML', type: 'html' });
  assert.deepEqual(historyFile('./dist/preview.HTM', 'D:/Workspace', 'antigravity'), { path: 'D:/Workspace/dist/preview.HTM', type: 'html' });
  assert.deepEqual(historyFile('public/index.html', '/home/dev/app', 'claude'), { path: '/home/dev/app/public/index.html', type: 'html' });
  assert.deepEqual(historyFile('C:/Projects/App/page.htm#L5', 'C:/Projects/App', 'claude'), { path: 'C:/Projects/App/page.htm', type: 'html' });
});

test('historyFile rejects remote, UNC, scheme, and unscoped HTML paths', () => {
  const invalid = [
    'https://example.com/report.html',
    'http://127.0.0.1:8080/report.html',
    '//server/share/report.html',
    'file://server/share/report.html',
    'javascript:alert(1).html',
    'data:text/html,<h1>x</h1>',
    '/api/file-preview/content/report.html',
    'file:///D:/report.html?download=1',
    'bad%00page.html',
    'fake.html.exe',
  ];
  for (const provider of ['codex', 'antigravity', 'claude'] as const) {
    for (const href of invalid) {
      assert.equal(historyFile(href, 'C:/project', provider), undefined, `${provider}: ${href}`);
    }
  }
  assert.equal(historyFile('report.html', '', 'codex'), undefined);
  assert.equal(historyFile('report.html', '', 'antigravity'), undefined);
  assert.equal(historyFile('/home/dev/report.html', '', 'codex'), undefined);
  assert.equal(historyFile('/home/dev/report.html', '', 'antigravity'), undefined);
});

test('acquireHistoryFile caches html payloads cleanly without decoding as image', async () => {
  const key = 'synthetic-html-preview-' + Date.now();
  const handle = acquireHistoryFile(key, async () => ({
    type: 'html',
    name: 'report.html',
    text: '<!doctype html><h1>Safe</h1>',
    truncated: false,
  }));
  const loaded = await handle.promise;
  assert.deepEqual(loaded, {
    type: 'html',
    name: 'report.html',
    text: '<!doctype html><h1>Safe</h1>',
    truncated: false,
  });
  handle.release();

  const largeHtml = '<!doctype html><img src="data:image/png;base64,' + 'A'.repeat(6_600_000) + '">';
  const largeHandle = acquireHistoryFile('synthetic-large-html-' + Date.now(), async () => ({
    type: 'html',
    name: 'preview.html',
    text: largeHtml,
    truncated: false,
  }));
  const loadedLarge = await largeHandle.promise;
  assert.equal(loadedLarge.type, 'html');
  assert.equal(loadedLarge.type === 'html' ? loadedLarge.text.length : 0, largeHtml.length);
  largeHandle.release();
});

test('mobile/index.html preserves strict CSP without script unsafe-inline or weakened directives', () => {
  const indexHtml = readFileSync(new URL('../index.html', import.meta.url), 'utf8');
  assert.match(indexHtml, /script-src 'self'/);
  assert.match(indexHtml, /object-src 'none'/);
  assert.match(indexHtml, /frame-src 'none'/);
  assert.match(indexHtml, /base-uri 'none'/);
  assert.match(indexHtml, /form-action 'none'/);
});
