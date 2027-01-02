import { Capacitor } from '@capacitor/core';
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { createPortal } from 'react-dom';
import type { MarkdownLink } from '../../../gateway/src/client/components/MarkdownText';
import { PreviewLink } from '../../../gateway/src/client/components/PreviewLinks';
import { gateway } from '../gateway';
import { computerLink } from '../computer-link';
import type { ConversationRef } from '../conversation-ref';
import { historyFile, isLocalHistoryLink, isInlineHistoryImage, type HistoryImageSource } from '../history-media';
import { ChevronRight, CloseIcon } from './icons';
import { ImageThumbnail, ImageViewer, useMediaDialog } from './ImageViewer';
import {
  acquireHistoryFile,
  classifyDocumentPreviewError,
  classifyImagePreviewError,
  formatImageTransferProgress,
  formatSanitizedNullsNotice,
  mediaProgressKey,
  normalizeSanitizedNulls,
  type DocumentPreviewError,
  type ImagePreviewError,
  type LoadedHistoryFile,
} from '../history-file-cache';
import './history-media.css';

type FileTarget = NonNullable<ReturnType<typeof historyFile>>;
type HistoryFile = Exclude<FileTarget, { type: 'pdf' }>;
type FileKind = 'pdf' | 'image' | 'sheet' | 'doc' | 'html' | 'code';

function classifyFile(target: FileTarget): FileKind {
  if (target.type === 'pdf') return 'pdf';
  if (target.type === 'image') return 'image';
  if (target.type === 'html') return 'html';
  if (/\.(?:xlsx?|csv|tsv)$/i.test(target.path)) return 'sheet';
  if (/\.(?:md|markdown|txt|log)$/i.test(target.path)) return 'doc';
  return 'code';
}

function FileKindIcon({ kind }: { kind: FileKind }) {
  const base = {
    width: 15, height: 15, viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor',
    strokeWidth: 1.9, strokeLinecap: 'round' as const, strokeLinejoin: 'round' as const,
    'aria-hidden': true,
  };
  if (kind === 'pdf') {
    return <svg {...base}>
      <path d="M7 3.5h6.5L18 8v11.5a1 1 0 0 1-1 1H7a1 1 0 0 1-1-1v-15a1 1 0 0 1 1-1z" />
      <path d="M13 3.5V8h5M9 13h6M9 16.5h4" />
    </svg>;
  }
  if (kind === 'sheet') {
    return <svg {...base}>
      <rect x="4" y="4.5" width="16" height="15" rx="2.5" />
      <path d="M4 9.5h16M4 14.5h16M10 4.5v15" />
    </svg>;
  }
  if (kind === 'image') {
    return <svg {...base}>
      <rect x="3.5" y="5" width="17" height="14" rx="2.5" />
      <circle cx="9" cy="10" r="1.4" />
      <path d="m20 15.5-4-4a1.5 1.5 0 0 0-2.1 0L7.5 17.8" />
    </svg>;
  }
  if (kind === 'html') {
    return <svg {...base}>
      <circle cx="12" cy="12" r="8.5" />
      <path d="M3.8 12h16.4M12 3.5a12.5 12.5 0 0 1 0 17M12 3.5a12.5 12.5 0 0 0 0 17" />
    </svg>;
  }
  if (kind === 'code') {
    return <svg {...base}>
      <path d="m8.5 8-4 4 4 4M15.5 8l4 4-4 4M13.5 5.5l-3 13" />
    </svg>;
  }
  return <svg {...base}>
    <path d="M7 3.5h6.5L18 8v11.5a1 1 0 0 1-1 1H7a1 1 0 0 1-1-1v-15a1 1 0 0 1 1-1z" />
    <path d="M13 3.5V8h5M9 12.5h6M9 16h6" />
  </svg>;
}

function FileChipContent({ kind, children }: { kind: FileKind; children: ReactNode }) {
  return <>
    <span className="dd-file-badge" data-kind={kind} aria-hidden="true"><FileKindIcon kind={kind} /></span>
    <span className="dd-file-name">{children}</span>
    <span className="dd-file-chevron" aria-hidden="true"><ChevronRight size={13} /></span>
  </>;
}
type LoadedFile =
  | LoadedHistoryFile
  | { type: 'error'; error: ImagePreviewError };

function useHistoryFile(origin: string, { path, type }: HistoryFile, conversation?: ConversationRef) {
  const [file, setFile] = useState<LoadedFile>();
  const [progressText, setProgressText] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    let active = true;
    setFile(undefined);
    setProgressText(undefined);
    const useNativeImageProgress = type === 'image' && conversation?.provider !== 'claude';
    const transferId = useNativeImageProgress ? mediaProgressKey(origin, path) : undefined;
    let progressHandle: { remove: () => Promise<void> } | undefined;
    if (transferId && typeof gateway.addListener === 'function') {
      try {
        void Promise.resolve(gateway.addListener('mediaProgress', event => {
          if (active && event?.transferId === transferId) {
            setProgressText(formatImageTransferProgress(event));
          }
        })).then(handle => {
          if (!active) void handle?.remove?.();
          else progressHandle = handle;
        }).catch(() => {});
      } catch {
        // Ignore in non-native environments without Capacitor event bridge.
      }
    }
    const cache = acquireHistoryFile(JSON.stringify([origin, conversation?.provider, conversation?.conversationId, path, type]), () => conversation?.provider === 'claude'
      ? gateway.getClaudeFile({ gateway: origin, conversationId: conversation.conversationId, path }).then(value => {
        if (value.provider !== 'claude' || value.conversationId !== conversation.conversationId) throw new Error('会话身份不匹配。');
        if (type === 'image') {
          if (value.kind !== 'image' || !value.url || !isInlineHistoryImage(value.url)) throw new Error('图片格式无效。');
          return { type: 'image' as const, url: value.url };
        }
        if (!['text', 'markdown', 'html'].includes(value.kind) || typeof value.text !== 'string') throw new Error('不是可预览的文本文件。');
        const sanitizedNulls = normalizeSanitizedNulls((value as { sanitizedNulls?: unknown }).sanitizedNulls);
        const resolvedType = type === 'html' || value.kind === 'html' ? 'html' as const : 'text' as const;
        return {
          type: resolvedType, name: value.name, text: value.text, truncated: value.truncated,
          ...(sanitizedNulls ? { sanitizedNulls } : {}),
        };
      })
      : type === 'image'
      ? gateway.readHistoryImage({ gateway: origin, path }).then(({ url }) => {
        if (!isInlineHistoryImage(url)) throw new Error('Invalid image response');
        return { type: 'image' as const, url };
      })
      : gateway.readHistoryDocument({ gateway: origin, path }).then(value => {
        const sanitizedNulls = normalizeSanitizedNulls(value.sanitizedNulls);
        const resolvedType = type === 'html' || value.kind === 'html' ? 'html' as const : 'text' as const;
        return {
          type: resolvedType, name: value.name, text: value.text, truncated: value.truncated,
          ...(sanitizedNulls ? { sanitizedNulls } : {}),
        };
      }));
    void cache.promise.then(value => { if (active) setFile(value); })
      .catch(error => {
        if (active) {
          setFile({
            type: 'error',
            error: type === 'image' ? classifyImagePreviewError(error) : classifyDocumentPreviewError(error),
          });
        }
      });
    return () => {
      active = false;
      cache.release();
      void progressHandle?.remove?.();
    };
  }, [origin, path, type, attempt, conversation?.provider, conversation?.conversationId]);
  return { file, progressText, retry: () => setAttempt(value => value + 1) };
}

function ImageStatus({ error, progressText, retry }: { error?: ImagePreviewError; progressText?: string; retry: () => void }) {
  if (!error) {
    return <span className="dd-history-media-status" role="status">{progressText || '正在加载图片…'}</span>;
  }
  if (error.retryable) {
    return <button type="button" className="dd-history-media-status" data-error-kind={error.kind} data-error-stage={error.stage} onClick={retry}>{error.message}</button>;
  }
  return <span className="dd-history-media-status" role="alert" data-error-kind={error.kind} data-error-stage={error.stage}>{error.message}</span>;
}

function ComputerImage({ origin, path, alt, conversation }: { origin: string; path: string; alt: string; conversation?: ConversationRef }) {
  const { file, progressText, retry } = useHistoryFile(origin, { path, type: 'image' }, conversation);
  return file?.type === 'image'
    ? <ImageThumbnail key={file.url} src={file.url} alt={alt} />
    : <ImageStatus error={file?.type === 'error' ? file.error : undefined} progressText={progressText} retry={retry} />;
}

export function HistoryImage({ origin, source, alt, conversation }: { origin?: string; source?: HistoryImageSource; alt: string; conversation?: ConversationRef }) {
  if (!source) return <span className="dd-history-media-status">{alt || '图片不可用'}</span>;
  if ('url' in source) return isInlineHistoryImage(source.url) && source.url.length <= 1_500_000
    ? <ImageThumbnail key={source.url} src={source.url} alt={alt} />
    : <span className="dd-history-media-status">外部或过大的图片未自动加载，请在电脑查看。</span>;
  return origin ? <ComputerImage key={origin + '\0' + source.path} origin={origin} path={source.path} alt={alt} conversation={conversation} /> :
    <span className="dd-history-media-status">图片暂不可用</span>;
}

function ImageFileViewer({ origin, target, title, onClose, conversation }: { origin: string; target: HistoryFile; title: string; onClose: () => void; conversation?: ConversationRef }) {
  const { file, progressText, retry } = useHistoryFile(origin, target, conversation);
  return <ImageViewer src={file?.type === 'image' ? file.url : undefined} title={title} onClose={onClose}
    fallback={<ImageStatus error={file?.type === 'error' ? file.error : undefined} progressText={progressText} retry={retry} />} />;
}

function DocumentViewer({ origin, target, title, onClose, conversation }: { origin: string; target: HistoryFile; title: string; onClose: () => void; conversation?: ConversationRef }) {
  const dialog = useMediaDialog(onClose);
  const { file, retry } = useHistoryFile(origin, target, conversation);
  const doc = file && (file.type === 'text' || file.type === 'html') ? file : undefined;
  const error = file?.type === 'error' ? file.error : undefined;
  return createPortal(<dialog ref={dialog} className="dd-history-file-viewer" aria-label="文件预览"
    onCancel={event => { event.preventDefault(); onClose(); }}
    onClick={event => { if (event.target === event.currentTarget) onClose(); }}>
    <header><strong>{doc ? doc.name : title}</strong>
      <button type="button" aria-label="关闭文件预览" onClick={onClose}><CloseIcon size={19} /></button>
    </header>
    {doc?.sanitizedNulls && (
      <div className="dd-history-file-notice" role="status">
        {formatSanitizedNullsNotice(doc.sanitizedNulls)}
      </div>
    )}
    <div className="dd-history-file-stage">
      {doc && <><pre>{doc.text}</pre>{doc.truncated && <p>仅显示文件开头，请在电脑上查看完整内容。</p>}</>}
      {error && (
        <div className="dd-history-file-error" role="alert" data-error-kind={error.kind}>
          <p className="dd-history-file-error-title">{error.message}</p>
          {error.detail && <p className="dd-history-file-error-detail">{error.detail}</p>}
          {error.retryable && (
            <button type="button" className="dd-history-retry-primary" onClick={retry}>重试</button>
          )}
        </div>
      )}
      {!file && <span className="dd-history-media-status" role="status">正在读取文件…</span>}
    </div>
  </dialog>, document.body);
}

function HtmlFileViewer({ origin, target, title, onClose, conversation }: { origin: string; target: HistoryFile; title: string; onClose: () => void; conversation?: ConversationRef }) {
  const dialog = useMediaDialog(onClose);
  const { file, retry } = useHistoryFile(origin, target, conversation);
  const [nativeFallback, setNativeFallback] = useState(false);
  const [viewMode, setViewMode] = useState<'rendered' | 'source'>('rendered');
  const launchedRef = useRef(false);
  const mountedRef = useRef(true);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useEffect(() => {
    mountedRef.current = true;
    return () => { mountedRef.current = false; };
  }, []);

  const canUseNativeViewer = Capacitor.isNativePlatform() && typeof gateway.openHtmlPreview === 'function';
  const htmlFile = file && (file.type === 'html' || file.type === 'text') ? file : undefined;
  const error = file?.type === 'error' ? file.error : undefined;

  useEffect(() => {
    if (!canUseNativeViewer || nativeFallback || launchedRef.current || !htmlFile) return;
    launchedRef.current = true;
    void Promise.resolve(gateway.openHtmlPreview({
      title: htmlFile.name || title,
      html: htmlFile.text,
      truncated: htmlFile.truncated,
    })).then(() => {
      if (mountedRef.current) onCloseRef.current();
    }).catch(() => {
      if (mountedRef.current) setNativeFallback(true);
    });
  }, [canUseNativeViewer, nativeFallback, htmlFile, title]);

  const showWebIframe = !canUseNativeViewer && Boolean(htmlFile) && viewMode === 'rendered';
  const showSource = Boolean(htmlFile) && ((canUseNativeViewer && nativeFallback) || (!canUseNativeViewer && viewMode === 'source'));
  const waitingNative = canUseNativeViewer && !nativeFallback && Boolean(htmlFile);

  return createPortal(<dialog ref={dialog} className="dd-history-file-viewer"
    data-html-rendered={showWebIframe ? 'true' : undefined}
    aria-label="文件预览"
    onCancel={event => { event.preventDefault(); onClose(); }}
    onClick={event => { if (event.target === event.currentTarget) onClose(); }}>
    <header>
      <strong>{htmlFile ? htmlFile.name : title}</strong>
      {!canUseNativeViewer && htmlFile && (
        <div className="dd-history-html-toggle" role="group" aria-label="预览模式">
          <button type="button" aria-pressed={viewMode === 'rendered'} onClick={() => setViewMode('rendered')}>渲染预览</button>
          <button type="button" aria-pressed={viewMode === 'source'} onClick={() => setViewMode('source')}>源码</button>
        </div>
      )}
      <button type="button" aria-label="关闭文件预览" onClick={onClose}><CloseIcon size={19} /></button>
    </header>
    {htmlFile?.sanitizedNulls && !waitingNative && (
      <div className="dd-history-file-notice" role="status">
        {formatSanitizedNullsNotice(htmlFile.sanitizedNulls)}
      </div>
    )}
    <div className="dd-history-file-stage" data-html-rendered={showWebIframe ? 'true' : undefined}>
      {showWebIframe && htmlFile && (
        <>
          <iframe
            sandbox=""
            referrerPolicy="no-referrer"
            title={htmlFile.name || title}
            srcDoc={htmlFile.text}
            className="dd-history-html-frame"
          />
          {htmlFile.truncated && <p className="dd-history-html-truncated">仅显示文件开头，请在电脑上查看完整内容。</p>}
        </>
      )}
      {showSource && htmlFile && (
        <>
          <pre>{htmlFile.text.length > 262_144
            ? `${htmlFile.text.slice(0, 262_144)}\n\n…（源码较长，仅展示前 256 KB；切换至「渲染预览」可查看完整页面）`
            : htmlFile.text}</pre>
          {htmlFile.truncated && <p>仅显示文件开头，请在电脑上查看完整内容。</p>}
        </>
      )}
      {waitingNative && <span className="dd-history-media-status" role="status">正在打开 HTML 预览…</span>}
      {error && (
        <div className="dd-history-file-error" role="alert" data-error-kind={error.kind}>
          <p className="dd-history-file-error-title">{error.message}</p>
          {error.detail && <p className="dd-history-file-error-detail">{error.detail}</p>}
          {error.retryable && (
            <button type="button" className="dd-history-retry-primary" onClick={retry}>重试</button>
          )}
        </div>
      )}
      {!file && <span className="dd-history-media-status" role="status">正在读取文件…</span>}
    </div>
  </dialog>, document.body);
}

function PdfLink({ origin, target, link }: { origin: string; target: Extract<FileTarget, { type: 'pdf' }>; link: MarkdownLink }) {
  const [error, setError] = useState(false);
  const open = () => {
    setError(false);
    void gateway.openHistoryPdf({ gateway: origin, path: target.path, page: target.page ?? 1 })
      .catch(() => setError(true));
  };
  return <><button type="button" className="dd-history-file-link" data-file-kind="pdf" onClick={open}>
    <FileChipContent kind="pdf">{link.children}</FileChipContent>
  </button>
    {error && <span className="dd-history-media-status" role="alert">PDF 未能打开，请点链接重试。</span>}</>;
}

function ComputerPageLink({ origin, target, link }: {
  origin?: string; target: NonNullable<ReturnType<typeof computerLink>>; link: MarkdownLink;
}) {
  const [failed, setFailed] = useState(false);
  if (!target.url) return <span>{link.children}（仅支持端口 1024 至 65535 的电脑本机网页）</span>;
  if (!origin) return <span>{link.children}（请连接电脑）</span>;
  return <><button type="button" className="dd-history-file-link" data-file-kind="web"
    title={'在电脑上读取网页 · 端口 ' + target.port} onClick={() => {
      setFailed(false);
      void gateway.openComputerPage({ gateway: origin, url: target.url }).catch(() => setFailed(true));
    }}>
    <span className="dd-file-badge" data-kind="web" aria-hidden="true">网页</span><span>{link.children}</span>
  </button>{failed && <span className="dd-history-media-status" role="alert">未能打开电脑网页，请检查配对连接后重试。</span>}</>;
}

export function HistoryFileLink({ origin, cwd, link, conversation }: { origin?: string; cwd?: string; link: MarkdownLink; conversation?: ConversationRef }) {
  const [open, setOpen] = useState(false);
  const page = link.href && computerLink(link.href);
  if (page) return <ComputerPageLink key={origin + '\0' + page.url} origin={origin} target={page} link={link} />;
  const target = link.href && historyFile(link.href, cwd, conversation?.provider);
  if (link.href && !target && isLocalHistoryLink(link.href, cwd)) {
    return <span className="dd-history-file-local" title="此类型暂不支持手机预览，请在电脑查看">{link.children}（在电脑查看）</span>;
  }
  if (!origin || !target) return <PreviewLink {...link} />;
  if (target.type === 'pdf') return <PdfLink origin={origin} target={target} link={link} />;
  const kind = classifyFile(target);
  const title = typeof link.children === 'string' ? link.children : target.path.split('/').at(-1) || '文件';
  const FileViewer = target.type === 'image' ? ImageFileViewer : target.type === 'html' ? HtmlFileViewer : DocumentViewer;
  return <><button type="button" className="dd-history-file-link" data-file-kind={kind} onClick={() => setOpen(true)}>
    <FileChipContent kind={kind}>{link.children}</FileChipContent>
  </button>
    {open && <FileViewer key={origin + '\0' + target.path} origin={origin} target={target} title={title} conversation={conversation} onClose={() => setOpen(false)} />}
  </>;
}
