import type { ContextWindowUsage } from './context-usage.js';

/** AgentRelay's authenticated Claude CLI provider contract. No OAuth material crosses it. */
export type ClaudePermissionMode = 'default' | 'acceptEdits' | 'plan';
export type ClaudeEffort = 'default' | 'low' | 'medium' | 'high' | 'xhigh' | 'max';
type ClaudeExplicitEffort = Exclude<ClaudeEffort, 'default'>;
export type ClaudeRunState = 'idle' | 'running' | 'waiting' | 'error';
export interface ClaudeProject { id: string; name: string; cwd: string }
export const CLAUDE_FOLLOW = 'follow-desktop';
export interface ClaudeModel {
  id: string; label: string;
  resolvedModel?: string;
  efforts?: ClaudeExplicitEffort[];
  defaultEffort?: ClaudeExplicitEffort;
}
export interface ClaudeModels {
  provider: 'claude'; data: ClaudeModel[]; effortSupported: boolean;
  source?: 'cli' | 'fallback'; cliVersion?: string; runtimeKey?: string;
}

// Claude Code's documented model capabilities. Aliases can resolve to older
// models on a different provider, so only known model IDs are advertised here.
const fullEffortModels = new Set([
  'claude-opus-4-7', 'claude-opus-4-8', 'claude-opus-5', 'claude-opus-5-5', 'claude-opus-5-6',
  'claude-sonnet-5', 'claude-sonnet-5-5', 'claude-sonnet-5-6', 'claude-haiku-5-5',
  'claude-fable-5', 'claude-fable-5-1', 'claude-fable-5-2',
]);
export function claudeEffortLevels(modelId: string): ClaudeExplicitEffort[] {
  const model = modelId.toLowerCase().replace(/\[1m\]$/, '');
  if (fullEffortModels.has(model)) return ['low', 'medium', 'high', 'xhigh', 'max'];
  if (model === 'claude-opus-4-6' || model === 'claude-sonnet-4-6') return ['low', 'medium', 'high', 'max'];
  return [];
}
/** Public identity only. Credentials and helper commands never cross this contract. */
export interface ClaudeRuntimeIdentity {
  kind: 'native' | 'wsl';
  label: string;
  distribution?: string;
  user?: string;
  /** Stable across proxy/CLI changes, distinct per installation, user and Claude home. */
  storageKey?: string;
  /** Opaque config identity used to reject actions from a stale runtime view. */
  key?: string;
}
export interface ClaudeStatus {
  provider: 'claude';
  status: 'ready' | 'offline' | 'unconfigured';
  message?: string;
  version?: string;
  runtime?: ClaudeRuntimeIdentity;
  quota?: ClaudeQuota;
  capabilities: { list: boolean; history: boolean; send: boolean; stop: boolean; approve: boolean;
    createConversation: boolean; resume: boolean; steer: false; queue: false; images: false };
  defaultPermissionMode: ClaudePermissionMode;
}
export interface ClaudeQuotaWindow {
  window: 'five_hour' | 'seven_day';
  usedPercent: number;
  /** Unix seconds, only if the source reported an actual reset. */
  resetsAt?: number;
  /** Unix milliseconds of the original observation, never the time of a refresh. */
  observedAt: number;
}
export interface ClaudeQuota { windows: ClaudeQuotaWindow[]; source?: 'desktop' | 'cli' }

/** A Desktop sample has no reset timestamp. Its window length is an upper
 * bound on validity, not a prediction of the next reset. */
export function currentClaudeQuota(quota?: ClaudeQuota, now = Date.now()): ClaudeQuota | undefined {
  if (!Array.isArray(quota?.windows)) return;
  const windows = quota.windows.filter(row => {
    if (!row || (row.window !== 'five_hour' && row.window !== 'seven_day') ||
        !Number.isFinite(row.usedPercent) || row.usedPercent < 0 || row.usedPercent > 100 ||
        !Number.isSafeInteger(row.observedAt) || row.observedAt <= 0 || row.observedAt > now + 120_000) return false;
    if (row.resetsAt !== undefined && (!Number.isSafeInteger(row.resetsAt) ||
        row.resetsAt > 10_000_000_000 || row.resetsAt * 1000 <= now)) return false;
    if (row.resetsAt === undefined && quota.source !== 'desktop') return false;
    return now - row.observedAt < (row.window === 'five_hour' ? 5 : 7 * 24) * 3_600_000;
  });
  return windows.length ? { ...quota, windows } : undefined;
}
/** WSL Desktop state is live only. A runtime key never authorizes another writer. */
export interface ClaudeDesktopState {
  binding: string;
  controls: 'off' | 'loading' | 'ready';
  /** Present only on gateways that leave Desktop's own Bash policy intact. */
  controlPolicy?: 'auto' | 'disabled' | 'unavailable';
  status: ClaudeRunState;
  /** A non-interrupting send can be bound to this turn even when controls are off. */
  appendTo?: string;
  queuedAppends?: { id: string; text: string }[];
  turn?: string;
  source?: 'desktop' | 'mobile';
  model?: string;
  requests: ClaudePermissionRequest[];
}
export interface ClaudeDesktopRoute { desktopBinding?: string; desktopTurn?: string }
export interface ClaudeDesktopInput { opId: string; desktopBinding: string; enabled: boolean; runtimeKey: string }
export interface ClaudeConversation {
  /** Unique for a live, gateway-owned CLI turn. Not a revision of the chat contents. */
  cliTurn?: string;
  desktop?: ClaudeDesktopState;
  desktopSupported?: boolean;
  id: string;
  title: string;
  project: ClaudeProject;
  updatedAt: string;
  status: ClaudeRunState;
  revision: string;
  managed: boolean;
  requiresHandoff: boolean;
  model: string;
  /** Last user selection, independent of the actual ID reported by the running CLI. */
  modelSelection?: string;
  effort?: ClaudeEffort;
  permissionMode: ClaudePermissionMode;
  canSend: boolean;
  canStop: boolean;
  /** A managed idle CLI can release its writer before Desktop reopens the session. */
  canRelease?: boolean;
  runtime?: ClaudeRuntimeIdentity;
  startedAt?: string;
  error?: string;
}
export interface ClaudeQuestion {
  question: string;
  header?: string;
  options: Array<{ label: string; description?: string }>;
  multiSelect?: boolean;
}
export interface ClaudePermissionRequest {
  id: string;
  toolName: string;
  toolUseId?: string;
  input: Record<string, unknown>;
  questions?: ClaudeQuestion[];
  createdAt: string;
  expiresAt: string;
}
export interface ClaudeMessage {
  id: string;
  kind: 'user' | 'assistant' | 'tool' | 'systemNote';
  text: string;
  createdAt: string | null;
  label?: string;
  detailText?: string;
  detailCursor?: string;
  detailVersion?: string;
  status?: 'running' | 'completed' | 'failed';
}
export interface ClaudeUsage {
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheCreationTokens: number;
  totalCostUsd?: number;
  /** Latest main-model invocation, paired with Claude CLI's reported window. */
  contextUsage?: ContextWindowUsage & { estimated?: boolean };
}
export interface ClaudeHistory {
  provider: 'claude';
  conversationId: string;
  conversation: ClaudeConversation;
  items: ClaudeMessage[];
  requests: ClaudePermissionRequest[];
  nextCursor: string | null;
  usage?: ClaudeUsage;
  truncated?: boolean;
}
export interface ClaudeConversationPage {
  provider: 'claude'; data: ClaudeConversation[]; nextCursor: string | null; indexing?: boolean;
}
export type ClaudeOperationKind = 'create' | 'send' | 'stop' | 'respond' | 'release' | 'desktop';
export interface ClaudeOperation {
  provider: 'claude';
  opId: string;
  kind: ClaudeOperationKind;
  conversationId: string | null;
  status: 'accepted' | 'applied' | 'unknown' | 'failed';
  createdAt: string;
  error?: { code: string; message: string };
}
export interface ClaudeCreateInput {
  opId: string; projectId: string; text: string; model?: string; permissionMode?: ClaudePermissionMode;
  effort?: ClaudeEffort;
  runtimeKey?: string;
}
export interface ClaudeSendInput extends ClaudeDesktopRoute {
  appendTo?: string;
  images?: { mimeType: 'image/png' | 'image/jpeg' | 'image/webp'; data: string }[];
  opId: string; text: string; model?: string; permissionMode?: ClaudePermissionMode;
  effort?: ClaudeEffort;
  runtimeKey?: string;
  /** Required for history from a CLI process not started by this gateway. */
  handoffConfirmed?: boolean;
}
export interface ClaudeRespondInput extends ClaudeDesktopRoute {
  cliTurn?: string;
  opId: string; requestId: string; allow: boolean;
  runtimeKey?: string;
  answers?: Record<string, string | string[]>;
}
export interface ClaudeReleaseInput { opId: string; runtimeKey?: string }
export interface ClaudeFile {
  provider: 'claude'; conversationId: string; path: string; name: string;
  kind: 'text' | 'markdown' | 'html' | 'image'; truncated: boolean; text?: string; url?: string;
}
