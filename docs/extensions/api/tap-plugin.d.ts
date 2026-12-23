/**
 * Tap-Code 插件 API 第 2 版的型別（草案）。
 *
 * 插件的程式跑在沙箱 iframe 裡：獨立的 opaque origin，拿不到 Tap-Code 的登入資訊、碰不到 Tap-Code 的
 * 頁面，也不能連網。插件只能透過全域的 `tap` 跟 Tap-Code 溝通；能用哪些功能，照 plugin.json 宣告、
 * 使用者安裝時同意的權限（permissions）。
 *
 * 規則（細節見 docs/extensions/plugins.md）：
 * - 處理函式要在時限內回覆，否則 Tap-Code 當作沒有回應，照原樣顯示或取消這次操作。
 * - 畫 Markdown 與上色的函式必須是純函式：同樣的輸入一定得到同樣的輸出（Tap-Code 會快取結果）。
 * - 傳回的 HTML、SVG、MathML 一律由 Tap-Code 過濾後才顯示；被過濾掉的部分不會出現。
 * - 插件不能替使用者送訊息給 CLI：最多換掉草稿，送不送由使用者按。
 */

declare namespace Tap {
  type ApiVersion = 2;

  type Agent = 'claude' | 'codex' | 'shell';

  type Unsubscribe = () => void;

  type Awaitable<T> = T | Promise<T>;

  interface PluginInfo {
    id: string;
    version: string;
  }

  interface HostInfo {
    /** Tap-Code 的版本。 */
    version: string;
    /** 這台裝置：手機與電腦的版面不同。 */
    device: 'phone' | 'desktop';
    /** 介面語言（BCP 47），例如 zh-CN。 */
    locale: string;
  }

  /** 主題的快照：已經算好的設計變數值，給畫圖、面板配色用（名稱照 tokens.json）。 */
  interface ThemeSnapshot {
    id: string;
    scheme: 'light' | 'dark';
    tokens: Readonly<Record<string, string>>;
  }

  // ---------- Markdown：畫程式碼區塊、上色（權限 markdown.render、markdown.highlight） ----------

  interface RenderInput {
    /** 程式碼區塊（或行內公式）的原文，最多 200 KB；更長的不會送來，照原文顯示。 */
    source: string;
    /** 區塊標的語言（小寫），或 contributes 裡宣告的別名。 */
    language: string;
    /** 行內的寫法（只有宣告 inline 的 math 才會收到）。 */
    inline: boolean;
    theme: ThemeSnapshot;
  }

  type RenderOutput =
    /** HTML 片段：只留安全的標籤與屬性，沿用正文的樣式；class 只留 tc- 開頭的工具類別。 */
    | { kind: 'html'; html: string }
    /** SVG：當成圖片顯示（不會執行裡面的程式、不載入外部資源），點了可以放大。 */
    | { kind: 'svg'; svg: string; alt?: string }
    /** MathML：只留數學標籤，跟著正文的字體與顏色。 */
    | { kind: 'mathml'; mathml: string }
    /** 純文字：照等寬字體顯示。 */
    | { kind: 'text'; text: string }
    /** 畫不出來：照原文顯示，底下附這句說明。 */
    | { kind: 'error'; message: string };

  /** 時限 3 秒；輸出最多 2 MB。 */
  type Renderer = (input: RenderInput) => Awaitable<RenderOutput>;

  /** 上色的分類，對應主題的 --hl-* 顏色。 */
  type HighlightScope =
    | 'keyword'
    | 'string'
    | 'number'
    | 'comment'
    | 'function'
    | 'type'
    | 'attr'
    | 'meta'
    | 'add'
    | 'del';

  /** 一段文字與它的分類；所有片段的 text 接起來必須等於原文。 */
  interface HighlightToken {
    text: string;
    scope?: HighlightScope;
  }

  interface HighlightInput {
    code: string;
    language: string;
  }

  /** 時限 1 秒；認不得這個語言時傳回 null（照原樣顯示）。 */
  type Highlighter = (input: HighlightInput) => Awaitable<HighlightToken[] | null>;

  // ---------- 輸入卡（權限 composer.read、composer.watch、composer.write） ----------

  interface ComposerContext {
    /** 草稿的文字；沒有 composer.read 權限時是 null。 */
    draft: string | null;
    agent: Agent;
  }

  type ComposerResult =
    | void
    /** 換掉草稿（要有 composer.write）。不會送出，使用者自己按送出。 */
    | { draft: string }
    /** 在輸入卡上方提示一句（要有 notify）。 */
    | { notice: string };

  /** 使用者按了輸入卡上這個插件的按鈕。時限 15 秒。 */
  type ComposerAction = (context: ComposerContext) => Awaitable<ComposerResult>;

  interface TransformInput {
    draft: string;
    agent: Agent;
    /** send：使用者按送出時（開了這個轉換的才會呼叫）；manual：使用者按了轉換的按鈕。 */
    reason: 'send' | 'manual';
  }

  /** 改寫草稿；傳回 null 表示不改。時限 3 秒，逾時照原稿送出並提示。 */
  type DraftTransform = (input: TransformInput) => Awaitable<{ draft: string } | null>;

  interface PreviewInput {
    draft: string;
    agent: Agent;
  }

  /** 輸入時的同步預覽（停手 300ms 後才呼叫）；傳回 null 收起預覽。時限 1 秒。 */
  type DraftPreview = (input: PreviewInput) => Awaitable<{ text: string } | null>;

  // ---------- 回覆的「更多」選單（權限 message.read） ----------

  interface MessageContext {
    /** 那一則回覆（最後的回答）的 Markdown 原文。 */
    reply: string;
    /** 這一輪的提問；還沒讀進來時是 null。 */
    prompt: string | null;
    agent: Agent;
  }

  type MessageResult =
    | void
    /** 在小框裡顯示結果，使用者可以複製或放進輸入卡。 */
    | { show: { title: string; text: string; markdown?: boolean } }
    /** 放進輸入卡（要有 composer.write），不會送出。 */
    | { draft: string }
    /** 提示一句（要有 notify）。 */
    | { notice: string };

  /** 時限 15 秒。 */
  type MessageAction = (context: MessageContext) => Awaitable<MessageResult>;

  // ---------- 設定、儲存、主題、提示、紀錄 ----------

  interface Settings {
    /** 使用者在設定頁填的值（照 contributes.settings；沒填的是 default）。 */
    get<T extends Record<string, unknown> = Record<string, unknown>>(): Promise<T>;
    onChange(listener: (settings: Record<string, unknown>) => void): Unsubscribe;
  }

  /** 插件自己的資料（權限 storage），手機與電腦共用；整份最多 1 MB，值必須能存成 JSON。 */
  interface Storage {
    get<T = unknown>(key: string): Promise<T | undefined>;
    set(key: string, value: unknown): Promise<void>;
    remove(key: string): Promise<void>;
    keys(): Promise<string[]>;
  }

  interface Theme {
    current(): ThemeSnapshot;
    onChange(listener: (theme: ThemeSnapshot) => void): Unsubscribe;
  }

  interface UI {
    /** 畫面上方的提示（權限 notify），同一個插件每分鐘最多 6 則。 */
    notify(text: string, options?: { kind?: 'info' | 'success' | 'error' }): void;
  }

  /** 寫進「插件 → 开发者」的紀錄（每個插件留最後 500 筆），不會送到別處。 */
  interface Log {
    debug(...values: unknown[]): void;
    info(...values: unknown[]): void;
    warn(...values: unknown[]): void;
    error(...values: unknown[]): void;
  }

  /** 面板頁（contributes.panels 的 page）與設定頁（settingsPage）裡才有。 */
  interface PanelHost {
    onResize(listener: (size: { width: number; height: number }) => void): Unsubscribe;
    /** 收起這個面板。 */
    close(): void;
  }

  interface API {
    readonly apiVersion: ApiVersion;
    readonly plugin: PluginInfo;
    readonly host: HostInfo;
    readonly markdown: {
      /** 照 contributes.markdownRenderers 宣告的語言註冊；沒宣告的語言註冊無效。 */
      registerRenderer(language: string, renderer: Renderer): void;
      /** 照 contributes.highlighters 宣告的語言；一個插件只能有一個。 */
      registerHighlighter(highlighter: Highlighter): void;
    };
    readonly composer: {
      onAction(id: string, action: ComposerAction): void;
      onTransform(id: string, transform: DraftTransform): void;
      onPreview(id: string, preview: DraftPreview): void;
    };
    readonly messages: {
      onAction(id: string, action: MessageAction): void;
    };
    readonly settings: Settings;
    readonly storage: Storage;
    readonly theme: Theme;
    readonly ui: UI;
    readonly log: Log;
    readonly panel?: PanelHost;
  }
}

/** Tap-Code 在插件的沙箱裡放好的全域物件（主程式開始執行前就有）。 */
declare const tap: Tap.API;
