/**
 * Tap-Code 插件的 API（第 2 版）。預設插件（plugins/default/<id>/）在頁面裡執行：入口模組匯出
 * `activate(tap)`，透過 tap 註冊畫法，可以傳回清理的函式（停用時呼叫）。宿主的實作在
 * web/src/extensions/pluginHost.ts；規範見 docs/extensions/plugins.md。
 * 自己做的插件（plugins/custom/<id>/）在沙箱裡執行，API 見 docs/extensions/api/tap-plugin.d.ts。
 *
 * 預設插件跟頁面共用同一份 React：建置時（scripts/build-plugins.mjs）`react`、`react/jsx-runtime`
 * 換成宿主提供的那一份，所以插件的元件能直接畫在輸入卡、設定頁裡，hook 也照常用。不要打包自己的
 * React 或 react-dom；lucide-react 這類只相依 react 的程式庫可以自己打包。
 */
import type { ComponentType, ReactNode, RefObject } from 'react';

/** 程式碼上色：傳回上色後的 HTML（只能有 span 與 hljs-* 的 class），認不得的語言傳回 null。 */
export type Highlighter = (code: string, language: string, limit?: number) => string | null;

/** 數學公式畫成 HTML（可以含 MathML）。 */
export type MathRenderer = (tex: string, display: boolean) => string | Promise<string>;

/** ```<語言> 的圍欄區塊畫成 SVG；畫不出來時丟出錯誤，畫面上照原文。 */
export type BlockRenderer = (
  source: string,
  context: {
    /** 介面現在是淺色還是深色。 */
    scheme: 'light' | 'dark';
    /** 介面的字體（CSS font-family）。 */
    font: string;
  },
) => Promise<string>;

/** 輸入框裡選取的範圍（textarea 的 selectionStart、selectionEnd）。 */
export interface TextRange {
  start: number;
  end: number;
}

/** 輸入框裡插件會用到的那幾個（見 ComposerContext 的 input）。 */
export interface ComposerInput {
  readonly value: string;
  readonly selectionStart: number;
  readonly selectionEnd: number;
  /** 會話輸入卡的輸入框才有：焦點在不在它上面（textarea 用 document.activeElement 比）。 */
  readonly focused?: boolean;
  focus(options?: FocusOptions): void;
  setSelectionRange(start: number, end: number): void;
  addEventListener(type: string, listener: EventListener): void;
  removeEventListener(type: string, listener: EventListener): void;
}

/**
 * 交給輸入卡 hook 的狀態：每個輸入卡（會話的與新会话頁的）各一份。送給 CLI 的小欄位（提問的「其他」
 * 回答、拒绝并说明）也各一份：外層是 `.addon-field`，action 在輸入框右邊、preview 在下面、note
 * 浮在上方，送出前同樣呼叫 prepareSend。
 */
export interface ComposerContext {
  /** 這個輸入卡的 CLI：claude、codex 或 shell */
  agent: string;
  /** 會話的 ID（新会话頁沒有）：可以用它記住這個會話自己的選擇 */
  sessionId?: string;
  /** 目前的草稿 */
  draft: string;
  /**
   * 輸入框（可能還沒掛上）：textarea，或會話輸入卡的輸入框（同樣有 value、selectionStart、
   * selectionEnd、focus、setSelectionRange、addEventListener，位置是草稿裡的位置；`focused` 只有
   * 它有）。
   */
  input: RefObject<ComposerInput | null>;
  /** 換掉草稿（不會送出）；selection 在畫面更新後套用到輸入框（null 表示不動） */
  replace(text: string, selection: TextRange | null): void;
}

/** 輸入卡 hook 傳回的東西：都可以不給。 */
export interface ComposerAddon {
  /** 浮在輸入卡上方的提示（例如「已转换 · 撤销」） */
  note?: ReactNode;
  /** 輸入框下方（例如同步預覽）；新会话頁只在草稿有字時顯示 */
  preview?: ReactNode;
  /** 送出鍵左邊的工具鍵；新会话頁選了終端（shell）時不顯示 */
  action?: ReactNode;
  /**
   * 送出前改寫要送的文字（各插件依啟用的順序，前一個的結果交給下一個）。傳回 null 就不送出，
   * 草稿照樣留著（例如轉換器載入失敗）。
   */
  prepareSend?(text: string): Promise<string | null>;
}

/** 每個輸入卡跑一次的 hook（照 React hook 的規則寫：每次呼叫的 hook 順序要一樣）。 */
export type ComposerHook = (context: ComposerContext) => ComposerAddon;

/**
 * 一個設定：設定頁的草稿靠它讀值、暫存改過的值、比對有沒有改、按「保存」時存回去。值存在哪裡
 * 由插件決定（例如這台裝置的 localStorage，再用 tap.settings 跟伺服器同步）。
 */
export interface Setting<T> {
  get(): T;
  set(value: T): void;
  /** React hook：目前的值，改了就重畫 */
  use(): T;
  /** 值改變時通知（傳回取消訂閱的函式） */
  subscribe(listener: () => void): () => void;
  /** 存起來的樣子（null 是預設值，不存） */
  encode(value: T): string | null;
  /** 目前的值存起來的樣子 */
  raw(): string | null;
  /** 換成伺服器上的值（存起來的樣子）：不算這台裝置改的 */
  load(raw: string | null): void;
  /** 測試用：忘掉讀過的值，下次重新讀 */
  reset(): void;
}

/** 設定項：id 對到設定頁裡那一列的 data-setting（Section、SwitchRow 的 setting），搜尋到時捲過去。 */
export interface SettingItem {
  id: string;
  label: string;
  keywords?: string;
}

/** 設定 → 插件 → 這個插件的頁面裡畫的設定。 */
export interface SettingsPage {
  /** 頁面的名稱（搜尋時的說明、第一層摘要的開頭），通常是插件的名稱 */
  title: string;
  /** 搜尋用的關鍵字：併進「插件」這一類 */
  keywords?: string;
  /** 頁面上的設定項：搜尋到時打開這一頁、捲到那一列閃一下 */
  items?: SettingItem[];
  /**
   * 目前的狀態，最重要的在前：設定第一層「插件」那一行顯示「名稱 第一項 · 其他項」，插件頁標題下的
   * 說明列加上第一項。只讀 drafts 裡列出的設定（它們一變就重算）。
   */
  summary?: () => string[];
  /** 頁面在草稿裡改的設定，與它在頁面上的那一列（標出「改過」）。 */
  drafts?: { setting: Setting<unknown>; item?: string }[];
  /** 頁面本身：用 tap.ui 的零件；改值用 tap.ui.useDraftSetting（按「保存」才生效）。 */
  Page: ComponentType;
}

/** 插件存在伺服器上的設定（手機與電腦共用）：鍵與值都由插件決定，要能轉成 JSON。 */
export type PluginSettings = Record<string, unknown>;

/** 設定頁的一組設定：小標題、圓角卡片、卡片下方的說明。 */
export type SectionComponent = ComponentType<{
  title?: string;
  note?: ReactNode;
  /** 對到 SettingItem 的 id */
  setting?: string;
  /** 自己有外框的內容不再包一層卡片 */
  card?: boolean;
  children: ReactNode;
}>;

/** 設定頁的開關列。 */
export type SwitchRowComponent = ComponentType<{
  setting?: string;
  title: string;
  note?: ReactNode;
  checked: boolean;
  onChange: (checked: boolean) => void;
}>;

/** 列右邊的分段選擇（選項少、字短時用）。 */
export type SegmentedComponent = <T extends string>(props: {
  name: string;
  label: string;
  value: T;
  options: readonly (readonly [T, string])[];
  onChange: (value: T) => void;
}) => ReactNode;

export interface TapPageApi {
  apiVersion: 2;
  plugin: { id: string; version: string };
  /** 插件包裡一個檔案的網址（帶著指紋，可以長期快取）。 */
  fileUrl(relative: string): string;
  /** 加一份插件包裡的樣式（.css，相對插件的資料夾）；停用時拿掉。樣式載好（或載入失敗）時 resolve。 */
  addStylesheet(relative: string): Promise<void>;
  markdown: {
    /** 回覆、檔案預覽裡的程式碼上色。 */
    setHighlighter(highlight: Highlighter): void;
    /** `$…$`、`$$…$$`、`\(…\)`、`\[…\]` 公式的畫法（語法由核心辨識）。 */
    setMath(render: MathRenderer): void;
    /** 這些語言的圍欄區塊畫成圖（核心先顯示原文，畫好換成圖，點了放大看）。 */
    addBlock(languages: string[], render: BlockRenderer): void;
  };
  composer: {
    /**
     * 每個輸入卡跑一次的 hook。傳回的 note、preview、action 由核心放進輸入卡的對應位置，送出前
     * 呼叫 prepareSend。停用時拿掉；也可以呼叫傳回的函式自己拿掉。
     */
    register(use: ComposerHook): () => void;
  };
  settings: {
    /** 讀伺服器上這個插件的設定；還沒存過時是 null。沒登入、離線時 reject。 */
    load(): Promise<PluginSettings | null>;
    /** 整份換掉伺服器上這個插件的設定（其他裝置會收到 onRemoteChange）。 */
    save(value: PluginSettings): Promise<void>;
    /**
     * 伺服器上的設定可能變了（其他裝置改的、連線剛接上、剛登入）時通知，自己的 save 也會引起一次。
     * 傳回取消的函式；停用時自動取消。
     */
    onRemoteChange(listener: () => void): () => void;
    /** 註冊設定頁（一個插件一頁，再註冊就換掉）；停用時拿掉。 */
    registerPage(page: SettingsPage): () => void;
  };
  search: {
    /**
     * 對話搜尋的字形對照：load 傳回「字 → 搜尋時當成的字」（例如繁體字 → 簡體字，換前換後長度要一樣），
     * 搜尋時兩邊都照它換過再比對。關鍵字有漢字時才呼叫，載過就留著；停用時拿掉。
     */
    setFolding(load: () => Promise<Map<string, string>>): void;
  };
  /** 設定頁的零件，跟核心的設定頁同一套外觀與搜尋定位（data-setting）。 */
  ui: {
    Section: SectionComponent;
    Segmented: SegmentedComponent;
    SwitchRow: SwitchRowComponent;
    /** 在設定頁裡讀寫草稿（改了標出來、按「保存」才生效）；不在設定頁時直接改。 */
    useDraftSetting<T>(setting: Setting<T>): [T, (value: T) => void];
  };
  /** CLI 的顯示名稱（claude → Claude Code）。 */
  agentName(agent: string): string;
}

/** 入口模組的形狀。 */
export interface TapPageModule {
  activate(tap: TapPageApi): void | (() => void) | Promise<void | (() => void)>;
}
