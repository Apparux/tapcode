// 輸入卡的繁體轉換：送出鍵旁的「转为繁体」與選項、輸入框下方的同步預覽、轉換後的
// 提示；提問的「其他」、拒绝并说明這些小欄位也有（按鈕在輸入框右邊）。改寫自 codeg fork 的
// convert-to-traditional-button.tsx 與 traditional-preview.tsx，換成 textarea 與 Tap-Code 的
// 外觀；轉換與預覽的規則見 ./zhtw。useLangConvert 是交給 tap.composer.register 的 hook：
// 每個輸入卡跑一次，三個元件由核心放進輸入卡的對應位置（提示在上方、預覽在輸入框下方、
// 按鈕在送出鍵左邊），傳送前呼叫 prepareSend。
//
// - 「转为繁体」：有選取時只轉選取的文字，否則轉整則草稿；反引號裡的程式碼不轉。轉完
//   的提示帶「撤销」，按一次就整筆還原。
// - 旁邊的箭頭打開選項：「发送前自动转为繁体」（只影響這個會話，一開始照設定裡這種
//   CLI 的預設）、同步預覽、日常／正式寫法。shell 會話沒有這個箭頭，也從不自動轉換。
// - 開啟自動轉換時，傳送前先把整則草稿轉成繁體（斜線命令除外）；轉換器載入失敗就不
//   送出、草稿原樣保留——開了這個開關，就不該送出沒轉換的訊息。
// - 同步預覽：草稿有簡體時，在輸入框下方顯示轉換後的樣子，跟按「转为繁体」或傳送前
//   自動轉換逐字相同。有底線的詞點一下可換寫法，只套用在這則草稿；同一個詞第二次選
//   同一種寫法時，提議加進個人詞庫。
//
// 引擎與字典很大（獨立的 chunk），只在需要時載入：開著預覽或自動轉換、草稿裡有漢字時
// 趁閒置載入，或第一次按「转为繁体」時。所有按鈕都在 pointerdown 阻止預設行為，焦點
// 留在輸入框，手機鍵盤不會收起。
import {
  useDeferredValue,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type PointerEvent as ReactPointerEvent,
  type RefObject,
} from 'react';
import { Check, ChevronUp, CircleAlert, Languages, LoaderCircle, X } from 'lucide-react';
import type { ComposerAddon, ComposerContext } from '../../../tap-plugin';
import type { Piece } from './zhtw/engine';
import {
  draftConverter,
  draftOptions,
  getLoadedZhTw,
  zhtwStatus,
  loadZhTw,
  subscribeZhTwLoaded,
  targetPunctuation,
} from './zhtw/load';
import { isTaiwanPair, variant } from './zhtw/variants';
import {
  addPersonalRule,
  canConvertOnSend,
  convertOnSend,
  pairSetting,
  personalSetting,
  previewSetting,
  recordPick,
  removePersonalRule,
  sendDefaultsSetting,
  sessionOverride,
  STYLE_OPTIONS,
  styleSetting,
} from './zhtw/settings';
import {
  buildPreview,
  previewText,
  convertDraft,
  hasHan,
  isSlashCommand,
  mapSelection,
  type DraftPreview,
  type PreviewNode,
  type TextRange,
} from './zhtw/text';

const NO_CHOICES: ReadonlyMap<string, string> = new Map();

/** 按鈕不搶輸入框的焦點：手機鍵盤不會收起，選取範圍也還在 */
const keepFocus = (event: ReactPointerEvent) => event.preventDefault();

interface Note {
  text: string;
  error?: boolean;
  action?: { label: string; run: () => void };
  /** 只在草稿還是這個樣子時有效（「撤销」）；草稿一變就收起 */
  whileDraft?: string;
}

export type ZhTw = ReturnType<typeof useZhTw>;

/** 交給 tap.composer.register：這個輸入卡的轉換按鈕、同步預覽、提示與傳送前的轉換。 */
export function useLangConvert(context: ComposerContext): ComposerAddon {
  const zh = useZhTw(context);
  return {
    note: <ZhTwNote zh={zh} />,
    preview: <ZhTwPreview zh={zh} />,
    action: <ZhTwConvert zh={zh} />,
    prepareSend: zh.prepareSend,
  };
}

// 插件在執行就是啟用了（停用時宿主拿掉整個輸入卡的部分），這裡不必再查。
// sessionId 有給才記得住卸載前切換過的值，同一個會話的輸入卡與小欄位（提問的「其他」、拒绝并说明）
// 共用（見 sessionOverride）；沒給時只在這個輸入卡存在期間有效。
/** 焦點在不在輸入框上：會話輸入卡的輸入框有 focused，textarea 照 document.activeElement 比。 */
const hasFocus = (element: NonNullable<ComposerContext['input']['current']>) =>
  element.focused ?? (document.activeElement as unknown) === element;

export function useZhTw({ agent, sessionId, draft, input, replace }: ComposerContext) {
  const pair = pairSetting.use();
  const engine = useSyncExternalStore(subscribeZhTwLoaded, getLoadedZhTw, () => null);
  const status = useSyncExternalStore(subscribeZhTwLoaded, zhtwStatus, zhtwStatus);
  const previewOn = previewSetting.use();
  const style = styleSetting.use();
  const personal = personalSetting.use();
  const defaults = sendDefaultsSetting.use();
  // 這個會話自己切換過的值；null 表示照設定裡的預設
  const shared = useSyncExternalStore(sessionOverride.subscribe, () =>
    sessionId === undefined ? null : sessionOverride.get(sessionId),
  );
  const [own, setOwn] = useState<boolean | null>(null);
  const override = sessionId === undefined ? own : shared;
  const autoConvert = convertOnSend(agent, defaults, override);
  // 這則草稿在預覽裡點選過的寫法（原文 → 寫法）：預覽、轉換與傳送都用它
  const [choices, setChoices] = useState(NO_CHOICES);
  const [busy, setBusy] = useState(false);
  const [note, setNote] = useState<Note | null>(null);
  const latest = useRef({ draft, choices });
  latest.current = { draft, choices };

  // 輸入法組字中不轉換：程式改掉草稿會打斷組字
  const composing = useRef(false);
  useEffect(() => {
    const element = input.current;
    if (!element) return;
    const start = () => (composing.current = true);
    const end = () => (composing.current = false);
    element.addEventListener('compositionstart', start);
    element.addEventListener('compositionend', end);
    return () => {
      element.removeEventListener('compositionstart', start);
      element.removeEventListener('compositionend', end);
    };
  }, [input]);

  // 草稿清空（送出後）就忘掉這則草稿的選擇
  useEffect(() => {
    if (!draft) setChoices(NO_CHOICES);
  }, [draft]);

  // 草稿變了，「撤销」就不再適用；其他提示幾秒後自己收起
  useEffect(() => {
    if (note?.whileDraft !== undefined && note.whileDraft !== draft) setNote(null);
  }, [draft, note]);
  useEffect(() => {
    if (!note) return;
    const timer = window.setTimeout(
      () => setNote((current) => (current === note ? null : current)),
      note.action ? 6000 : 3000,
    );
    return () => window.clearTimeout(timer);
  }, [note]);

  // 開著繁體預覽或自動轉換時，輸入框一拿到焦點（或草稿裡本來就有中文）就趁閒置分段建好引擎：
  // 打第一個字之前多半已經好了（建引擎的那幾百毫秒不會落在打字的時候）。只是打開會話看對話、
  // 不打字時不載入（字典壓縮後還有四百多 KB，手機上解析、建引擎都要時間）。
  const [engaged, setEngaged] = useState(false);
  useEffect(() => {
    const element = input.current;
    if (engaged || !element) return;
    if (hasFocus(element)) {
      setEngaged(true);
      return;
    }
    const engage = () => setEngaged(true);
    element.addEventListener('focus', engage);
    return () => element.removeEventListener('focus', engage);
  }, [engaged, input]);
  const wanted =
    !engine && agent !== 'shell' && (previewOn || autoConvert) && (engaged || hasHan(draft));
  useEffect(() => {
    if (!wanted) return;
    // 趁閒置時載入，打字時已經準備好，也不會在載入當下卡住輸入
    const load = () => {
      loadZhTw().catch(() => {});
    };
    if (typeof window.requestIdleCallback === 'function') {
      const id = window.requestIdleCallback(load, { timeout: 2000 });
      return () => window.cancelIdleCallback(id);
    }
    const id = window.setTimeout(load, 200);
    return () => window.clearTimeout(id);
  }, [wanted]);

  const deferred = useDeferredValue(draft);
  // 同步預覽框：開著預覽就一直在（跟 codeg 一樣）。草稿空著時說會顯示什麼、轉換還在載入時說一聲，
  // 有字就顯示轉換後的樣子，不用轉時註明「无需转换」；斜線命令照原文顯示（原樣交給 CLI）。
  const previewOpen = previewOn && agent !== 'shell';
  const slash = isSlashCommand(deferred);
  const preview = useMemo<DraftPreview | null>(() => {
    if (!previewOpen || !deferred.trim() || !engine) return null;
    if (slash) return { nodes: [{ kind: 'text', text: deferred }], converted: false };
    return buildPreview(
      engine,
      deferred,
      draftOptions(engine, deferred, choices),
      targetPunctuation(pair),
    );
    // style 與 personal 由 draftOptions 讀目前的值；列進來是為了它們一變就重算
  }, [previewOpen, engine, deferred, slash, choices, style, personal, pair]);
  const previewNote = !preview
    ? null
    : slash
      ? '斜杠命令原样发送'
      : !preview.converted && previewText(preview.nodes) === deferred
        ? '无需转换'
        : null;

  // 引擎載入失敗：在預覽框說原因，可以重試（不再安靜地什麼都不顯示）。
  const failure = previewOpen && status.state === 'failed' ? (status.error ?? '未知错误') : null;

  const selection = (): TextRange | null => {
    const element = input.current;
    if (!element || !hasFocus(element)) return null;
    return { start: element.selectionStart, end: element.selectionEnd };
  };

  /** 「转为繁体」：有選取時只轉選取的文字，否則轉整則草稿。 */
  const convertNow = async () => {
    if (busy || composing.current || !hasHan(latest.current.draft)) return;
    let zh = getLoadedZhTw();
    if (!zh) {
      setBusy(true);
      try {
        zh = await loadZhTw();
      } catch {
        setNote({ text: '转换器加载失败，请稍后再试', error: true });
        return;
      } finally {
        setBusy(false);
      }
    }
    // 載入期間可能又打了字：以當下的草稿與選取為準
    const text = latest.current.draft;
    const range = selection();
    const result = convertDraft(text, draftConverter(zh, text, latest.current.choices), range);
    if (result.edits.length === 0) {
      setNote({
        text: isTaiwanPair(pair)
          ? '没有需要转换的简体字或标点'
          : `没有需要转成${variant(pair.to).short}的文字`,
      });
      return;
    }
    replace(result.text, range && mapSelection(result.edits, range));
    setNote({
      text: `已转为${variant(pair.to).short}`,
      action: { label: '撤销', run: () => replace(text, range) },
      whileDraft: result.text,
    });
  };

  /**
   * 傳送前：開啟自動轉換時先把整則草稿（不管選取）轉成繁體，回傳要送出的文字。
   * 轉換器還沒載入就等它載入，再以當下的草稿為準；載入失敗回傳 null，不送出。
   */
  const prepareSend = async (text: string): Promise<string | null> => {
    if (!autoConvert || !hasHan(text) || isSlashCommand(text)) return text;
    let zh = getLoadedZhTw();
    if (!zh) {
      try {
        zh = await loadZhTw();
      } catch {
        setNote({ text: '转换器加载失败，消息没有发送', error: true });
        return null;
      }
      text = latest.current.draft;
      if (!hasHan(text) || isSlashCommand(text)) return text;
    }
    const result = convertDraft(text, draftConverter(zh, text, latest.current.choices));
    if (result.edits.length) replace(result.text, null);
    return result.text;
  };

  /** 預覽裡選了一種寫法：只套用在這則草稿；第二次選同一種非預設寫法時提議記住。 */
  const choose = (piece: Piece, text: string) => {
    const usual = piece.options?.[0];
    setChoices((current) => {
      const next = new Map(current);
      if (text === usual) next.delete(piece.source);
      else next.set(piece.source, text);
      return next;
    });
    if (text === usual || piece.reason === 'personal' || personal.get(piece.source) === text)
      return;
    if (recordPick(piece.source, text) === 2) {
      setNote({
        text: `以后“${piece.source}”都转成“${text}”吗？`,
        action: { label: '好', run: () => addPersonalRule(piece.source, text) },
      });
    }
  };

  /** 「以后都这样转」：加進個人詞庫，這則草稿的選擇就不必再記。 */
  const remember = (piece: Piece) => {
    addPersonalRule(piece.source, piece.text);
    setChoices((current) => {
      if (!current.has(piece.source)) return current;
      const next = new Map(current);
      next.delete(piece.source);
      return next;
    });
    setNote({ text: `已加入个人词库：${piece.source} → ${piece.text}` });
  };

  return {
    pair,
    canToggle: canConvertOnSend(agent),
    autoConvert,
    setAutoConvert: (on: boolean) => {
      if (sessionId !== undefined) sessionOverride.set(sessionId, on);
      else setOwn(on);
    },
    previewOn,
    style,
    busy,
    canConvert: hasHan(draft),
    convertNow,
    prepareSend,
    previewOpen,
    draftEmpty: !deferred.trim(),
    preview,
    previewNote,
    failure,
    retry: () => {
      loadZhTw().catch(() => {});
    },
    choose,
    remember,
    forget: (piece: Piece) => removePersonalRule(piece.source),
    note,
    dismissNote: () => setNote(null),
  };
}

/** 點在 refs 以外的地方、或按 Esc 時呼叫 onClose */
function useDismiss(
  open: boolean,
  refs: readonly RefObject<HTMLElement | null>[],
  onClose: (escape: boolean) => void,
) {
  const latest = useRef({ refs, onClose });
  latest.current = { refs, onClose };
  useEffect(() => {
    if (!open) return;
    const pointer = (event: PointerEvent) => {
      const target = event.target as Node;
      if (latest.current.refs.some((ref) => ref.current?.contains(target))) return;
      latest.current.onClose(false);
    };
    const key = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return;
      event.preventDefault();
      latest.current.onClose(true);
    };
    document.addEventListener('pointerdown', pointer, true);
    document.addEventListener('keydown', key);
    return () => {
      document.removeEventListener('pointerdown', pointer, true);
      document.removeEventListener('keydown', key);
    };
  }, [open]);
}

/** 送出鍵旁的「转为繁体」，Claude Code 與 Codex 另有選項箭頭。 */
export function ZhTwConvert({ zh }: { zh: ZhTw }) {
  const [open, setOpen] = useState(false);
  const toggle = useRef<HTMLButtonElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  // 同時可能掛著幾個會話的輸入卡，id 要各自獨立
  const id = useId();
  const target = variant(zh.pair.to);
  const source = variant(zh.pair.from);
  const taiwan = isTaiwanPair(zh.pair);
  const label = `转为${target.label}`;
  useDismiss(open, [panel, toggle], (escape) => {
    setOpen(false);
    if (escape && panel.current?.contains(document.activeElement)) toggle.current?.focus();
  });
  // 從箭頭往左展開；界面字号大、螢幕窄時左邊可能超出畫面，往右挪回來。用鍵盤打開時
  // 把焦點移進選項；用指標打開時焦點留在輸入框。
  const keyboardOpen = useRef(false);
  useLayoutEffect(() => {
    const element = panel.current;
    if (!open || !element) return;
    const overflow = 8 - element.getBoundingClientRect().left;
    if (overflow > 0) element.style.right = `${-overflow}px`;
    if (keyboardOpen.current) element.querySelector<HTMLElement>('button')?.focus();
  }, [open]);

  return (
    <div className={`zhtw-convert${zh.autoConvert ? ' is-on' : ''}`}>
      <button
        type="button"
        className="tool-button is-icon zhtw-action"
        onPointerDown={keepFocus}
        onClick={() => void zh.convertNow()}
        disabled={zh.busy || !zh.canConvert}
        aria-label={`转为${target.short}`}
        title={zh.autoConvert ? `${label} · 发送前会自动转为${target.short}` : label}
      >
        {zh.busy ? (
          <LoaderCircle size={15} className="spin" aria-hidden />
        ) : (
          <Languages size={16} strokeWidth={1.75} aria-hidden />
        )}
      </button>
      {zh.canToggle && (
        <button
          ref={toggle}
          type="button"
          className="tool-button zhtw-more"
          onPointerDown={keepFocus}
          onClick={(event) => {
            keyboardOpen.current = event.detail === 0;
            setOpen((value) => !value);
          }}
          aria-label="语言转换选项"
          aria-haspopup="dialog"
          aria-expanded={open}
        >
          <ChevronUp size={14} strokeWidth={1.75} aria-hidden />
        </button>
      )}
      {open && zh.canToggle && (
        <div ref={panel} className="zhtw-menu" role="dialog" aria-label="语言转换选项">
          <button
            type="button"
            role="switch"
            aria-checked={zh.autoConvert}
            aria-labelledby={`${id}-auto`}
            aria-describedby={`${id}-auto-hint`}
            className="zhtw-switch-row"
            onPointerDown={keepFocus}
            onClick={() => zh.setAutoConvert(!zh.autoConvert)}
          >
            <span>
              <strong id={`${id}-auto`}>发送前自动转为{target.short}</strong>
              <small id={`${id}-auto-hint`}>
                只影响这个会话；默认值在设置里改。斜杠命令、反引号里的代码与文件引用不转
              </small>
            </span>
            <span className="zhtw-switch" aria-hidden />
          </button>
          <button
            type="button"
            role="switch"
            aria-checked={zh.previewOn}
            aria-labelledby={`${id}-preview`}
            aria-describedby={`${id}-preview-hint`}
            className="zhtw-switch-row"
            onPointerDown={keepFocus}
            onClick={() => previewSetting.set(!zh.previewOn)}
          >
            <span>
              <strong id={`${id}-preview`}>同步预览</strong>
              <small id={`${id}-preview-hint`}>
                草稿有{source.short}时在输入框下方显示转成{target.short}的结果
                {taiwan ? '，点有下划线的词可以换写法' : ''}
              </small>
            </span>
            <span className="zhtw-switch" aria-hidden />
          </button>
          {taiwan && (
            <div className="zhtw-style">
              <span id={`${id}-style`}>写法</span>
              <div role="radiogroup" aria-labelledby={`${id}-style`}>
                {STYLE_OPTIONS.map((item) => (
                  <button
                    key={item.value}
                    type="button"
                    role="radio"
                    aria-checked={zh.style === item.value}
                    onPointerDown={keepFocus}
                    onClick={() => styleSetting.set(item.value)}
                  >
                    <strong>{item.label}</strong>
                    <small>{item.hint}</small>
                  </button>
                ))}
              </div>
            </div>
          )}
        </div>
      )}
    </div>
  );
}

/** 轉換後的提示（「已转为繁体 · 撤销」、要不要記住某個寫法、載入失敗），浮在輸入卡上方。 */
export function ZhTwNote({ zh }: { zh: ZhTw }) {
  const { note } = zh;
  return (
    <div className="zhtw-note-anchor" role="status" aria-live="polite">
      {note && (
        <div className={`zhtw-note${note.error ? ' is-error' : ''}`}>
          <span>{note.text}</span>
          {note.action && (
            <button
              type="button"
              className="text-button"
              onPointerDown={keepFocus}
              onClick={() => {
                note.action?.run();
                zh.dismissNote();
              }}
            >
              {note.action.label}
            </button>
          )}
          <button
            type="button"
            className="icon-button is-small"
            aria-label="关闭提示"
            onPointerDown={keepFocus}
            onClick={zh.dismissNote}
          >
            <X size={14} strokeWidth={1.75} aria-hidden />
          </button>
        </div>
      )}
    </div>
  );
}

type Choice = Extract<PreviewNode, { kind: 'choice' }>;

/** 預覽裡點選一個詞時打開的寫法清單 */
interface Chooser {
  index: number;
  node: Choice;
  left: number;
  bottom: number;
  keyboard: boolean;
}

/** 輸入框下方的同步預覽：草稿有簡體時才出現。 */
export function ZhTwPreview({ zh }: { zh: ZhTw }) {
  const { preview } = zh;
  const wrap = useRef<HTMLDivElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  const [chooser, setChooser] = useState<Chooser | null>(null);
  const opener = useRef<HTMLButtonElement | null>(null);

  // 草稿或寫法一變，原本那個詞可能不在了：收起
  useEffect(() => setChooser(null), [preview]);
  useDismiss(chooser !== null, [panel, opener], (escape) => {
    setChooser(null);
    if (escape && panel.current?.contains(document.activeElement)) opener.current?.focus();
  });
  // 不超出預覽的左右邊；用鍵盤打開時焦點移到目前的寫法上
  useLayoutEffect(() => {
    const element = panel.current;
    const box = wrap.current;
    if (!chooser || !element || !box) return;
    const max = Math.max(0, box.clientWidth - element.offsetWidth);
    element.style.left = `${Math.min(Math.max(0, chooser.left), max)}px`;
    if (chooser.keyboard)
      (
        element.querySelector<HTMLElement>('[aria-checked="true"]') ??
        element.querySelector<HTMLElement>('button')
      )?.focus();
  }, [chooser]);

  if (!zh.previewOpen) return null;
  const target = variant(zh.pair.to).short;
  if (zh.failure) {
    return (
      <div className="zhtw-preview-wrap">
        <div className="zhtw-preview is-error" role="status">
          <CircleAlert size={13} strokeWidth={1.75} aria-hidden />
          <p>
            转换没有载入：<code>{zh.failure}</code>
          </p>
          <button
            type="button"
            className="text-button"
            onPointerDown={keepFocus}
            onClick={zh.retry}
          >
            重试
          </button>
        </div>
      </div>
    );
  }
  if (!preview) {
    // 草稿空著、或轉換還在載入：框照樣在，說會顯示什麼
    return (
      <div className="zhtw-preview-wrap">
        <div className="zhtw-preview" role="group" aria-label={`转成${target}后的样子`}>
          {zh.draftEmpty ? (
            <Languages size={13} strokeWidth={1.75} aria-hidden />
          ) : (
            <LoaderCircle size={13} strokeWidth={1.75} className="spin" aria-hidden />
          )}
          <p className="zhtw-preview-hint">
            {zh.draftEmpty ? `输入的文字会在这里显示成${target}` : '正在载入转换…'}
          </p>
        </div>
      </div>
    );
  }

  const open = (index: number, node: Choice, button: HTMLButtonElement, keyboard: boolean) => {
    if (chooser?.index === index) {
      setChooser(null);
      return;
    }
    const box = wrap.current?.getBoundingClientRect();
    const rect = button.getBoundingClientRect();
    if (!box) return;
    opener.current = button;
    setChooser({
      index,
      node,
      left: rect.left - box.left,
      bottom: box.bottom - rect.top + 6,
      keyboard,
    });
  };

  const piece = chooser?.node.piece;
  const fromDictionary = piece?.reason === 'personal';
  return (
    <div className="zhtw-preview-wrap" ref={wrap}>
      <div
        className="zhtw-preview"
        role="group"
        aria-label={`转成${target}后的样子`}
        onScroll={() => setChooser(null)}
      >
        <Languages size={13} strokeWidth={1.75} aria-hidden />
        <p>
          {preview.nodes.map((node, index) => {
            switch (node.kind) {
              case 'text':
                return <span key={index}>{node.text}</span>;
              case 'code':
                return <code key={index}>{node.text}</code>;
              case 'break':
                return <br key={index} />;
              case 'choice':
                return (
                  <button
                    key={index}
                    type="button"
                    className={`zhtw-choice${node.piece.chosen || node.piece.reason === 'personal' ? ' is-chosen' : ''}`}
                    aria-label={`${node.text}，原文“${node.piece.source}”，点选可换写法`}
                    aria-haspopup="dialog"
                    aria-expanded={chooser?.index === index}
                    onPointerDown={keepFocus}
                    onClick={(event) => open(index, node, event.currentTarget, event.detail === 0)}
                  >
                    {node.text}
                  </button>
                );
            }
          })}
          {zh.previewNote && <span className="zhtw-preview-note">{zh.previewNote}</span>}
        </p>
      </div>
      {chooser && piece && (
        <div
          ref={panel}
          className="zhtw-chooser"
          role="dialog"
          aria-label={`“${piece.source}”的写法`}
          style={{ left: chooser.left, bottom: chooser.bottom }}
        >
          <div className="zhtw-chooser-source">
            原文<span>{piece.source}</span>
          </div>
          <div role="radiogroup" aria-label="写法">
            {(piece.options ?? []).map((option, index) => (
              <button
                key={option}
                type="button"
                role="radio"
                aria-checked={option === piece.text}
                className="zhtw-option"
                onPointerDown={keepFocus}
                onClick={() => {
                  zh.choose(piece, option);
                  setChooser(null);
                }}
              >
                <Check size={14} strokeWidth={2} aria-hidden />
                <span>{option}</span>
                {index === 0 && <small>默认</small>}
              </button>
            ))}
          </div>
          <div className="zhtw-chooser-foot">
            <button
              type="button"
              onPointerDown={keepFocus}
              onClick={() => {
                if (fromDictionary) zh.forget(piece);
                else zh.remember(piece);
                setChooser(null);
              }}
            >
              {fromDictionary ? '从个人词库移除' : '以后都这样转'}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}
