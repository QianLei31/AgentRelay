import express from 'express';
import type { ServerMessage } from '../../../shared/protocol.js';
import type { ClaudeOperation, ClaudeStatus } from '../../../shared/claude.js';
import { ProviderRpcError } from '../../../shared/provider-rpc.js';
import { unavailableModels } from './models.js';
import { ClaudeRuntimeManager } from './runtime.js';
import { readRuntimeConfiguration } from './wsl-config.js';
import type { ClaudeBackend } from './wsl-protocol.js';
import { ClaudeError, cursorString, pageSize, record } from './state.js';
import { conversationOpenElsewhere } from './session-occupancy.js';

export interface ClaudeStatusSnapshot {
  status: 'ready' | 'offline' | 'unconfigured';
  label: string;
  runtimeLabel?: string;
  message?: string;
  capabilities: Record<string, boolean>;
}

export interface ClaudeRouterOptions {
  dataDir: string;
  publish?: (message: ServerMessage) => void;
  checkWriteOrigin?: (origin: string | undefined) => void;
  manager?: ClaudeBackend;
}

function buildClaudeStatusSnapshot(raw: ClaudeStatus): ClaudeStatusSnapshot {
  const label = raw.status === 'ready'
    ? (raw.runtime?.kind === 'wsl' ? 'WSL 已就绪' : '已就绪')
    : raw.status === 'unconfigured' ? '未启用' : 'CLI 离线';
  const runtimeLabel = raw.runtime?.label;
  const message = raw.message ? raw.message.slice(0, 240) : undefined;
  return {
    status: raw.status,
    label,
    ...(runtimeLabel ? { runtimeLabel } : {}),
    ...(message ? { message } : {}),
    capabilities: { ...raw.capabilities },
  };
}

function sendReceipt(res: express.Response, receipt: ClaudeOperation) {
  if (receipt.status === 'failed' && receipt.error?.code === conversationOpenElsewhere) {
    res.status(409).json({ error: receipt.error });
  } else res.status(202).json(receipt);
}
const ACTIVE_STATUS_TTL_MS = 15_000;
const PASSIVE_STATUS_TTL_MS = 10 * 60_000;

/** Mount behind apiBoundary: every read/write uses AgentRelay's existing device session. */
export function claudeProvider(options: ClaudeRouterOptions) {
  const manager = options.manager ?? new ClaudeRuntimeManager(options.dataDir, {
    publish: conversation => options.publish?.({ type: 'event', method: 'provider/claude/conversation/changed',
      params: { provider: 'claude', conversationId: conversation.id, historyChanged: true, conversation },
      provider: 'claude' } as ServerMessage),
  });
  const emitOperation = (receipt: ClaudeOperation): ClaudeOperation => {
    options.publish?.({
      type: 'event',
      method: 'provider/claude/operation/changed',
      params: { ...receipt, provider: 'claude' },
      provider: 'claude',
    } as ServerMessage);
    return receipt;
  };
  let cachedStatus: { at: number; runtime?: 'wsl' | 'native'; value: ClaudeStatusSnapshot } | undefined;
  let statusInFlight: Promise<ClaudeStatusSnapshot> | undefined;

  async function currentRuntimeKind(): Promise<'wsl' | 'native' | undefined> {
    try {
      const config = await readRuntimeConfiguration(options.dataDir);
      return config.runtime;
    } catch {
      return undefined;
    }
  }

  async function recordActivityReady(): Promise<void> {
    const runtimeKind = (await currentRuntimeKind()) ?? cachedStatus?.runtime ?? 'native';
    const at = Date.now();
    if (cachedStatus?.value.status === 'ready' && (!cachedStatus.runtime || cachedStatus.runtime === runtimeKind)) {
      cachedStatus = { at, runtime: runtimeKind, value: cachedStatus.value };
      return;
    }
    cachedStatus = {
      at,
      runtime: runtimeKind,
      value: {
        status: 'ready',
        label: runtimeKind === 'wsl' ? 'WSL 已就绪' : '已就绪',
        capabilities: cachedStatus?.value.capabilities ?? {},
      },
    };
  }

  function clearCacheOnUnavailable(error: unknown): void {
    if (error instanceof ClaudeError && error.status === 503) {
      cachedStatus = undefined;
    }
  }

  async function withActivityStatus<T>(op: () => Promise<T>): Promise<T> {
    try {
      const result = await op();
      await recordActivityReady();
      return result;
    } catch (error) {
      clearCacheOnUnavailable(error);
      throw error;
    }
  }

  function statusSnapshot(): Promise<ClaudeStatusSnapshot> {
    const now = Date.now();
    if (cachedStatus && now >= cachedStatus.at && now - cachedStatus.at < ACTIVE_STATUS_TTL_MS) {
      return Promise.resolve(cachedStatus.value);
    }
    const probe = statusInFlight ??= (async () => {
      try {
        const raw = await manager.status();
        const value = buildClaudeStatusSnapshot(raw);
        const runtime = raw.runtime?.kind ?? await currentRuntimeKind();
        cachedStatus = { at: Date.now(), ...(runtime ? { runtime } : {}), value };
        return value;
      } catch (error) {
        const message = error instanceof ClaudeError
          ? error.message.slice(0, 240)
          : 'Claude 本机服务暂时不可用，请在 Windows 托盘检查配置与登录。';
        const fallback: ClaudeStatusSnapshot = {
          status: 'offline',
          label: 'CLI 离线',
          message,
          capabilities: {},
        };
        const runtime = await currentRuntimeKind();
        cachedStatus = { at: Date.now(), ...(runtime ? { runtime } : {}), value: fallback };
        return fallback;
      } finally {
        statusInFlight = undefined;
      }
    })();
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<ClaudeStatusSnapshot>(resolve => {
      timer = setTimeout(() => {
        resolve(cachedStatus?.value ?? { status: 'offline', label: '检查超时', capabilities: {} });
      }, 1_500);
      timer.unref?.();
    });
    return Promise.race([probe, timeout]).finally(() => {
      if (timer) clearTimeout(timer);
    });
  }

  const router = express.Router();
  router.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    if (req.method !== 'GET' && req.method !== 'HEAD') options.checkWriteOrigin?.(req.get('origin'));
    next();
  });
  router.get('/status', async (_req, res) => {
    const raw = await manager.status();
    if (raw) {
      const runtime = raw.runtime?.kind ?? await currentRuntimeKind();
      cachedStatus = { at: Date.now(), ...(runtime ? { runtime } : {}), value: buildClaudeStatusSnapshot(raw) };
    }
    res.json(raw);
  });
  router.get('/models', async (_req, res) => {
    res.json(await manager.models().catch(() => unavailableModels()));
  });
  router.get('/projects', async (_req, res) => {
    const data = await withActivityStatus(() => manager.projects());
    res.json({ provider: 'claude', data });
  });
  router.get('/conversations', async (req, res) => {
    res.json(await withActivityStatus(() => manager.list(pageSize(req.query.limit, 30), cursorString(req.query.cursor))));
  });
  router.post('/conversations', async (req, res) => { sendReceipt(res, emitOperation(await manager.create(req.body))); });
  router.get('/conversations/:id/messages', async (req, res) => {
    const view = req.query.toolView;
    res.json(await withActivityStatus(() => manager.history(req.params.id, pageSize(req.query.limit), cursorString(req.query.before),
      view === 'summary' || view === 'detail' ? view : undefined)));
  });
  router.get('/conversations/:id/file', async (req, res) => {
    const result = await manager.file(req.params.id, req.query.path);
    if (result.kind === 'html' && req.get('x-agentrelay-html') !== '1') {
      const legacyMax = 1024 * 1024;
      const clipped = typeof result.text === 'string' && result.text.length > legacyMax;
      res.json({
        ...result,
        kind: 'text',
        ...(clipped ? { text: result.text!.slice(0, legacyMax), truncated: true } : {}),
      });
      return;
    }
    res.json(result);
  });
  router.get('/conversations/:id/control', async (req, res) => {
    const { conversation, requests } = await withActivityStatus(() => manager.history(req.params.id, 1));
    res.json({ provider: 'claude', conversationId: conversation.id, conversation, requests });
  });
  router.post('/conversations/:id/send', async (req, res) => { sendReceipt(res, emitOperation(await manager.send(req.params.id, req.body))); });
  router.post('/conversations/:id/respond', async (req, res) => { res.status(202).json(emitOperation(await manager.respond(req.params.id, req.body))); });
  router.post('/conversations/:id/stop', async (req, res) => { res.status(202).json(emitOperation(await manager.stop(req.params.id, req.body))); });
  router.post('/conversations/:id/desktop', async (req, res) => { res.status(202).json(emitOperation(await manager.desktop(req.params.id, req.body))); });
  router.post('/conversations/:id/release', async (req, res) => { res.status(202).json(emitOperation(await manager.release(req.params.id, req.body))); });
  router.get('/operations/:id', async (req, res) => { res.json(await manager.getOperation(req.params.id)); });
  router.use((error: unknown, _req: express.Request, res: express.Response, next: express.NextFunction) => {
    if (res.headersSent) return next(error);
    if (error instanceof ClaudeError) res.status(error.status).json({ error: { code: error.code, message: error.message } });
    else if (error instanceof Error && error.name === 'UntrustedOriginError') {
      res.status(403).json({ error: { code: 'untrusted_origin', message: '请求来源不受信任。' } });
    } else res.status(503).json({ error: { code: 'provider_unavailable', message: 'Claude 本机服务暂时不可用，请在 Windows 托盘检查配置与登录。' } });
  });

  async function rpc(method: string, rawParams: unknown): Promise<unknown> {
    const params = record(rawParams);
    const isRead = method === 'provider/claude/operation/get';
    const checkHandoffReceipt = (receipt: ClaudeOperation): ClaudeOperation => {
      emitOperation(receipt);
      if (receipt.status === 'failed' && receipt.error?.code === conversationOpenElsewhere) {
        throw new ProviderRpcError('claude', 409, conversationOpenElsewhere, receipt.error.message, true);
      }
      return receipt;
    };
    try {
      let result: unknown;
      switch (method) {
        case 'provider/claude/create':
          result = checkHandoffReceipt(await manager.create(params));
          break;
        case 'provider/claude/send': {
          const { conversationId, ...body } = params;
          result = checkHandoffReceipt(await manager.send(conversationId, body));
          break;
        }
        case 'provider/claude/stop': {
          const { conversationId, ...body } = params;
          result = emitOperation(await manager.stop(conversationId, body));
          break;
        }
        case 'provider/claude/respond': {
          const { conversationId, ...body } = params;
          result = emitOperation(await manager.respond(conversationId, body));
          break;
        }
        case 'provider/claude/desktop': {
          const { conversationId, ...body } = params;
          result = emitOperation(await manager.desktop(conversationId, body));
          break;
        }
        case 'provider/claude/release': {
          const { conversationId, ...body } = params;
          result = emitOperation(await manager.release(conversationId, body));
          break;
        }
        case 'provider/claude/operation/get':
          result = await manager.getOperation(typeof params.opId === 'string' ? params.opId : '');
          break;
        default:
          throw new ProviderRpcError('claude', 404, 'unsupported', '不支持的 Claude 操作方法。', true);
      }
      await recordActivityReady();
      return result;
    } catch (error) {
      clearCacheOnUnavailable(error);
      if (error instanceof ProviderRpcError) throw error;
      if (error instanceof ClaudeError) {
        const definite = !(error.status === 503 && error.code === 'operation_unknown');
        throw new ProviderRpcError('claude', error.status, error.code, error.message, definite);
      }
      if (isRead) {
        throw new ProviderRpcError('claude', 503, 'provider_unavailable', 'Claude 本机服务暂时不可用，请在 Windows 托盘检查配置与登录。', true);
      }
      throw new ProviderRpcError('claude', 503, 'OPERATION_UNKNOWN', '操作结果未确认，请先核对 Claude 会话。', false);
    }
  }

  const reads = {
    list: (limit: number, cursor?: string) => withActivityStatus(() => manager.list(limit, cursor)),
    history: (id: string, limit: number, before?: string) => withActivityStatus(() => manager.history(id, limit, before, 'summary')),
  };
  async function connectionStatus(): Promise<{ status: ClaudeStatusSnapshot['status'] | 'starting'; label: string }> {
    // The normal manager.status() may start WSL, scan every local session to
    // discover projects and read quota. Device management must do none of that.
    let config: Awaited<ReturnType<typeof readRuntimeConfiguration>>;
    try {
      config = await readRuntimeConfiguration(options.dataDir);
    } catch {
      cachedStatus = undefined;
      return { status: 'offline', label: 'CLI 离线' };
    }
    if (!config.enabled) {
      cachedStatus = undefined;
      return { status: 'unconfigured', label: '未启用' };
    }
    if (cachedStatus && cachedStatus.runtime && cachedStatus.runtime !== config.runtime) {
      cachedStatus = undefined;
      return { status: 'starting', label: '已配置，连接待核实' };
    }
    const age = cachedStatus ? Date.now() - cachedStatus.at : Infinity;
    if (cachedStatus && cachedStatus.value.status !== 'unconfigured' && age >= 0 && age < PASSIVE_STATUS_TTL_MS) {
      return cachedStatus.value;
    }
    return { status: 'starting', label: '已配置，连接待核实' };
  }
  return { router, close: () => manager.close(), rpc, statusSnapshot, connectionStatus, reads };
}
