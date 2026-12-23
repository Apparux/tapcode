// @ts-check
// CSV 表格（範例插件）：把回覆裡 ```csv、```tsv 的程式碼區塊畫成表格。
// 規範見 docs/extensions/plugins.md；這裡示範 markdownRenderers：純函式、跳脫所有內容、只輸出白名單裡的標籤。

/** 最多畫幾行（太長的表格在手機上沒法看）。 */
const MAX_ROWS = 500;

/**
 * 照 RFC 4180 拆欄位：引號裡的分隔符號與換行照原樣，兩個引號代表一個引號。
 * @param {string} text
 * @param {string} separator
 * @returns {string[][]}
 */
function parse(text, separator) {
  /** @type {string[][]} */
  const rows = [];
  /** @type {string[]} */
  let row = [];
  let cell = '';
  let quoted = false;
  for (let index = 0; index < text.length; index++) {
    const char = text[index];
    if (quoted) {
      if (char === '"' && text[index + 1] === '"') {
        cell += '"';
        index++;
      } else if (char === '"') quoted = false;
      else cell += char;
    } else if (char === '"' && cell === '') quoted = true;
    else if (char === separator) {
      row.push(cell);
      cell = '';
    } else if (char === '\n' || char === '\r') {
      if (char === '\r' && text[index + 1] === '\n') index++;
      row.push(cell);
      rows.push(row);
      row = [];
      cell = '';
    } else cell += char;
  }
  if (cell !== '' || row.length) {
    row.push(cell);
    rows.push(row);
  }
  return rows;
}

/** @type {Record<string, string>} */
const ENTITIES = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };

/**
 * 對話內容是不可信的輸入（S-26）：每一格都跳脫。
 * @param {string} text
 */
const escapeHtml = (text) => text.replace(/[&<>"']/g, (char) => ENTITIES[char]);

/**
 * @param {string[]} cells
 * @param {'th' | 'td'} tag
 */
const line = (cells, tag) =>
  `<tr>${cells.map((cell) => `<${tag}>${escapeHtml(cell)}</${tag}>`).join('')}</tr>`;

tap.markdown.registerRenderer('csv', ({ source, language }) => {
  const rows = parse(source.trim(), language === 'tsv' ? '\t' : ',');
  if (!rows.length) return { kind: 'error', message: '没有内容' };
  const [head, ...body] = rows;
  const shown = body.slice(0, MAX_ROWS);
  const more =
    body.length > shown.length ? `<p>只显示前 ${MAX_ROWS} 行，共 ${body.length} 行</p>` : '';
  return {
    kind: 'html',
    html: `<table><thead>${line(head, 'th')}</thead><tbody>${shown.map((cells) => line(cells, 'td')).join('')}</tbody></table>${more}`,
  };
});
