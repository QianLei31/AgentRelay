import { HistoryPagination } from './history-pagination';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { ClaudeConversation, ClaudeEffort, ClaudeHistory, ClaudeModel, ClaudePermissionMode, ClaudeStatus } from '../../gateway/src/shared/claude';
import type { CodexChannel } from './codex-channel';
import { gateway, isGatewayReadInterrupted, nextInterruptedReadDelay } from './gateway';
import { createClaudeTransport } from './provider-actions';
import { readChatHistoryCache, useChatHistoryCacheWriter } from './history-cache';
import { claudeModelPicker, type MobileClaudeModel } from './claude-model-label';
import { CLAUDE_FOLLOW } from '../../gateway/src/shared/claude';
import { useClaudeDraft } from './claude-draft';
import { type DraftImage, claudeImageAttachments, discardDraftImages, importDraftImages, maxClaudeImages } from './codex-images';
import { claudeEffortOptions, claudeHandoffToken, claudePromptLimit, claudeRuntimeKey, claudeStorageScope, mergeClaudeHistory, validClaudeHistory, visibleClaudeMessages } from './claude-contract';
import { useClaudeOperation } from './claude-operations';
import type { ConversationRef } from './conversation-ref';
import type { ChatActions, ChatMessageModel, ChatModel, ThreadSummaryModel } from './ui/types';

export function claudeRow(row: ClaudeConversation, origin: string): ThreadSummaryModel {
  return { id: row.id, agent: 'claude', ref: { gateway: origin, provider: 'claude', conversationId: row.id, scope: claudeStorageScope(row.runtime) },
    title: row.title, project: row.project.name, cwd: row.project.cwd, updatedAt: Date.parse(row.updatedAt) || 0, state: row.status };
}

export function shouldPollClaudeFallback(now: number, lastReadAt: number, active: boolean): boolean {
  return now - lastReadAt >= (active ? 3000 : 8000);
}
function watchClaude(channel: CodexChannel, receive: (id: string, conversation?: ClaudeConversation) => void) {
  return channel.subscribe(frame => {
    if (frame.type !== 'event' || frame.method !== 'provider/claude/conversation/changed') return;
    const params = frame.params as { provider?: unknown; conversationId?: unknown; conversation?: ClaudeConversation } | undefined;
    if (params?.provider === 'claude' && typeof params.conversationId === 'string') receive(params.conversationId, params.conversation);
  }, 'claude');
}
type ClaudeProviderPhase = ClaudeStatus['status'] | 'checking' | 'old-gateway' | 'error';

export function useClaudeList(channel: CodexChannel, origin: string | undefined, connected: boolean, inChat = false, showModels = true) {
  const [providerStatus, setProviderStatus] = useState<{ origin: string; value?: ClaudeStatus }>();
  const status = providerStatus?.origin === origin ? providerStatus?.value : undefined;
  const [models, setModels] = useState<MobileClaudeModel[]>([]);
  const [effortGateway, setEffortGateway] = useState<string>();
  const [rows, setRows] = useState<ClaudeConversation[]>([]);
  const [cursor, setCursor] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState('');
  const [phase, setPhase] = useState<ClaudeProviderPhase>('checking');
  const [retry, setRetry] = useState(0);
  const [runtime, setRuntime] = useState<{ origin: string; key: string; scope: string }>();
  const runtimeKey = runtime?.origin === origin ? runtime?.key : undefined;
  const scope = runtime?.origin === origin ? runtime?.scope : undefined;
  const generation = useRef(0);
  const readPending = useRef(false);
  const seen = useRef(new Set<string>());
  const read = useCallback(async (next?: string) => {
    if (!origin || !connected || readPending.current || !status?.capabilities.list) return;
    const token = generation.current;
    readPending.current = true; setLoading(true);
    try {
      const result = await gateway.listClaudeConversations({ gateway: origin, cursor: next, limit: 50 });
      if (token !== generation.current) return;
      if (result.provider !== 'claude' || !Array.isArray(result.data)) throw new Error('Claude 会话列表格式无效。');
      if (!next) seen.current.clear(); else seen.current.add(next);
      setCursor(result.nextCursor && !seen.current.has(result.nextCursor) ? result.nextCursor : null);
      setRows(old => {
        const merged = new Map((next ? old : []).map(row => [row.id, row]));
        for (const row of result.data) merged.set(row.id, row);
        return [...merged.values()].sort((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt));
      });
      setError('');
    } catch (failure) { if (token === generation.current) setError((failure as Error).message || '暂时无法读取 Claude 会话。'); }
    finally { if (token === generation.current) { readPending.current = false; setLoading(false); } }
  }, [connected, origin, runtimeKey, status?.capabilities.list]);
  useEffect(() => {
    generation.current++;
    readPending.current = false; seen.current.clear(); setRows([]); setCursor(null); setProviderStatus(undefined); setRuntime(undefined); setModels([]); setLoading(false); setError('');
    setPhase('checking');
  }, [origin]);
  useEffect(() => {
    generation.current++;
    readPending.current = false; seen.current.clear(); setRows([]); setCursor(null); setLoading(false); setError('');
  }, [runtimeKey]);
  const statusGeneration = useRef(0);
  const checkStatus = useCallback(async (valid: () => boolean) => {
    if (!connected || !origin) return;
    const sequence = ++statusGeneration.current;
    try {
      const value = await gateway.getClaudeStatus({ gateway: origin });
      if (!valid() || sequence !== statusGeneration.current) return;
      if (value.provider !== 'claude') throw new Error('Claude 状态格式无效。');
      setProviderStatus({ origin, value });
      if (value.runtime || value.status === 'ready') setRuntime({ origin, key: claudeRuntimeKey(value.runtime), scope: claudeStorageScope(value.runtime) });
      setPhase(value.status);
    } catch (failure) {
      if (valid() && sequence === statusGeneration.current) {
        setProviderStatus({ origin });
        setPhase((failure as { code?: string }).code === 'GATEWAY_UNSUPPORTED' ? 'old-gateway' : 'error');
      }
    }
  }, [connected, origin]);
  useEffect(() => {
    if (!connected || !origin) return;
    let current = true;
    void checkStatus(() => current);
    return () => { current = false; };
  }, [checkStatus, connected, origin, retry]);
  useEffect(() => { setModels([]); setEffortGateway(undefined); }, [runtimeKey]);
  useEffect(() => {
    if (!connected || !origin || !showModels || status?.status !== 'ready') return;
    let current = true, busy = false;
    const refresh = async () => {
      if (busy || document.hidden) return;
      busy = true;
      try {
        const value = await gateway.listClaudeModels({ gateway: origin });
        if (!current || value.provider !== 'claude' || !Array.isArray(value.data) ||
            (value.runtimeKey && value.runtimeKey !== status.runtime?.key)) return;
        const hint = value.source === 'fallback' ? '暂时无法读取模型列表，可继续跟随电脑端。'
          : value.cliVersion && /^2\.1\.\d+$/.test(value.cliVersion) && Number(value.cliVersion.split('.')[2]) < 354 &&
            !value.data.some(item => item.id === 'claude-opus-5-6')
            ? 'Claude Code ' + value.cliVersion + ' 未列出 Opus 5.6。需要 2.1.354 或更高版本及账号支持。' : undefined;
        setModels(value.data.map(item => item.id === CLAUDE_FOLLOW && hint ? { ...item, hint } : item));
        setEffortGateway(value.effortSupported === true ? origin : undefined);
      } catch { /* Preserve the last successful menu for this runtime. */ }
      finally { busy = false; }
    };
    void refresh();
    const timer = window.setInterval(refresh, 120_000);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      current = false;
      document.removeEventListener('visibilitychange', refresh);
      window.clearInterval(timer);
    };
  }, [connected, origin, retry, runtimeKey, status?.runtime?.key, status?.status, showModels]);
  useEffect(() => {
    if (!connected || !origin) return;
    let current = true;
    const refreshStatus = () => { if (!document.hidden) void checkStatus(() => current); };
    document.addEventListener('visibilitychange', refreshStatus);
    const timer = window.setInterval(refreshStatus, phase === 'error' ? 5_000 : inChat ? 45_000 : 20_000);
    return () => { current = false; document.removeEventListener('visibilitychange', refreshStatus); window.clearInterval(timer); };
  }, [checkStatus, connected, origin, retry, inChat, phase]);
  useEffect(() => {
    if (!connected) return;
    let timer: number | undefined;
    const unsubscribe = watchClaude(channel, (id, conversation) => {
      if (conversation?.id === id) setRows(old => {
        const map = new Map(old.map(row => [row.id, row])); map.set(id, conversation);
        return [...map.values()].sort((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt));
      });
      else if (timer === undefined) timer = window.setTimeout(() => { timer = undefined; void read(); }, 600);
    });
    const onVisibility = () => {
      if (!document.hidden) void read();
    };
    document.addEventListener('visibilitychange', onVisibility);
    void read();
    return () => { unsubscribe(); document.removeEventListener('visibilitychange', onVisibility); window.clearTimeout(timer); };
  }, [channel, connected, read, retry]);
  const quotaReadFailed = !connected || !status?.quota?.windows?.length;
  const statusLabel = { ready: status?.runtime?.kind === 'wsl' ? 'WSL 已就绪' : '已就绪', offline: 'CLI 未就绪',
    unconfigured: '请在电脑启用', checking: '正在检查', 'old-gateway': '网关待升级', error: '状态读取失败' }[phase];
  const visibleRows = useMemo(() => rows.filter(row => !row.runtime || claudeStorageScope(row.runtime) === scope), [rows, scope]);
  return { status, phase, rows: visibleRows, models, scope, effortSupported: Boolean(origin && effortGateway === origin),
    loading, error, runtimeKey, quotaReadFailed, more: Boolean(cursor), statusLabel: connected ? statusLabel : '未连接',
    refresh() { setRetry(value => value + 1); }, loadMore() { if (cursor) void read(cursor); } };
}

export function useClaudeConversation(ref: ConversationRef, thread: ThreadSummaryModel, connected: boolean, writable: boolean,
  provider: ClaudeStatus | undefined, models: ClaudeModel[], effortSupported: boolean, channel: CodexChannel) {
  const { gateway: origin, conversationId } = ref;
  const [history, setHistory] = useState<ClaudeHistory>();
  const [messages, setMessages] = useState<ChatMessageModel[]>([]);
  // ClaudeView is remounted by scoped conversation identity. Never show an old
  // environment's preview during a switch, even when the two IDs match.
  const scope = ref.scope ?? claudeStorageScope(provider?.runtime);
  const routeKey = JSON.stringify(['claude-route-v1', origin, scope, conversationId]);
  const [choice, setChoice] = useState<'desktop' | 'cli' | undefined>(() => {
    try { const saved = localStorage.getItem(routeKey); if (saved === 'desktop' || saved === 'cli') return saved; }
    catch { /* Remember only during this view if storage isn't available. */ }
  });
  const [images, setImages] = useState<DraftImage[]>([]);
  const sentImages = useRef<DraftImage[]>([]);
  const [cachedMessages] = useState(() => readChatHistoryCache(ref) ?? []);
  const [cursor, setCursor] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState('');
  const [handoffFor, setHandoffFor] = useState<string>();
  const [released, setReleased] = useState(false);
  const [model, setModel] = useState<string>();
  const [selectedEffort, setSelectedEffort] = useState<ClaudeEffort>();
  const [permission, setPermission] = useState<ClaudePermissionMode>();
  const { draft, current: currentDraft, restore } = useClaudeDraft(origin, conversationId, scope);
  const alive = useRef(false);
  const readEpoch = useRef(0);
  const reading = useRef<number | undefined>(undefined);
  const again = useRef(false);
  const readRetry = useRef(0);
  const readRetryAttempt = useRef(0);
  const lastHeadReadAt = useRef(0);
  const [historyPages] = useState(() => new HistoryPagination());
  const historyRef = useRef(history); historyRef.current = history;
  const read = useCallback(async (before?: string) => {
    if (before && !historyPages.accepts(before)) return;
    if (!connected) return;
    const epoch = readEpoch.current;
    if (reading.current === epoch) { if (!before) again.current = true; return; }
    const current = () => alive.current && readEpoch.current === epoch;
    reading.current = epoch;
    window.clearTimeout(readRetry.current);
    setLoading(true);
    try {
      if (!before) lastHeadReadAt.current = Date.now();
      const result = await gateway.readClaudeMessages({ gateway: origin, conversationId, before, limit: 60, toolView: 'summary' });
      if (!current()) return;
      if (!validClaudeHistory(result, conversationId) ||
          (result.conversation.runtime && claudeStorageScope(result.conversation.runtime) !== scope)) throw new Error('会话身份不匹配，请重新打开。');
      if (!before) {
        lastHeadReadAt.current = Date.now();
        setHistory(result);
      }
      const anchor = before ? historyPages.anchor : undefined;
      historyPages.accept(result.items.map(item => item.id), before, result.nextCursor);
      setMessages(previous => mergeClaudeHistory(previous, result.items, Boolean(before), Boolean(result.nextCursor), anchor));
      setCursor(historyPages.cursor);
      readRetryAttempt.current = 0;
      setError('');
    } catch (failure) {
      if (current()) {
        const status = (failure as { data?: { httpStatus?: number } })?.data?.httpStatus;
        if (before && status === 400) {
          historyPages.reset();
          setCursor(null);
          again.current = true;
        } else if (isGatewayReadInterrupted(failure)) {
          const delay = nextInterruptedReadDelay(readRetryAttempt.current++);
          readRetry.current = window.setTimeout(() => { void read(before); }, delay);
        } else setError((failure as Error).message || '暂时无法读取 Claude 会话。');
      }
    }
    finally {
      if (reading.current === epoch) reading.current = undefined;
      if (current()) { setLoading(false); if (again.current) { again.current = false; void read(); } }
    }
  }, [connected, origin, conversationId, scope, historyPages]);
  const claudeApi = useMemo(() => createClaudeTransport(channel), [channel]);
  const operation = useClaudeOperation(origin, conversationId, connected, (receipt, text) => {
    if (receipt.kind === 'send') {
      if (sentImages.current.length) {
        const completed = sentImages.current;
        sentImages.current = [];
        setImages(old => old.filter(file => !completed.some(item => item.id === file.id)));
        void discardDraftImages(completed, ref).catch(() => {});
      }
      if (text !== undefined && draft.get().text.trim() === text) draft.edit('');
      draft.acknowledge(); setHandoffFor(undefined); setReleased(false);
    }
    if (receipt.kind === 'release') { setHandoffFor(undefined); setReleased(true); }
    void read();
  }, scope, channel);
  const providerRuntimeKey = claudeRuntimeKey(provider?.runtime);
  useEffect(() => { setHandoffFor(undefined); }, [connected, writable, origin, conversationId, providerRuntimeKey]);
  useEffect(() => {
    alive.current = true;
    readEpoch.current++;
    void read();
    let debounce: number | undefined;
    const unsubscribe = watchClaude(channel, id => {
      if (id !== conversationId || debounce !== undefined) return;
      debounce = window.setTimeout(() => { debounce = undefined; void read(); }, 180);
    });
    const onVisibility = () => {
      if (!document.hidden) {
        lastHeadReadAt.current = Date.now();
        void read();
      }
    };
    document.addEventListener('visibilitychange', onVisibility);
    const timer = window.setInterval(() => {
      const directState = historyRef.current?.conversation.desktop;
      const active = ['running', 'waiting'].includes(historyRef.current?.conversation.status ?? '');
      const now = Date.now();
      const due = directState ? now - lastHeadReadAt.current >= (directState.status === 'idle' ? 2500 : 1000)
        : shouldPollClaudeFallback(now, lastHeadReadAt.current, active);
      if (!document.hidden && due) {
        lastHeadReadAt.current = now;
        void read();
      }
    }, 1000);
    return () => { alive.current = false; readEpoch.current++; again.current = false; unsubscribe(); document.removeEventListener('visibilitychange', onVisibility); window.clearInterval(timer); window.clearTimeout(debounce); window.clearTimeout(readRetry.current); readRetryAttempt.current = 0; };
  }, [channel, conversationId, read]);
  const original = history?.conversation;
  const choices = Boolean(original?.desktopSupported || choice === 'desktop');
  const direct = choices && choice === 'desktop';
  const desktop = original?.desktop;
  const conversation = direct && original ? { ...original, status: desktop?.status ?? 'idle' as const,
    requiresHandoff: false, canSend: desktop?.status === 'idle', canStop: Boolean(desktop?.turn),
    canRelease: false, model: desktop?.model || original.model } : original;
  const rawRequests = direct ? desktop?.requests ?? [] : history?.requests ?? [];
  const owner = direct ? desktop?.binding : 'cli';
  const turn = direct ? desktop?.turn : conversation?.cliTurn;
  const stopKey = JSON.stringify(['stop', owner, turn ?? conversation?.startedAt ?? conversation?.revision]);
  const stopped = operation.settled(stopKey);
  const approvalKey = (request: typeof rawRequests[number]) =>
    JSON.stringify(['approval', owner, turn, request.id, request.createdAt, request.toolUseId]);
  const requests = stopped ? [] : rawRequests.filter(request => !operation.settled(approvalKey(request)));
  const runtime = conversation?.runtime ?? provider?.runtime;
  const handoffToken = conversation ? claudeHandoffToken(conversation, provider?.runtime) : undefined;
  const handoff = connected && writable && Boolean(handoffToken && handoffFor === handoffToken);
  const running = conversation?.status === 'running';
  const waiting = conversation?.status === 'waiting';
  const sameRuntime = !conversation?.runtime || !provider?.runtime || claudeRuntimeKey(conversation.runtime) === providerRuntimeKey;
  const usable = direct ? Boolean(desktop && runtime?.key) : provider?.status === 'ready' && !desktop;
  const canWrite = connected && writable && usable && Boolean(history) && sameRuntime && (!choices || Boolean(choice)) &&
    (direct || !released || conversation?.requiresHandoff === true);
  const canChange = canWrite && !running && !waiting && !operation.pending;
  const canAppend = direct && running && canWrite && !stopped && Boolean(desktop?.appendTo);
  const requiresHandoff = !direct && conversation?.requiresHandoff === true;
  const canRequestHandoff = Boolean(canChange && conversation?.canSend && requiresHandoff);
  const displayState = connected ? conversation?.status : undefined;
  const displayMessages = useMemo(() => visibleClaudeMessages(messages, displayState), [messages, displayState]);
  const hasLiveHistory = Boolean(history);
  useChatHistoryCacheWriter(ref, hasLiveHistory, displayMessages);
  const shownMessages = hasLiveHistory ? displayMessages : cachedMessages;
  const hasCachedPreview = !hasLiveHistory && cachedMessages.length > 0;
  const mode = permission ?? conversation?.permissionMode ?? 'default';
  const picker = claudeModelPicker(models, model, conversation);
  const modelId = picker.selected;
  const effortOptions = direct ? [] : claudeEffortOptions(models, modelId || conversation?.model || '', effortSupported);
  const saved = conversation?.modelSelection ?? conversation?.model;
  const chosenEffort = selectedEffort ?? (modelId && modelId !== saved ? undefined : conversation?.effort) ?? 'default';
  const effort = effortOptions.includes(chosenEffort) ? chosenEffort : 'default';
  const actions: ChatActions = {
    chooseClaudeRoute(route) {
      if (operation.pending || images.length && route !== choice) {
        operation.report(new Error('请先处理待发图片或未确认的操作。')); return;
      }
      if (route !== choice) operation.clearRouteError();
      setChoice(route); setHandoffFor(undefined);
      try { localStorage.setItem(routeKey, route); } catch { /* View-local choice remains active. */ }
      void read();
    },
    async configureDesktop(enabled) {
      if (!direct || !canChange || !desktop || !runtime?.key) return;
      await operation.submit('desktop', opId => claudeApi.configureClaudeDesktop({ gateway: origin, conversationId, opId,
        desktopBinding: desktop.binding, enabled, runtimeKey: runtime.key! }), conversationId);
    },
    ...(direct ? {
      async addImages(files: File[]) {
        const added = await importDraftImages(origin, conversationId, files, maxClaudeImages - images.length, 'claude');
        setImages(old => [...old, ...added]);
      },
      removeImage(key: string) {
        void discardDraftImages(images.filter(i => i.id === key), ref).catch(() => {});
        setImages(old => old.filter(i => i.id !== key));
      },
    } : {}),
    loadOlder() { if (cursor) void read(cursor); }, refresh() { void read(); void operation.check(); },
    async loadDetails(key) {
      const row = messages.find(item => item.key === key);
      if (!row?.deferred || !row.detailCursor || !row.detailVersion) return;
      const epoch = readEpoch.current;
      const page = await gateway.readClaudeMessages({ gateway: origin, conversationId,
        before: row.detailCursor, limit: 1, toolView: 'detail' });
      if (!alive.current || readEpoch.current !== epoch) throw new Error('对话已变化。');
      const detail = page.items?.[0];
      if (!validClaudeHistory(page, conversationId) || detail?.id !== key || detail.kind !== 'tool' ||
          detail.detailVersion !== row.detailVersion || typeof detail.detailText !== 'string' ||
          (page.conversation.runtime && claudeStorageScope(page.conversation.runtime) !== scope))
        throw new Error('步骤已变化，请重新加载对话。');
      setMessages(previous => previous.map(item => item.key === key && item.detailVersion === row.detailVersion
        ? { ...item, detailText: detail.detailText, deferred: false } : item));
    },
    draftChanged: draft.edit, restoreClaudeDraft: restore,
    acknowledgeDraft() { operation.acknowledge(); draft.acknowledge(); setHandoffFor(undefined); void read(); },
    reportError: operation.report,
    selectNextModel(id) {
      if (canChange && picker.options.some(item => item.id === id) && id !== modelId) {
        setModel(id);
        setSelectedEffort(undefined);
      }
    },
    selectClaudeEffort(value) { if (canChange && effortOptions.includes(value)) setSelectedEffort(value); },
    selectClaudePermission(mode) { if (canChange) setPermission(mode); },
    confirmClaudeHandoff(snapshot) { if (canRequestHandoff && snapshot === handoffToken) setHandoffFor(snapshot); },
    async releaseClaude() {
      if (!canChange || !conversation?.canRelease) return;
      setHandoffFor(undefined);
      await operation.submit('release', opId => claudeApi.releaseClaudeConversation({ gateway: origin, conversationId, opId,
        ...(runtime?.key ? { runtimeKey: runtime.key } : {}) }), conversationId);
    },
    async send(text, sendMode, delivery) {
      const clean = text.trim();
      const appending = sendMode === 'steer' && canAppend;
      const emitGuardFail = (detail: string) => {
        if (!delivery) return;
        const preserved = Boolean(draft.get().text.trim() || images.length > 0);
        delivery.onUpdate({
          opId: delivery.opId,
          phase: 'failed',
          gateway: origin,
          agent: 'claude',
          threadId: conversationId,
          scope,
          mode: sendMode,
          detail,
          draftPreserved: preserved,
          updatedAt: Date.now(),
        });
      };
      if (!canWrite || !conversation || waiting || operation.pending ||
          (!appending && (sendMode !== 'idle' || !conversation.canSend || running || conversation.requiresHandoff && !handoff))) {
        emitGuardFail('当前 Claude 会话暂不可发送，请先核对原会话状态。');
        return false;
      }
      if ((!clean && !(direct && images.length)) || clean.length > claudePromptLimit || clean.includes('\0')) {
        const msg = '消息须为 1–32,000 字，且不能包含空字符。';
        emitGuardFail(msg);
        throw new Error(msg);
      }
      if (direct) {
        if (!desktop || !runtime?.key) {
          emitGuardFail('未找到 Claude 桌面直连会话，未发送。');
          return false;
        }
        const files = await claudeImageAttachments(origin, conversationId, images);
        sentImages.current = images;
        await operation.submit('send', opId => claudeApi.sendClaudeMessage({ gateway: origin, conversationId, opId,
          text: clean || '请查看附图。', desktopBinding: desktop.binding, runtimeKey: runtime.key!,
          ...(appending ? { appendTo: desktop.appendTo } : {}),
          ...(files.length ? { images: files } : {}) }), conversationId, clean, undefined, delivery, sendMode);
        return false;
      }
      sentImages.current = [];
      await operation.submit('send', opId => claudeApi.sendClaudeMessage({ gateway: origin, conversationId, opId, text: clean,
        ...(modelId ? { model: modelId } : {}), ...(effortOptions.length ? { effort } : {}), permissionMode: mode, handoffConfirmed: handoff,
        ...(runtime?.key ? { runtimeKey: runtime.key } : {}) }), conversationId, clean, undefined, delivery, sendMode);
      return false;
    },
    stop() {
      if (canWrite && !stopped && conversation?.canStop) void operation.submit('stop', opId => claudeApi.stopClaudeConversation({ gateway: origin, conversationId, opId,
        ...(direct ? { desktopBinding: desktop!.binding, desktopTurn: desktop!.turn } : turn ? { cliTurn: turn } : {}),
        ...(runtime?.key ? { runtimeKey: runtime.key } : {}) }), conversationId, undefined, stopKey).catch(operation.report);
    },
    answer(id, allow) { void actions.respondClaude?.(String(id), allow).catch(operation.report); },
    async respondClaude(requestId, allow, answers) {
      const current = requests.find(request => request.id === requestId);
      if (!canWrite || !current || operation.settled(stopKey)) throw new Error('这条权限请求已变化，请刷新。');
      await operation.submit('respond', opId => claudeApi.respondClaudeRequest({ gateway: origin, conversationId, opId, requestId, allow, answers,
        ...(direct ? { desktopBinding: desktop!.binding, desktopTurn: desktop!.turn } : turn ? { cliTurn: turn } : {}),
        ...(runtime?.key ? { runtimeKey: runtime.key } : {}) }), conversationId, undefined, approvalKey(current));
    },
  };
  const chat: ChatModel = {
    thread: { ...(conversation ? claudeRow(conversation, origin) : thread), ref },
    messages: shownMessages, running: Boolean(running || waiting), requests: [], hasOlder: hasLiveHistory && Boolean(cursor),
    loading: loading && !hasLiveHistory && !hasCachedPreview, loadingOlder: loading && (hasLiveHistory || hasCachedPreview), ready: connected && hasLiveHistory,
    runningSince: conversation?.startedAt ? Date.parse(conversation.startedAt) || undefined : undefined,
    runningStep: waiting ? { label: '等待你的确认' } : undefined,
    model: direct ? '跟随桌面' : picker.label, draftImages: direct ? images : undefined, imageOrigin: direct ? origin : undefined,
    nextModel: !direct && (models.length || modelId) ? picker : undefined,
    claude: { requests, permissionMode: mode, settingsEnabled: !direct && canChange,
      routeChoices: choices, route: choice, desktopControls: desktop?.controls, desktopControlPolicy: desktop?.controlPolicy,
      desktopAvailable: Boolean(desktop),
      requiresHandoff, handoffConfirmed: handoff, handoffSnapshot: canRequestHandoff ? handoffToken : undefined, usage: history?.usage, runtime,
      effort, effortOptions,
      canRelease: Boolean(canChange && conversation?.canRelease),
      releasing: operation.pending?.kind === 'release', released: released && requiresHandoff },
    working: operation.working, uncertain: operation.uncertain || currentDraft.uncertain,
    draft: currentDraft.text, error: error || operation.error || (direct ? undefined : conversation?.error),
    steerLabel: '追加指令',
    waitingDelivery: direct ? desktop?.queuedAppends?.map(item => ({ ...item, status: 'appended' as const })) : undefined,
    draftPlaceholder: canAppend ? '追加指令，当前步骤结束后读取…'
      : direct && (running || waiting) ? '可先写草稿，等当前任务结束后发送' : undefined,
    notice: operation.uncertain ? '操作结果未确认，草稿已保留。先核对本会话或电脑记录，再决定是否重新操作。'
      : !connected && currentDraft.text ? '未发送。恢复连接后请手动发送。'
      : stopped && (running || waiting) ? '正在同步停止后的会话状态…'
      : waiting && !requests.length && rawRequests.length ? '本次审批已结束，正在同步会话…'
      : choices && !choice ? '请选择「桌面直连」或「WSL CLI」。'
      : direct && !desktop ? original?.canRelease ? '当前由 CLI 持有，请切回 WSL CLI 交还后在电脑打开。' : '未找到桌面原会话，请在电脑打开这条对话。'
      : !direct && desktop ? '桌面正在使用这条会话。可选桌面直连，或在电脑释放后接续。'
      : direct && waiting && !requests.length
        ? (desktop?.controlPolicy === 'unavailable'
          ? '此项目未启用手机远程审批，请到电脑上处理当前请求（发消息不受影响）。'
          : '这个请求需要在电脑上处理。')
      : direct && desktop?.controls === 'loading' ? '等待桌面加载审批、问答和停止。若一直未生效，请在电脑重开此会话并发一条消息。'
      : direct && desktop?.controls === 'off' && !desktop.controlPolicy && !canAppend ? '此网关需要手动开启审批与停止。'
      : history?.truncated ? '部分历史未能完整显示，不影响发送。' : undefined,
    showUsage: true,
    contextUsage: history?.usage?.contextUsage,
    capabilities: { send: Boolean(canWrite && conversation?.canSend && !running && !waiting && (!requiresHandoff || handoff)),
      queue: false, steer: canAppend, stop: Boolean(canWrite && !stopped && conversation?.canStop), approve: canWrite && !stopped },
    stopLabel: '停止任务',
  };
  return { chat, actions };
}
