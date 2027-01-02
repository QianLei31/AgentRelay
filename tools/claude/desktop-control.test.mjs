import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { activeSend, decision, installControl } from './desktop-control.mjs';

const login = { sessionId: randomUUID(), pid: 71, procStart: '1234', pidDomain: 'isolated', entrypoint: 'claude-desktop' };
const linux = (name, run) => test(name, { skip: process.platform !== 'linux', timeout: 12000 }, run);
async function fixture(t) {
  const base = await fs.mkdtemp('/tmp/agentrelay-usb-');
  const cwd = path.join(base, 'workspace');
  const registry = path.join(base, '.claude', 'sessions');
  const folder = path.join(base, 'controls');
  const marker = { ...login, cwd };
  await fs.mkdir(cwd);
  await fs.mkdir(registry, { recursive: true });
  const record = path.join(registry, '71.json');
  await fs.writeFile(record, JSON.stringify(marker));
  const transcript = path.join(base, marker.sessionId + '.jsonl');
  const control = await installControl(base, { marker, session: { file: transcript } });
  const settings = path.join(cwd, '.claude/settings.local.json');
  const name = path.join(cwd, 'relay-' + randomUUID().replaceAll('-', '') + '.png');
  const bytes = Buffer.from('synthetic image bytes');
  const opId = randomUUID();
  await fs.writeFile(name, bytes);
  assert.equal(await control.ready(), false);
  await hook('UserPromptSubmit', { prompt: 'Synthetic, local liveness check' });
  assert.equal(await control.ready(), true);
  await control.arm(opId, name, bytes);
  t.after(async () => {
    await control.close();
    await fs.rm(base, { recursive: true, force: true });
  });
  function hook(event, extra = {}) {
    return new Promise((resolve, reject) => {
      const child = execFile('/usr/bin/python3', ['-I', '-B', path.join(cwd, '.claude/agentrelay-desktop-lab.py')], {
        env: { HOME: base, PATH: '/usr/bin:/bin' }, timeout: 6000,
      }, (err, data) => {
        if (err) reject(err);
        else resolve(data.trim() ? JSON.parse(data) : null);
      });
      child.stdin.end(JSON.stringify({ session_id: login.sessionId, cwd, hook_event_name: event,
        tool_name: 'Read', tool_input: { file_path: name }, transcript_path: transcript, ...extra }));
    });
  }
  async function request(turn = opId) {
    for (let i = 0; i < 80; i++) {
      const [row] = await control.approvals(turn);
      if (row) return row;
      await delay(25);
    }
    throw Error('no request');
  }
  return { base, folder, transcript, opId, control, settings, marker, hook, request, record, name };
}

test('only the most recent on-session mobile turn can be stopped', () => {
  const sent = { sessionId: login.sessionId, type: 'user', turnOrigin: 'peer', id: 'one' };
  const recognized = r => r === sent ? { messageId: 'one' } : undefined;
  assert.equal(activeSend([sent, { type: 'assistant' }], login.sessionId, null, recognized), 'one');
  assert.equal(activeSend([sent], randomUUID(), null, recognized), undefined);
  for (const newer of [{ ...sent, turnOrigin: 'human' }, { ...sent, id: 'two' }])
    assert.equal(activeSend([sent, newer], login.sessionId, null, recognized), undefined);
});
test('expired permissions, wrong turn, stale approval ID and nonboolean input fail closed', () => {
  const request = { id: 'one', opId: 'current', expires: Date.now() + 3000 };
  const body = { turn: 'current', requestId: 'one', action: 'respond', allow: false };
  assert.equal(decision(request, body), 'deny');
  assert.throws(() => decision({ ...request, expires: 1 }, body));
  for (const patch of [{ turn: 'other' }, { requestId: 'other' }, { allow: 'true' }, { action: 'send' }])
    assert.throws(() => decision(request, { ...body, ...patch }));
});

linux('a live hook defers to desktop on wrong image, tool, session, changed bytes or process identity', async t => {
  const f = await fixture(t);
  assert.equal((await f.hook('PreToolUse')).hookSpecificOutput.permissionDecision, 'ask');
  for (const extra of [{ session_id: randomUUID() }, { cwd: '/' }, { tool_name: 'Write' }, { agent_id: 'child' },
    { tool_input: { file_path: '/tmp/other.png' } }]) assert.equal(await f.hook('PreToolUse', extra), null);
  await fs.writeFile(f.record, JSON.stringify({ ...f.marker, procStart: '5678' }));
  assert.equal(await f.hook('PreToolUse'), null);
  await fs.writeFile(f.record, JSON.stringify(f.marker));
  await fs.writeFile(f.name, 'changed');
  assert.equal(await f.hook('PreToolUse'), null);
});
for (const allow of [true, false]) linux('one native decision, no replay: ' + (allow ? 'allow' : 'deny'), async t => {
  const f = await fixture(t);
  const completion = f.hook('PermissionRequest');
  const { id } = await f.request();
  assert.deepEqual(await f.control.approvals(randomUUID()), []);
  const action = { action: 'respond', requestId: id, allow, turn: f.opId };
  const winners = await Promise.allSettled([f.control.respond(action), f.control.respond(action)]);
  assert.equal(winners.filter(x => x.status === 'fulfilled').length, 1);
  const result = (await completion).hookSpecificOutput.decision;
  assert.equal(result.behavior, allow ? 'allow' : 'deny');
  assert.equal(result.updatedPermissions, undefined);
  await assert.rejects(() => f.control.respond(action));
});
linux('permission stop waits for both the decision and the native Interrupt hook', async t => {
  const f = await fixture(t);
  const completion = f.hook('PermissionRequest');
  await f.request();
  const response = f.control.respond({ action: 'stop', turn: f.opId });
  const result = (await completion).hookSpecificOutput.decision;
  assert.equal(result.behavior, 'deny');
  assert.equal(result.interrupt, true);
  await f.hook('Interrupt', { source: 'system' });
  await response;
});
linux('an interrupt marker is single use, exact, and cannot consume another prompt', async t => {
  const f = await fixture(t);
  await f.control.interrupt(async prompt => {
    assert.equal(await f.hook('UserPromptSubmit', { prompt: prompt + 'x' }), null);
    assert.equal(await f.hook('UserPromptSubmit', { prompt, session_id: randomUUID() }), null);
    assert.equal((await f.hook('UserPromptSubmit', { prompt })).continue, false);
    assert.equal(await f.hook('UserPromptSubmit', { prompt }), null);
  }, async () => true);
  assert.equal(await f.control.ready(), true);
  await f.control.close();
  await assert.rejects(fs.lstat(f.settings), { code: 'ENOENT' });
});
linux('manual edits survive removal and prevent further control', async t => {
  const f = await fixture(t);
  await fs.writeFile(f.settings, '{}');
  assert.equal(await f.control.ready(), false);
  await f.control.close();
  assert.equal(await fs.readFile(f.settings, 'utf8'), '{}');
});

function nativeTurn() {
  return { sessionId: login.sessionId, type: 'user', origin: { kind: 'human' }, turnOrigin: 'human',
    entrypoint: 'claude-desktop', promptSource: 'sdk', uuid: randomUUID(), message: { role: 'user', content: 'test' } };
}

async function questionFixture(t, peer = false) {
  const f = await fixture(t);
  const cwd = path.join(f.marker.cwd, 'config');
  await fs.mkdir(cwd);
  const turn = { ...nativeTurn(), cwd, ...(peer ? { turnOrigin: 'peer', isMeta: true, promptSource: 'system',
    origin: { kind: 'peer', from: 'AgentRelay', msg_id: f.opId } } : {}) };
  const options = [{ label: 'Teal', description: 'Blue-green' }, { label: 'Amber', description: 'Orange' }];
  const input = { questions: [{ question: 'Color?', header: 'Palette', options, multiSelect: false },
    { question: 'Next?', header: 'Colors', options, multiSelect: true }], metadata: { source: 'test' } };
  const tool = { type: 'tool_use', name: 'AskUserQuestion', id: 'toolu_123', input };
  const row = { type: 'assistant', sessionId: login.sessionId, cwd, message: { content: [tool] } };
  await fs.writeFile(f.transcript, JSON.stringify(turn) + '\n' + JSON.stringify(row) + '\n');
  const action = { cwd, tool_name: tool.name, tool_input: input, tool_use_id: tool.id };
  const owner = peer ? f.opId : turn.uuid;
  const launch = () => f.hook('PreToolUse', action);
  return { ...f, action, owner, input, launch };
}

for (const peer of [false, true]) linux('answers the original desktop question exactly once in a child directory, peer=' + peer, async t => {
  const f = await questionFixture(t, peer);
  const completion = f.launch();
  const card = await f.request(f.owner);
  assert.equal(card.toolName, 'AskUserQuestion');
  assert.equal(card.questions.length, 2);
  assert.equal(card.questions[0].options[1].label, 'Amber');
  assert.equal(card.questions[1].multiSelect, true);
  const send = { action: 'respond', turn: f.owner, requestId: card.id, toolUseId: card.toolUseId, allow: true };
  const answers = { 'Color?': 'Teal', 'Next?': ['Amber', 'Teal'] };
  await assert.rejects(f.control.respond(send));
  await assert.rejects(f.control.respond({ ...send, answers, requestId: randomUUID() }));
  await assert.rejects(f.control.respond({ ...send, answers, toolUseId: 'wrong' }));
  const results = await Promise.allSettled([f.control.respond({ ...send, answers }), f.control.respond({ ...send, answers })]);
  assert.equal(results.filter(r => r.status === 'fulfilled').length, 1);
  assert.deepEqual(await completion, { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'allow',
    updatedInput: { ...f.input, answers: { 'Color?': 'Teal', 'Next?': 'Amber, Teal' } } } });
  assert.deepEqual(await f.control.approvals(f.owner), []);
});

linux('desktop question rejection or stop never supplies answers or command permissions', async t => {
  for (const stop of [false, true]) {
    const f = await questionFixture(t);
    const completion = f.launch();
    const card = await f.request(f.owner);
    await f.control.respond({ action: stop ? 'stop' : 'respond', turn: f.owner,
      requestId: card.id, toolUseId: card.toolUseId, allow: false });
    const output = await completion;
    if (stop) assert.equal(output.continue, false);
    else assert.equal(output.hookSpecificOutput.permissionDecision, 'deny');
    assert.equal(output.hookSpecificOutput?.updatedInput, undefined);
  }
});

linux('leaves unverified questions and stale desktop selections to the host', async t => {
  const f = await questionFixture(t);
  assert.equal(await f.hook('PermissionRequest', f.action), null);
  assert.equal(await f.hook('PreToolUse', { ...f.action, cwd: f.base }), null);
  assert.equal(await f.hook('PreToolUse', { ...f.action, session_id: randomUUID() }), null);
  const completion = f.launch();
  const card = await f.request(f.owner);
  await fs.appendFile(f.transcript, JSON.stringify({ type: 'user', sessionId: login.sessionId, message: { content: [
    { type: 'tool_result', tool_use_id: card.toolUseId, content: 'answered already' }] } }) + '\n');
  const attempt = f.control.respond({ action: 'respond', turn: f.owner, requestId: card.id, toolUseId: card.toolUseId,
    allow: true, answers: { 'Color?': 'Amber', 'Next?': 'custom' } });
  assert.equal(await completion, null);
  await assert.rejects(attempt, /unknown outcome/);
});
test('stops the current desktop turn without trusting other peers or SDK metadata', () => {
  const first = nativeTurn(), latest = nativeTurn();
  const current = rows => activeSend(rows, login.sessionId, new Map(), () => undefined);
  assert.equal(current([first, latest]), latest.uuid);
  assert.equal(current([first, { ...latest, isCompactSummary: true }]), first.uuid);
  assert.equal(current([first, { ...latest, isVisibleInTranscriptOnly: true }]), first.uuid);
  assert.equal(current([first, { ...latest, isSidechain: true }]), first.uuid);
  for (const mismatch of [{ isMeta: true }, { entrypoint: 'claude-cli' }, { agent_id: 'sub' }, { uuid: 'unknown' },
    { origin: { kind: 'peer' }, turnOrigin: 'peer' }]) assert.equal(current([first, { ...latest, ...mismatch }]), undefined);
});

linux('Bash approval displays the actual tool input and follows a desktop-initiated turn', async t => {
  const f = await fixture(t);
  const human = { ...nativeTurn(), cwd: f.marker.cwd };
  const args = { command: 'printf "%s" green', description: 'demo' };
  const action = { tool_name: 'Bash', tool_input: args };
  const tool = { type: 'tool_use', name: 'Bash', input: args, id: 'tool-demo' };
  const assistant = { type: 'assistant', sessionId: login.sessionId, message: { content: [tool] } };
  const write = (...rows) => fs.writeFile(f.transcript, rows.map(r => JSON.stringify(r)).join('\n') + '\n');
  await write(human, assistant);
  // Even an old Desktop process retaining the former pre-hook must receive
  // no decision. Only a genuine PermissionRequest opens an approval card.
  assert.equal(await f.hook('PreToolUse', action), null);
  assert.deepEqual(await f.control.approvals(human.uuid), []);
  const completion = f.hook('PermissionRequest', action);
  const request = await f.request(human.uuid);
  assert.equal(request.toolName, 'Bash');
  assert.deepEqual(request.input, args);
  await f.control.respond({ action: 'respond', turn: human.uuid, requestId: request.id, allow: true });
  assert.deepEqual((await completion).hookSpecificOutput.decision, { behavior: 'allow' });
  await write(human, assistant, { ...human, uuid: randomUUID() });
  assert.equal(await f.hook('PermissionRequest', action), null);
  await write(human, assistant);
  assert.equal(await f.hook('PermissionRequest', { ...action, tool_input: { command: 'printf different' } }), null);
  assert.equal(await f.hook('PermissionRequest', { ...action, transcript_path: '/tmp/other' }), null);
});

linux('production follows native permissions without registering any Bash pre-hook', async t => {
  const root = await fs.mkdtemp('/tmp/agentrelay-policy-');
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const cwd = path.join(root, 'workspace'), base = path.join(root, 'lease');
  await fs.mkdir(cwd);
  await fs.mkdir(base, { mode: 0o700 });
  const control = await installControl(base, { marker: { ...login, cwd }, session: {
    file: path.join(root, login.sessionId + '.jsonl'), project: { cwd } } }, true);
  try {
    const config = JSON.parse(await fs.readFile(path.join(cwd, '.claude/settings.local.json'), 'utf8'));
    assert.deepEqual(Object.keys(config), ['hooks']);
    const matches = (event, name) => config.hooks[event].some(row => new RegExp(row.matcher).test(name));
    assert.equal(matches('PreToolUse', 'Bash'), false);
    assert.equal(matches('PreToolUse', 'Read'), false);
    assert.equal(matches('PreToolUse', 'AskUserQuestion'), true);
    assert.equal(matches('PermissionRequest', 'Bash'), true);
    assert.equal(matches('PermissionRequest', 'BashOutput'), false);
    assert.equal(matches('PermissionRequest', 'AskUserQuestion'), false);
    assert.ok(config.hooks.Interrupt && config.hooks.UserPromptSubmit);
  } finally { await control.close(); }
  await assert.rejects(fs.lstat(path.join(cwd, '.claude/settings.local.json')), { code: 'ENOENT' });
});

linux('a loaded production hook leaves Auto commands alone and accepts only native prompts, answers and explicit stop', async t => {
  const root = await fs.mkdtemp('/tmp/agentrelay-production-');
  const cwd = path.join(root, 'project'), base = path.join(root, 'lease');
  const marker = { ...login, cwd };
  const transcript = path.join(root, login.sessionId + '.jsonl');
  const sessions = path.join(root, '.claude/sessions');
  await fs.mkdir(sessions, { recursive: true });
  await fs.writeFile(path.join(sessions, '71.json'), JSON.stringify(marker));
  await fs.mkdir(cwd);
  await fs.mkdir(base, { mode: 0o700 });
  const session = { project: { cwd }, file: transcript };
  const control = await installControl(base, { marker, session }, true);
  t.after(async () => { await control.close(); await fs.rm(root, { recursive: true, force: true }); });
  const config = JSON.parse(await fs.readFile(path.join(cwd, '.claude/settings.local.json'), 'utf8'));
  const send = async (event, data) => {
    const hooks = config.hooks[event].filter(rule => !rule.matcher || new RegExp(rule.matcher).test(data.tool_name));
    if (!hooks.length) return null;
    assert.equal(hooks.length, 1);
    const command = hooks[0].hooks[0].command;
    return new Promise((resolve, reject) => {
      const child = execFile('/bin/sh', ['-c', command], { cwd, env: { HOME: root, PATH: '/usr/bin:/bin' },
        timeout: 6000 }, (error, output) => {
        if (error) reject(error);
        else resolve(output.trim() ? JSON.parse(output) : null);
      });
      child.stdin.end(JSON.stringify({ session_id: login.sessionId, cwd, hook_event_name: event,
        transcript_path: transcript, permission_mode: 'auto', ...data }));
    });
  };
  const user = { ...nativeTurn(), cwd };
  const pending = async () => {
    for (let i = 0; i < 80; i++) {
      const [request] = await control.approvals(user.uuid);
      if (request) return request;
      await delay(25);
    }
    throw Error('no verified production prompt');
  };
  const call = async (name, id, input) => {
    await fs.appendFile(transcript, JSON.stringify({ type: 'assistant', sessionId: login.sessionId, cwd,
      message: { content: [{ type: 'tool_use', name, id, input }] } }) + '\n');
    return { tool_name: name, tool_input: input };
  };
  await fs.writeFile(transcript, JSON.stringify(user) + '\n');
  assert.equal(await send('UserPromptSubmit', { prompt: 'check policy' }), null);
  assert.equal(await control.ready(), true);
  const ordinary = await call('Bash', 'ordinary', { command: 'printf ordinary' });
  assert.equal(await send('PreToolUse', ordinary), null);
  assert.deepEqual(await control.approvals(user.uuid), []);
  const native = await call('Bash', 'native', { command: 'printf reviewed' });
  const permission = send('PermissionRequest', native);
  const prompt = await pending();
  assert.equal(prompt.toolUseId, 'native');
  await control.respond({ turn: user.uuid, requestId: prompt.id, action: 'respond', allow: true });
  assert.deepEqual((await permission).hookSpecificOutput.decision, { behavior: 'allow' });
  const q = await call('AskUserQuestion', 'q', { questions: [{ question: 'Which?', options: [
    { label: 'Green' }, { label: 'Blue' }], multiSelect: false }] });
  const asking = send('PreToolUse', { ...q, tool_use_id: 'q' });
  const card = await pending();
  await control.respond({ turn: user.uuid, requestId: card.id, toolUseId: card.toolUseId,
    action: 'respond', allow: true, answers: { 'Which?': 'Blue' } });
  assert.deepEqual((await asking).hookSpecificOutput.updatedInput.answers, { 'Which?': 'Blue' });
  await control.interrupt(async prompt => {
    assert.equal((await send('UserPromptSubmit', { prompt })).continue, false);
  }, async () => true);
  assert.equal(await send('PreToolUse', ordinary), null);
  assert.deepEqual(await control.approvals(user.uuid), []);
});

linux('natural Bash prompts survive repeated commands in a nested project without approving on the user’s behalf', async t => {
  const f = await fixture(t);
  const cwd = path.join(f.marker.cwd, 'config');
  await fs.mkdir(cwd);
  const turn = { ...nativeTurn(), cwd };
  const input = { command: 'printf OK' };
  const use = id => ({ type: 'assistant', sessionId: login.sessionId, message: { content: [
    { type: 'tool_use', id, name: 'Bash', input }] } });
  const result = id => ({ type: 'user', sessionId: login.sessionId, message: { content: [
    { type: 'tool_result', tool_use_id: id, content: 'done' }] } });
  const rows = [turn, use('first'), result('first'), use('second')];
  await fs.writeFile(f.transcript, rows.map(row => JSON.stringify(row)).join('\n') + '\n');
  const action = { cwd, tool_name: 'Bash', tool_input: input };
  for (const mode of ['auto', 'default', 'acceptEdits', 'plan']) {
    assert.equal(await f.hook('PreToolUse', { ...action, permission_mode: mode }), null);
  }
  assert.deepEqual(await f.control.approvals(turn.uuid), []);
  assert.equal(await f.hook('PermissionRequest', { ...action, cwd: f.base }), null);
  const pending = f.hook('PermissionRequest', action);
  const card = await f.request(turn.uuid);
  assert.equal(card.toolUseId, 'second');
  assert.deepEqual(card.input, { command: input.command, cwd });
  await f.control.respond({ action: 'respond', turn: turn.uuid, requestId: card.id, allow: false });
  const decision = (await pending).hookSpecificOutput.decision;
  assert.equal(decision.behavior, 'deny');
  assert.equal(decision.updatedPermissions, undefined);
  await fs.appendFile(f.transcript, JSON.stringify(result('second')) + '\n');
  assert.equal(await f.hook('PermissionRequest', action), null);
});

linux('waits for delayed native evidence once and rejects a stale command after a prompt change', async t => {
  const f = await fixture(t);
  const turn = { ...nativeTurn(), cwd: f.marker.cwd };
  const input = { command: 'echo TEST-LATE' };
  const assistant = { type: 'assistant', sessionId: login.sessionId, message: {
    content: [{ type: 'tool_use', name: 'Bash', input, id: 'late-usage' }] } };
  await fs.writeFile(f.transcript, JSON.stringify(turn) + '\n');
  const hook = f.hook('PermissionRequest', { tool_name: 'Bash', tool_input: input });
  await delay(250);
  assert.deepEqual(await f.control.approvals(turn.uuid), []);
  await fs.appendFile(f.transcript, JSON.stringify(assistant) + '\n');
  const request = await f.request(turn.uuid);
  assert.deepEqual(request.input, input);
  await fs.appendFile(f.transcript, JSON.stringify({ ...turn, uuid: randomUUID() }) + '\n');
  const attempt = f.control.respond({ action: 'respond', turn: turn.uuid, requestId: request.id, allow: true });
  assert.equal(await hook, null);
  await assert.rejects(attempt, /unknown outcome/);
});

linux('a replacement lab reuses the same path and starts unverified until a fresh native hook arrives', async t => {
  const f = await fixture(t);
  const saved = await fs.readFile(f.settings, 'utf8');
  await f.control.close();
  const other = await fs.mkdtemp('/tmp/agentrelay-usb-');
  const second = await installControl(other, { marker: f.marker, session: { file: f.transcript } });
  try {
    assert.equal(await fs.readFile(f.settings, 'utf8'), saved);
    assert.equal(await second.ready(), false);
    assert.equal(await f.hook('UserPromptSubmit', { prompt: 'next session' }), null);
    assert.equal(await second.ready(), true);
  } finally { await second.close(); await fs.rm(other, { recursive: true, force: true }); }
});

linux('merges into pre-existing settings.local.json permissions and restores exact bytes on close', async t => {
  const root = await fs.mkdtemp('/tmp/agentrelay-merge-');
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const cwd = path.join(root, 'workspace'), base = path.join(root, 'lease');
  const localDir = path.join(cwd, '.claude');
  const settings = path.join(localDir, 'settings.local.json');
  const originalSettings = JSON.stringify({
    permissions: {
      allow: ['WebSearch', 'WebFetch(domain:example.com)'],
    },
  }, null, 2) + '\n';
  await fs.mkdir(localDir, { recursive: true });
  await fs.writeFile(settings, originalSettings, { mode: 0o600 });
  await fs.mkdir(base, { mode: 0o700 });
  const control = await installControl(base, {
    marker: { ...login, cwd },
    session: { file: path.join(root, login.sessionId + '.jsonl'), project: { cwd } },
  }, true);
  try {
    const merged = JSON.parse(await fs.readFile(settings, 'utf8'));
    assert.deepEqual(merged.permissions, { allow: ['WebSearch', 'WebFetch(domain:example.com)'] });
    assert.ok(merged.hooks.PermissionRequest && merged.hooks.Interrupt && merged.hooks.UserPromptSubmit);
  } finally {
    await control.close();
  }
  assert.equal(await fs.readFile(settings, 'utf8'), originalSettings);
});

linux('recovers cleanly from stale AgentRelay symlink and leftover hooks after an unclean exit', async t => {
  const root = await fs.mkdtemp('/tmp/agentrelay-stale-');
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const cwd = path.join(root, 'workspace');
  const lease1 = path.join(root, 'lease-old'), lease2 = path.join(root, 'lease-new');
  const localDir = path.join(cwd, '.claude');
  const settings = path.join(localDir, 'settings.local.json');
  const originalSettings = JSON.stringify({ permissions: { allow: ['WebSearch'] } }, null, 2) + '\n';
  await fs.mkdir(localDir, { recursive: true });
  await fs.writeFile(settings, originalSettings, { mode: 0o600 });
  await fs.mkdir(lease1, { mode: 0o700 });
  await fs.mkdir(lease2, { mode: 0o700 });
  // First control attaches then simulates crash (never calls close(), leaving symlink + hooks behind).
  await installControl(lease1, {
    marker: { ...login, cwd },
    session: { file: path.join(root, login.sessionId + '.jsonl'), project: { cwd } },
  }, true);
  const control2 = await installControl(lease2, {
    marker: { ...login, cwd },
    session: { file: path.join(root, login.sessionId + '.jsonl'), project: { cwd } },
  }, true);
  try {
    const merged = JSON.parse(await fs.readFile(settings, 'utf8'));
    assert.deepEqual(merged.permissions, { allow: ['WebSearch'] });
    assert.equal(merged.hooks.PermissionRequest.length, 1);
  } finally {
    await control2.close();
  }
  assert.deepEqual(JSON.parse(await fs.readFile(settings, 'utf8')), { permissions: { allow: ['WebSearch'] } });
});

linux('refuses conflicting user-authored PermissionRequest Bash hook and leaves file untouched', async t => {
  const root = await fs.mkdtemp('/tmp/agentrelay-conflict-');
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const cwd = path.join(root, 'workspace'), base = path.join(root, 'lease');
  const localDir = path.join(cwd, '.claude');
  const settings = path.join(localDir, 'settings.local.json');
  const custom = JSON.stringify({
    permissions: { allow: ['WebSearch'] },
    hooks: { PermissionRequest: [{ matcher: '^Bash$', hooks: [{ type: 'command', command: '/usr/local/bin/my-guard.sh' }] }] },
  }, null, 2);
  await fs.mkdir(localDir, { recursive: true });
  await fs.writeFile(settings, custom, { mode: 0o600 });
  await fs.mkdir(base, { mode: 0o700 });
  await assert.rejects(
    installControl(base, {
      marker: { ...login, cwd },
      session: { file: path.join(root, login.sessionId + '.jsonl'), project: { cwd } },
    }, true),
    /Conflicting project hooks/,
  );
  assert.equal(await fs.readFile(settings, 'utf8'), custom);
});
