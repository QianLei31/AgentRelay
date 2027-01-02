import { useRef, useState } from 'react';
import type { ClaudePermissionMode } from '../../../gateway/src/shared/claude';
import { claudePermissionLabels, claudeRuntimeLabel } from '../claude-contract';
import { ChoiceSheet } from './ChoiceSheet';
import { ChevronDown, ChevronRight, ShieldIcon } from './icons';
import type { ChatActions, ChatModel } from './types';

const claudePermissionNotes: Record<ClaudePermissionMode, string> = {
  default: '工具需要权限时会询问',
  acceptEdits: '允许文件编辑，其他工具按 CLI 规则确认',
  plan: '限制为规划和阅读操作',
};

export function ClaudePermissionSettings({ mode, disabled, onChange }: {
  mode: ClaudePermissionMode; disabled: boolean; onChange: (mode: ClaudePermissionMode) => void;
}) {
  return <details className="dd-claude-permissions">
    <summary><ShieldIcon size={15} /><span>工具权限</span><small>{claudePermissionLabels[mode]}</small><ChevronDown size={14} /></summary>
    <fieldset className="dd-claude-permission-options" aria-label="工具权限选项" disabled={disabled}>
      {(Object.keys(claudePermissionLabels) as ClaudePermissionMode[]).map(option =>
        <button type="button" key={option} className="dd-model-option" aria-pressed={mode === option} onClick={() => onChange(option)}>
          <div><strong>{claudePermissionLabels[option]}</strong><small>{claudePermissionNotes[option]}</small></div>
          {mode === option && <span aria-hidden="true" className="dd-choice-tick">✓</span>}
        </button>)}
      <p className="dd-desktop-action">下一轮生效</p>
    </fieldset>
  </details>;
}

/** Session handoff is a typed gateway action; copy/check controls never enter the prompt. */
export function ClaudeSessionView({ chat, actions, blocked, open, onOpenChange }: {
  chat: ChatModel; actions: ChatActions; blocked: boolean; open: boolean; onOpenChange: (open: boolean) => void;
}) {
  const [copyResult, setCopyResult] = useState('');
  const [releasing, setReleasing] = useState(false);
  const idField = useRef<HTMLInputElement>(null);
  const claude = chat.claude!;
  const id = chat.thread.ref.conversationId;
  const wsl = claude.runtime?.kind === 'wsl';
  const label = claudeRuntimeLabel(claude.runtime);
  const desktop = claude.route === 'desktop';
  const state = chat.ready && (!desktop || claude.desktopAvailable) ? chat.thread.state : undefined;
  const stateLabel = state === 'running' ? '运行中' : state === 'waiting' ? '等你处理' : state === 'error' ? '任务出错'
    : state === 'idle' ? '空闲' : desktop && chat.ready && !claude.desktopAvailable ? '未接入' : chat.loading ? '正在读取' : '状态待刷新';
  const releaseLabel = wsl ? '交还桌面版' : '交还电脑';
  const releaseBlocked = blocked || releasing || !claude.canRelease;
  if (claude.connection) return <div className="dd-claude-session" role="status">
    <small>{claude.connection === 'desktop' ? '桌面原会话' : '独立测试会话'} · {chat.model} · {stateLabel}</small>
  </div>;
  async function copyId() {
    try {
      if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable');
      await navigator.clipboard.writeText(id);
      setCopyResult('会话 ID 已复制。');
    } catch {
      idField.current?.focus(); idField.current?.select();
      setCopyResult('会话 ID 已选中，可长按复制。');
    }
  }
  async function release() {
    if (releaseBlocked || !actions.releaseClaude) return;
    setReleasing(true);
    try { await actions.releaseClaude(); }
    catch (error) { actions.reportError?.(error); }
    finally { setReleasing(false); }
  }
  const controlsOn = Boolean(claude.desktopControls && claude.desktopControls !== 'off');
  const policy = claude.desktopControlPolicy;
  const automatic = policy === 'auto' && !controlsOn;
  const controlsBlocked = blocked || chat.running;
  return <div className="dd-claude-session-bar" data-routes={Boolean(claude.routeChoices)}>
    {claude.routeChoices && <div className="dd-claude-routes" role="group" aria-label="Claude 连接方式">
      {(['desktop', 'cli'] as const).map(key => <button key={key} type="button" aria-pressed={claude.route === key}
        disabled={Boolean(chat.working || chat.uncertain)} onClick={() => actions.chooseClaudeRoute?.(key)}>
        {key === 'desktop' ? '桌面直连' : 'WSL CLI'}
      </button>)}
    </div>}
    <div className="dd-claude-session-summary">
      <span className="dd-claude-activity" role="status" aria-label="Claude 对话状态" data-state={state}>
        <span className="dd-activity-dot" data-state={state ?? 'idle'} aria-hidden="true" />{stateLabel}
      </span>
      <small title={label}>{desktop ? (claude.desktopAvailable && chat.ready ? '已直连 Claude Desktop' : '桌面直连')
        : claude.route === 'cli' ? 'WSL CLI' : label}</small>
    </div>
    <button type="button" className="dd-mini dd-claude-handoff-btn" aria-label="Claude 会话与交接" aria-haspopup="dialog"
      onClick={() => { setCopyResult(''); onOpenChange(true); }}>
      <span>{claude.routeChoices ? '交接' : '会话与交接'}</span>
      <ChevronRight size={13} />
    </button>
    {open && <ChoiceSheet title="Claude 会话与交接" onClose={() => onOpenChange(false)}>
      <div className="dd-sheet-group dd-claude-sheet-card">
        <dl className="dd-claude-session-details">
          <div className="dd-claude-detail-row"><dt>运行环境</dt><dd>{label}</dd></div>
          {chat.thread.cwd && <div className="dd-claude-detail-row"><dt>项目目录</dt><dd><code>{chat.thread.cwd}</code></dd></div>}
          <div className="dd-claude-detail-row"><dt>原会话 ID</dt><dd>
            <input ref={idField} aria-label="Claude Session ID" value={id} readOnly spellCheck={false}
              onFocus={event => event.currentTarget.select()} />
            <button type="button" className="dd-chip" onClick={() => void copyId()}>复制会话 ID</button>
            {copyResult && <p role="status">{copyResult}</p>}
          </dd></div>
        </dl>
      </div>
      {desktop ? <>
        <p className="dd-desktop-action dd-claude-sheet-note">直接向电脑打开的原会话发送文字和图片。模型与思考强度跟随桌面。</p>
        {claude.desktopAvailable && <section className="dd-sheet-group dd-claude-controls">
          <div className="dd-claude-controls-copy">
            {policy ? <>
              <p>{automatic ? '首次直连发送时自动接入。' : policy === 'disabled' ? '本会话已关闭自动接入。'
                : policy === 'unavailable' ? '手机远程审批与停止未启用（项目含自定义 Hook 或目录只读，原设置已保留），直连发消息与追加指令不受影响。'
                  : claude.desktopControls === 'loading' ? '等待桌面加载。' : '本会话已接入。'}
                {policy === 'unavailable' ? '' : '保留桌面权限模式。手机可处理 Claude 主动发起的 Bash 审批、回答选择题或停止本轮。'}</p>
              <p>接入时在项目 .claude/settings.local.json 中临时合并审批与停止 Hook，保留原有权限与本地配置，断开后自动还原。</p>
            </> : <p>旧版网关开启控制后可能要求每条 Bash 命令都确认。升级电脑端到 0.6.80 或更新版本可保留桌面自动模式。</p>}
          </div>
          <div className="dd-claude-controls-actions">
            <button type="button" className="dd-model-option" disabled={controlsBlocked}
              onClick={() => void actions.configureDesktop?.(!controlsOn).catch(error => actions.reportError?.(error))}>
              <span className="dd-option-body"><strong>{controlsOn ? '关闭审批与停止' : automatic ? '立即接入' : policy === 'unavailable' ? '重试接入' : '开启审批与停止'}</strong></span>
            </button>
            {automatic && <button type="button" className="dd-model-option" disabled={controlsBlocked}
              onClick={() => void actions.configureDesktop?.(false).catch(error => actions.reportError?.(error))}>
              <span className="dd-option-body"><strong>关闭自动接入</strong></span>
            </button>}
          </div>
        </section>}
      </> : <>
      {actions.selectClaudePermission && <div className="dd-sheet-group dd-claude-sheet-card dd-claude-perm-card">
        <ClaudePermissionSettings mode={claude.permissionMode}
          disabled={blocked || !claude.settingsEnabled} onChange={actions.selectClaudePermission} />
      </div>}
      <p className="dd-desktop-action dd-claude-sheet-note">{wsl
        ? '任务完成或停止后，交还会退出本条 AgentRelay CLI 会话。随后在桌面版重开原会话，即可接着处理。'
        : '任务完成或停止后，交还会退出本条 AgentRelay CLI 会话。可在电脑用上面的原会话 ID 继续。'}</p>
      {chat.running && <p className="dd-notice">任务正在执行，请先等它完成，或关闭面板后停止任务。</p>}
      {claude.released && <p className="dd-notice" role="status">{wsl ? '已交还，现在可在桌面版重开原会话。' : '已交还，现在可在电脑继续原会话。'}</p>}
      {claude.requiresHandoff && !claude.released && <p className="dd-desktop-action dd-claude-sheet-note">手机当前未持有这条会话。</p>}
      </>}
      {chat.error && <p className="dd-notice" data-tone="error" role="alert">{chat.error}</p>}
      {chat.uncertain && <p className="dd-notice" role="status">操作结果尚未确认。请刷新原会话核对，操作不会自动重发。</p>}
      {!desktop && actions.releaseClaude && <div className="dd-sheet-group dd-claude-release-card">
        <button type="button" className="dd-model-option" disabled={releaseBlocked}
          onClick={() => void release()}>
          <span className="dd-option-body"><strong>{releasing || claude.releasing ? '正在确认交还结果…' : releaseLabel}</strong></span>
        </button>
      </div>}
    </ChoiceSheet>}
  </div>;
}
