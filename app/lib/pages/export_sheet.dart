// 匯出對話：整份對話寫成 Markdown、獨立的 HTML 檔，或畫成一張圖片（只有提問與回覆）。可以複製、下載，iPhone、Mac 上
// 另外能叫出系統的分享面板存到檔案、傳給別人。對應 web/src/ExportSheet.tsx，樣式照 export.css；數字照網頁端手機版量的
// （app/tool/spec/pages.mjs 的 export 情境）。
// 跟網頁端的差別：
// - 「下载」：iPhone 上打開系統的「存储到文件」，Mac 上是存檔對話框（file_picker 的 saveFile）；網頁版照瀏覽器下載。
// - 「分享…」：網頁端瀏覽器能分享檔案時才有（iPhone 的 Safari 有）；這裡 iPhone、Mac 一律有（share_plus，系統的分享面板），
//   Flutter 網頁版沒有。
import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:share_plus/share_plus.dart';

import '../api/api.dart';
import '../logic/chat_image.dart' show ImageParts;
import '../logic/export_chat.dart';
import '../logic/transcript.dart';
import '../platform/platform.dart' show ImageCopy, copyPng;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show DocScroll;
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx, Segmented, SegmentItem, SwitchRow;
import '../ui/icon.dart';
import '../ui/markdown_html.dart';
import '../ui/markdown_plugins.dart' show markdownPlugins;
import '../ui/sheet.dart';
import 'session/share_card.dart' show RenderedImage, renderShareImage;

enum ExportFormat { md, html, png }

const _formats = [
  (id: ExportFormat.md, label: 'Markdown', hint: '.md'),
  (id: ExportFormat.html, label: 'HTML', hint: '.html'),
  (id: ExportFormat.png, label: '图片', hint: '.png'),
];

const _types = {ExportFormat.md: 'text/markdown', ExportFormat.html: 'text/html', ExportFormat.png: 'image/png'};

/// 整份對話紀錄：先讀最新的一段，再一段一段往前讀到開頭。
Future<List<TranscriptEvent>> wholeTranscript(Api api, String sessionId) async {
  final path = '/sessions/${Uri.encodeComponent(sessionId)}/transcript';
  final first = TranscriptPage.fromJson(await api.get<Map<String, dynamic>>(path));
  if (!first.available) throw const ApiError('这个会话还没有对话记录', 0);
  var events = first.events;
  var start = first.start;
  var more = first.more;
  while (more && start > 0) {
    final page = TranscriptPage.fromJson(await api.get<Map<String, dynamic>>('$path?before=$start&prompts=100'));
    if (!page.available || page.agentSessionId != first.agentSessionId) break;
    events = [...page.events, ...events];
    // 沒有往前推進（讀不到更早的內容）就停，免得一直重複同一頁。
    if (page.start >= start) break;
    start = page.start;
    more = page.more;
  }
  return events;
}

String _kb(int size) => size < 1024 ? '$size B' : '${(size / 1024).toStringAsFixed(size < 10 * 1024 ? 1 : 0)} KB';

/// 打開「导出对话」（頂欄「⋯」的「导出对话…」、「管理会话」的「导出对话」）。[meta] 在讀進來時取一次（匯出的時刻、標題）。
Future<void> showExportSheet(
  BuildContext context, {
  required ServerSpace space,
  required String sessionId,
  required ExportMeta Function() meta,
}) => showSheet<void>(
  context,
  title: '导出对话',
  builder: (context) => ExportSheet(api: space.api, sessionId: sessionId, meta: meta),
);

/// 匯出圖片點擊「复制」後的提示文字；Android 呼叫系統分享面板時改提示「已打开系统分享」，避免與分享面板矛盾。
@visibleForTesting
String exportCopyPngMessage({required ImageCopy? result, bool web = kIsWeb, TargetPlatform? platform}) {
  if (result == ImageCopy.copied) return '已复制';
  if (!web && (platform ?? defaultTargetPlatform) == TargetPlatform.android) {
    return result == ImageCopy.saved ? '已打开系统分享' : '无法分享图片，请改用下载';
  }
  return web ? '此浏览器不能复制图片，请改用下载' : '本机不能复制图片，请改用下载';
}

class ExportSheet extends StatefulWidget {
  const ExportSheet({super.key, required this.api, required this.sessionId, required this.meta, this.load});

  final Api api;
  final String sessionId;
  final ExportMeta Function() meta;

  /// 測試用：換掉讀對話紀錄（不經後端）。
  final Future<List<TranscriptEvent>> Function()? load;

  @override
  State<ExportSheet> createState() => _ExportSheetState();
}

class _ExportSheetState extends State<ExportSheet> {
  var _format = ExportFormat.md;
  var _steps = false;
  var _attempt = 0;

  /// 讀到的一輪一輪與標題那一行；讀不到時是 [_loadError]。
  ({List<ExportTurn> turns, ExportMeta meta})? _ready;
  String? _loadError;

  /// 圖片：畫好的、正在畫、畫不出來的原因。
  RenderedImage? _image;
  var _drawing = false;
  String? _imageError;
  List<ExportTurn>? _drawn;
  String _done = '';
  Timer? _doneTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  @override
  void dispose() {
    _doneTimer?.cancel();
    _image?.dispose();
    super.dispose();
  }

  Future<void> _read() async {
    final attempt = ++_attempt;
    setState(() {
      _ready = null;
      _loadError = null;
    });
    try {
      final events = await (widget.load ?? () => wholeTranscript(widget.api, widget.sessionId))();
      if (!mounted || attempt != _attempt) return;
      final timeline = buildTimeline(events);
      final turns = exportTurns(closeLastRound(timeline.items));
      // 從「管理会话」打開時手上沒有對話的狀態：模型照紀錄裡最後用的寫。
      final base = widget.meta();
      final status = timeline.status;
      final model =
          base.model ??
          ((status?.model ?? '').isNotEmpty || (status?.modelName ?? '').isNotEmpty ? modelLabel(status) : null);
      setState(
        () => _ready = (
          turns: turns,
          meta: ExportMeta(
            title: base.title,
            agent: base.agent,
            project: base.project,
            model: model,
            exportedAt: base.exportedAt,
          ),
        ),
      );
      if (_format == ExportFormat.png) unawaited(_draw());
    } on Object catch (failure) {
      if (mounted && attempt == _attempt) {
        setState(() => _loadError = failure is ApiError ? failure.message : '$failure');
      }
    }
  }

  /// 選了圖片才畫（要一點時間），只畫一次；畫好在面板裡先看一眼。
  Future<void> _draw() async {
    final ready = _ready;
    if (ready == null || identical(_drawn, ready.turns)) return;
    _drawn = ready.turns;
    setState(() {
      _drawing = true;
      _imageError = null;
    });
    try {
      final rendered = await renderShareImage(
        meta: ready.meta,
        turns: ready.turns,
        parts: ImageParts.defaults,
        theme: TapTheme.of(context),
      );
      if (!mounted) {
        rendered.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = rendered;
      });
    } on Object catch (failure) {
      if (mounted) setState(() => _imageError = '$failure'.isNotEmpty ? '$failure' : '没能生成图片');
    } finally {
      if (mounted) setState(() => _drawing = false);
    }
  }

  String get _text {
    final ready = _ready;
    if (ready == null || _format == ExportFormat.png) return '';
    return _format == ExportFormat.md
        ? toMarkdown(ready.meta, ready.turns, steps: _steps)
        : toHtml(
            ready.meta,
            ready.turns,
            steps: _steps,
            // 「代码高亮」開著時程式碼區塊照網頁端一樣寫成上了色的 HTML（markdown.ts 的 highlight）。
            markdown: (text) => markdownHtml(text, highlight: markdownPlugins.value.htmlHighlight),
          );
  }

  /// 要存、要分享的內容。
  Uint8List? _bytes(String text) =>
      _format == ExportFormat.png ? _image?.png : (text.isEmpty ? null : utf8.encode(text));

  void _say(String text) {
    setState(() => _done = text);
    _doneTimer?.cancel();
    _doneTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _done = '');
    });
  }

  Future<void> _copy(String text) async {
    if (_format != ExportFormat.png) {
      await Clipboard.setData(ClipboardData(text: text));
      _say('已复制');
      return;
    }
    final image = _image;
    if (image == null) return;
    try {
      final result = await copyPng(Future.value(image.png), _name);
      _say(exportCopyPngMessage(result: result));
    } on Object {
      _say(exportCopyPngMessage(result: null));
    }
  }

  String get _name => _ready == null ? '' : exportName(_ready!.meta, _format.name);

  Future<void> _save(String text) async {
    final bytes = _bytes(text);
    if (bytes == null) return;
    try {
      await FilePicker.saveFile(fileName: _name, bytes: bytes, mimeType: _types[_format]!);
    } on Object catch (failure) {
      _say('$failure');
    }
  }

  Future<void> _share(String text, Rect origin) async {
    final bytes = _bytes(text);
    if (bytes == null) return;
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile.fromData(bytes, name: _name, mimeType: _types[_format])],
          fileNameOverrides: [_name],
          title: _ready?.meta.title,
          sharePositionOrigin: origin,
        ),
      );
    } on Object {
      // 取消分享不算錯。
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final ready = _ready;
    final png = _format == ExportFormat.png;
    final text = _text;
    final image = _image;
    final busy = ready == null || (png && (image == null || _drawing));
    final turns = ready?.turns.where((turn) => turn.prompt != null).length ?? 0;
    final failed = _loadError != null || (png && _imageError != null);
    final info = ready == null
        ? (_loadError ?? '正在读取整个对话…')
        : png
        ? (_drawing
              ? '正在生成图片…'
              : _imageError ??
                    (image == null
                        ? ''
                        : image.kept < image.total
                        ? '对话较长，图片只包含最后 ${image.kept} 轮（共 ${image.total} 轮）'
                        : '共 $turns 轮 · ${_kb(image.png.length)} · 只有提问与回复'))
        : '共 $turns 轮 · ${_kb(utf8.encode(text).length)}';
    final spinning = (ready == null && _loadError == null) || (png && _drawing);
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            Segmented<ExportFormat>(
              label: '格式',
              items: [for (final item in _formats) SegmentItem(value: item.id, title: item.label, note: item.hint)],
              value: _format,
              onSelect: (format) {
                setState(() => _format = format);
                if (format == ExportFormat.png) unawaited(_draw());
              },
            ),
            if (!png)
              SwitchRow(
                title: '包含工作过程',
                note: '运行的命令、编辑的文件与思考（折叠起来）',
                value: _steps,
                onChanged: (value) => setState(() => _steps = value),
              ),
            if (png && image != null && !_drawing) _Preview(image: image),
            // 一行狀態（`.export-info`）：讀取、畫圖時轉圈；讀不到時紅字與「重试」。
            Semantics(
              liveRegion: true,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: 20 * k),
                child: Row(
                  spacing: 6 * k,
                  children: [
                    if (spinning) Spinner(size: 14 * k, color: failed ? c.destructive : c.mutedFg),
                    Expanded(
                      child: Text(
                        info,
                        style: TapText.sans(11.6071, height: 17.4107, color: failed ? c.destructive : c.mutedFg),
                      ),
                    ),
                    if (_loadError != null)
                      TapTextButton(
                        label: '重试',
                        icon: TapIcon.rotateCw,
                        iconSize: 13 * k,
                        gap: 4 * k,
                        size: 11.6071,
                        height: 24 * k,
                        onPressed: () => unawaited(_read()),
                      ),
                  ],
                ),
              ),
            ),
            // 按鈕（`.export-actions`）：靠右、間隔 8，放不下時換行；網頁版沒有「分享…」，改由「下载」為主操作。
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  label: png ? '复制图片' : '复制',
                  icon: _done == '已复制' ? TapIcon.check : TapIcon.copy,
                  iconSize: 15 * k,
                  iconStroke: _done == '已复制' ? 2 : 1.75,
                  onPressed: busy ? null : () => unawaited(_copy(text)),
                ),
                TapButton(
                  label: '下载',
                  icon: TapIcon.download,
                  iconSize: 15 * k,
                  primary: kIsWeb,
                  onPressed: busy ? null : () => unawaited(_save(text)),
                ),
                if (!kIsWeb)
                  Builder(
                    builder: (context) => TapButton(
                      label: '分享…',
                      icon: TapIcon.share,
                      iconSize: 15 * k,
                      primary: true,
                      onPressed: busy
                          ? null
                          : () {
                              final box = context.findRenderObject() as RenderBox?;
                              final origin = box == null ? Rect.zero : box.localToGlobal(Offset.zero) & box.size;
                              unawaited(_share(text, origin));
                            },
                    ),
                  ),
              ],
            ),
            if (_done.isNotEmpty && _done != '已复制')
              Text(_done, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
          ],
        ),
      ],
    );
  }
}

/// 畫好的圖先看一眼（`.export-preview`）：最高到畫面的 46%（至多 420），可以捲；1 的框、圓角 12、--muted 的底。
class _Preview extends StatelessWidget {
  const _Preview({required this.image});

  final RenderedImage image;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final most = MediaQuery.sizeOf(context).height * 0.46;
    return Semantics(
      image: true,
      label: '导出的图片预览',
      child: Container(
        constraints: BoxConstraints(maxHeight: most < 420 * k ? most : 420 * k),
        decoration: BoxDecoration(
          color: c.muted,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          child: RawImage(image: image.image, fit: BoxFit.fitWidth),
        ),
      ),
    );
  }
}
