// 「图表与公式」：```mermaid 畫成流程圖、時序圖（Mermaid，MIT），$…$ 這類公式畫成數學式（KaTeX，
// MIT）。兩個程式庫都很大，畫面上第一次出現公式或圖表時才載入；樣式（含 KaTeX 的字型）也到那時才加。
// 語法辨識、佔位、排隊、記住畫過的結果與放大看圖由核心做（web/src/richMarkdown.ts）。
import type { TapPageApi } from '../../../tap-plugin';

type Katex = typeof import('katex').default;
type Mermaid = typeof import('mermaid').default;

export function activate(tap: TapPageApi) {
  let styled = false;
  const style = () => {
    if (styled) return;
    styled = true;
    tap.addStylesheet('dist/katex/katex.min.css');
    tap.addStylesheet('dist/diagrams.css');
  };

  let katex: Promise<Katex> | null = null;
  const loadKatex = () => {
    style();
    return (katex ??= import('katex').then((module) => module.default));
  };
  tap.markdown.setMath(async (tex, display) =>
    (await loadKatex()).renderToString(tex, {
      displayMode: display,
      throwOnError: false,
      strict: 'ignore',
      output: 'htmlAndMathml',
    }),
  );

  let mermaid: Promise<Mermaid> | null = null;
  let configured: string | null = null;
  let serial = 0;
  tap.markdown.addBlock(['mermaid'], async (source, { scheme, font }) => {
    const engine = await (mermaid ??= import('mermaid').then((module) => module.default));
    const theme = scheme === 'dark' ? 'dark' : 'default';
    const wanted = `${theme}\u0000${font}`;
    if (configured !== wanted) {
      engine.initialize({
        startOnLoad: false,
        securityLevel: 'strict',
        suppressErrorRendering: true,
        theme,
        // 方塊不加陰影：深色主題的陰影是淺灰色，在深底上成了一圈光暈；Tap-Code 的卡片本來就只有邊框。
        themeVariables: { dropShadow: 'none' },
        ...(font ? { fontFamily: font } : {}),
        // 不用 HTML 標籤（foreignObject）：圖要能當成圖片放大看（Safari 的圖片裡畫不出 HTML）。
        htmlLabels: false,
        flowchart: { htmlLabels: false },
      });
      configured = wanted;
    }
    return (await engine.render(`tap-mermaid-${++serial}`, source)).svg;
  });
}
