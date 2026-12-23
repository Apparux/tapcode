// 打包的字型：用到時才載入的字族與檔案、等寬字型一格的量法。由 tool/fonts/build.py 產生，不要手改。

/// 等寬字型一格的量法（em）：上伸、下伸（瀏覽器量到的：有 USE_TYPO_METRICS 時是 OS/2 的 typo，否則是 hhea）與
/// 'W' 的字寬（xterm.js 照它量）。
typedef MonoMetrics = ({double ascent, double descent, double advance});

const monoMetrics = <String, MonoMetrics>{
  'FiraCode': (ascent: 0.99, descent: 0.322, advance: 0.6),
  'GeistMono': (ascent: 1.005, descent: 0.295, advance: 0.6),
  'IBMPlexMono': (ascent: 1.025, descent: 0.275, advance: 0.6),
  'Inconsolata': (ascent: 0.859, descent: 0.19, advance: 0.5),
  'JetBrainsMono': (ascent: 1.02, descent: 0.3, advance: 0.6),
  'MapleMono': (ascent: 1.02, descent: 0.3, advance: 0.6),
};

/// 有預設開著的連字（calt、liga）的等寬字型：終端裡關掉。
const ligatureFonts = {'FiraCode', 'JetBrainsMono', 'MapleMono'};

/// 用到時才載入的字族（assets/fonts/extra/，不在 pubspec.yaml 的 fonts 裡）：字族 → 各粗細的檔。
const lazyFonts = <String, List<String>>{
  'Geist': ['Geist-400.ttf', 'Geist-500.ttf', 'Geist-600.ttf', 'Geist-700.ttf'],
  'IBMPlexSans': ['IBMPlexSans-400.ttf', 'IBMPlexSans-500.ttf', 'IBMPlexSans-600.ttf'],
  'JetBrainsMono': ['JetBrainsMono-400.ttf', 'JetBrainsMono-500.ttf', 'JetBrainsMono-600.ttf', 'JetBrainsMono-700.ttf'],
  'GeistMono': ['GeistMono-400.ttf', 'GeistMono-500.ttf', 'GeistMono-600.ttf', 'GeistMono-700.ttf'],
  'FiraCode': ['FiraCode-400.ttf', 'FiraCode-500.ttf', 'FiraCode-600.ttf', 'FiraCode-700.ttf'],
  'IBMPlexMono': ['IBMPlexMono-400.ttf', 'IBMPlexMono-600.ttf'],
  'MapleMono': ['MapleMono-400.ttf', 'MapleMono-600.ttf'],
  'NotoSerifSC': ['NotoSerifSC-400.ttf', 'NotoSerifSC-700.ttf'],
};
