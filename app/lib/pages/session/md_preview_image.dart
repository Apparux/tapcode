// 檔案預覽 Markdown 裡的圖片元件：
// - 支援本機路徑（經 POST /sessions/{id}/preview + space.transport）、http(s) 與 data:image/（含 SVG）。
// - 沿用 chat_images.dart 的共用快取（鍵含伺服器、會話與完整路徑；重新整理或檔案變更時清除重讀）。
// - 捲到附近才載入，同時最多載入 4 張，離開頁面或切換檔案立即取消排隊中的請求。
// - 依原本大小顯示（最寬不超過欄寬或 HTML width），載入中先佔位並在需要時修正捲動偏移避免跳動。
// - 點擊以全螢幕檢視器放大；若外層包著連結則照連結跳轉。讀不到時顯示說明文字、檔名與原因。
import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart' show SvgPicture;
import 'package:http/http.dart' as http;

import '../../api/models.dart' show Json;
import '../../logic/files.dart' show relayPath;
import '../../logic/md_preview.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/image_viewer.dart' show Checkerboard, showImageViewer;
import '../../ui/key_focus.dart' show FocusTap;
import '../../ui/markdown.dart' show MarkdownStandaloneImage;
import 'chat_images.dart'
    show
        CachedImageData,
        evictCachedImagesByPrefix,
        isCachedImageStale,
        loadCachedImage,
        markCachedImagesStaleByPrefix,
        peekCachedImage,
        refreshCachedImage;

bool _sameImageBytes(Uint8List a, Uint8List b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 預覽頁的圖片並行排程器：同時最多讀 [maxConcurrent] 張（預設 4），離開頁面時取消尚未開始的請求。
/// 任一張圖片結束載入並改變版面高度後，通知尚未觸發的圖片重新檢查是否已進入可視區附近。
/// 也負責合併背景重讀請求（連續變動至少間隔 [revalidateInterval]，預設 2 秒），不重建整棵 Markdown 樹。
class MdPreviewImagePool {
  MdPreviewImagePool({this.maxConcurrent = 4, this.revalidateInterval = const Duration(seconds: 2)});

  final int maxConcurrent;
  final Duration revalidateInterval;
  final _queue = Queue<_ImageJob>();
  final _settledListeners = <VoidCallback>{};
  final _revalidateListeners = <VoidCallback>{};
  var _running = 0;
  var _disposed = false;
  var _pendingRevalidate = false;
  Timer? _cooldownTimer;

  bool get disposed => _disposed;

  void addSettledListener(VoidCallback listener) {
    if (!_disposed) _settledListeners.add(listener);
  }

  void removeSettledListener(VoidCallback listener) {
    _settledListeners.remove(listener);
  }

  void addRevalidateListener(VoidCallback listener) {
    if (!_disposed) _revalidateListeners.add(listener);
  }

  void removeRevalidateListener(VoidCallback listener) {
    _revalidateListeners.remove(listener);
  }

  void notifySettled() {
    if (_disposed || _settledListeners.isEmpty) return;
    for (final listener in List<VoidCallback>.of(_settledListeners)) {
      listener();
    }
  }

  /// 通知本機圖片在背景重讀；非 [immediate] 的連續觸發會合併並至少間隔 [revalidateInterval]。
  void requestRevalidate({bool immediate = false}) {
    if (_disposed) return;
    if (immediate) {
      _pendingRevalidate = false;
      _startCooldown();
      _fireRevalidate();
      return;
    }
    if (_cooldownTimer != null) {
      _pendingRevalidate = true;
      return;
    }
    _startCooldown();
    _fireRevalidate();
  }

  void _startCooldown() {
    _cooldownTimer?.cancel();
    _cooldownTimer = Timer(revalidateInterval, () {
      _cooldownTimer = null;
      if (_disposed) return;
      if (_pendingRevalidate) {
        _pendingRevalidate = false;
        _startCooldown();
        _fireRevalidate();
      }
    });
  }

  void _fireRevalidate() {
    if (_disposed || _revalidateListeners.isEmpty) return;
    for (final listener in List<VoidCallback>.of(_revalidateListeners)) {
      listener();
    }
  }

  /// 排入一個載入任務；傳回取消函式（若任務尚在排隊中可立刻取消）。
  VoidCallback schedule(Future<void> Function() task) {
    if (_disposed) return () {};
    final job = _ImageJob(task);
    _queue.addLast(job);
    _pump();
    return () {
      job.cancelled = true;
      _queue.remove(job);
    };
  }

  void _pump() {
    while (!_disposed && _running < maxConcurrent && _queue.isNotEmpty) {
      final job = _queue.removeFirst();
      if (job.cancelled) continue;
      _running++;
      unawaited(
        job.task().whenComplete(() {
          _running--;
          _pump();
        }),
      );
    }
  }

  void dispose() {
    _disposed = true;
    _cooldownTimer?.cancel();
    _cooldownTimer = null;
    _pendingRevalidate = false;
    _settledListeners.clear();
    _revalidateListeners.clear();
    for (final job in _queue) {
      job.cancelled = true;
    }
    _queue.clear();
  }
}

class _ImageJob {
  _ImageJob(this.task);

  final Future<void> Function() task;
  var cancelled = false;
}

/// 清除某個伺服器與會話底下所有 Markdown 預覽圖片快取。
void evictMdPreviewImages(ServerSpace space, String session) {
  evictCachedImagesByPrefix('md-preview|${space.server.id}|$session|');
}

/// 標記某個伺服器與會話底下的本機 Markdown 預覽圖片待背景重讀（保留原圖不退回佔位）。
void markMdPreviewImagesStale(ServerSpace space, String session) {
  markCachedImagesStaleByPrefix('md-preview|${space.server.id}|$session|');
}

/// 檔案預覽 Markdown 中的單張圖片。
class MdPreviewImage extends StatefulWidget {
  const MdPreviewImage({
    super.key,
    required this.space,
    required this.session,
    required this.baseFilePath,
    required this.pool,
    required this.src,
    required this.alt,
    this.darkSrc,
    this.lightSrc,
    this.widthPx,
    this.widthFraction,
    this.inLink = false,
    this.onLinkTap,
  });

  final ServerSpace space;
  final String session;
  final String? baseFilePath;
  final MdPreviewImagePool pool;
  final String src;
  final String? darkSrc;
  final String? lightSrc;
  final String alt;
  final double? widthPx;
  final double? widthFraction;
  final bool inLink;
  final VoidCallback? onLinkTap;

  @override
  State<MdPreviewImage> createState() => _MdPreviewImageState();
}

class _MdPreviewImageState extends State<MdPreviewImage> {
  static const _placeholderHeight = 136.0;
  static const _viewportMargin = 400.0;

  ScrollPosition? _scrollPos;
  MdPreviewImagePool? _listenedPool;
  VoidCallback? _cancelJob;
  String? _activeKey;
  CachedImageData? _data;
  String? _errorReason;
  var _loading = false;
  var _triggered = false;
  var _needsRevalidate = false;
  var _revalidating = false;
  var _visibilityQueued = false;
  var _decodeFailed = false;
  double? _lastHeight;

  void _attachPool(MdPreviewImagePool pool) {
    if (identical(_listenedPool, pool)) return;
    _listenedPool?.removeSettledListener(_scheduleVisibilityCheck);
    _listenedPool?.removeRevalidateListener(_onRevalidateRequested);
    _listenedPool = pool;
    pool.addSettledListener(_scheduleVisibilityCheck);
    pool.addRevalidateListener(_onRevalidateRequested);
  }

  void _onRevalidateRequested() {
    if (!mounted) return;
    final resolved = _resolve(_effectiveSrc(context));
    // 只在背景重讀本機路徑的圖片；網路與 data: 圖片不重讀。
    if (resolved.kind != MarkdownImageKind.localPath) return;
    // 尚未完成初次載入者不另排重讀，交由既有初次載入讀取最新內容。
    if (_data == null && _errorReason == null) return;
    _needsRevalidate = true;
    _checkVisibility();
  }

  void _scheduleVisibilityCheck() {
    if (!mounted || _visibilityQueued) return;
    final wantsInitial = !_triggered && _data == null && _errorReason == null;
    final wantsRevalidate = _needsRevalidate && !_revalidating;
    if (!wantsInitial && !wantsRevalidate) return;
    _visibilityQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityQueued = false;
      if (mounted) _checkVisibility();
    });
  }

  @override
  void initState() {
    super.initState();
    _attachPool(widget.pool);
  }

  String _effectiveSrc(BuildContext context) {
    final dark = TapTheme.of(context).dark;
    if (dark && widget.darkSrc != null && widget.darkSrc!.isNotEmpty) return widget.darkSrc!;
    if (!dark && widget.lightSrc != null && widget.lightSrc!.isNotEmpty) return widget.lightSrc!;
    return widget.src;
  }

  ResolvedMarkdownImage _resolve(String rawSrc) => resolveMarkdownImage(rawSrc, baseFilePath: widget.baseFilePath);

  String _cacheKey(ResolvedMarkdownImage resolved) => switch (resolved.kind) {
    MarkdownImageKind.localPath =>
      'md-preview|${widget.space.server.id}|${widget.session}|${resolved.candidates.join('|')}',
    MarkdownImageKind.remoteUrl || MarkdownImageKind.dataUri => 'md-preview|remote|${resolved.url}',
    MarkdownImageKind.invalid => 'md-preview|invalid|${widget.src}',
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPos = Scrollable.maybeOf(context)?.position;
    if (nextPos != _scrollPos) {
      _scrollPos?.removeListener(_checkVisibility);
      _scrollPos = nextPos;
      _scrollPos?.addListener(_checkVisibility);
    }
    _syncSource();
  }

  @override
  void didUpdateWidget(MdPreviewImage old) {
    super.didUpdateWidget(old);
    if (!identical(old.pool, widget.pool)) {
      _attachPool(widget.pool);
    }
    if (old.src != widget.src ||
        old.darkSrc != widget.darkSrc ||
        old.lightSrc != widget.lightSrc ||
        old.baseFilePath != widget.baseFilePath ||
        old.session != widget.session ||
        old.pool != widget.pool) {
      _syncSource();
    }
  }

  @override
  void dispose() {
    _listenedPool?.removeSettledListener(_scheduleVisibilityCheck);
    _listenedPool?.removeRevalidateListener(_onRevalidateRequested);
    _listenedPool = null;
    _scrollPos?.removeListener(_checkVisibility);
    _cancelJob?.call();
    _cancelJob = null;
    super.dispose();
  }

  void _syncSource() {
    final resolved = _resolve(_effectiveSrc(context));
    final rawKey = _cacheKey(resolved);
    if (_activeKey == rawKey) return;
    _cancelJob?.call();
    _cancelJob = null;
    _activeKey = rawKey;
    _decodeFailed = false;
    _errorReason = null;
    _triggered = false;
    _needsRevalidate = false;
    _revalidating = false;

    if (resolved.kind == MarkdownImageKind.invalid) {
      _data = null;
      _loading = false;
      _errorReason = '格式不支持';
      return;
    }

    final cached = peekCachedImage(rawKey);
    if (cached != null) {
      _data = cached;
      _loading = false;
      _triggered = true;
      // 若快取已被標記為過期且屬本機圖片，保留原圖不退回佔位，於視窗附近在背景重讀。
      if (resolved.kind == MarkdownImageKind.localPath && isCachedImageStale(rawKey)) {
        _needsRevalidate = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _activeKey == rawKey) _checkVisibility();
        });
      }
      return;
    }

    _data = null;
    _loading = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _activeKey == rawKey) _checkVisibility();
    });
  }

  void _checkVisibility() {
    if (!mounted) return;
    if (_needsRevalidate && !_revalidating) {
      if (_isNearViewport()) {
        _startRevalidate();
      }
      return;
    }
    if (_triggered || _data != null || _errorReason != null) return;
    if (_isNearViewport()) {
      _startLoad();
    }
  }

  bool _isNearViewport() {
    final pos = _scrollPos;
    if (pos == null) return true;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return false;
    final scrollableBox = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (scrollableBox is! RenderBox || !scrollableBox.hasSize) return true;
    final topLeft = box.localToGlobal(Offset.zero, ancestor: scrollableBox);
    final top = topLeft.dy;
    final bottom = top + box.size.height;
    final viewportHeight = scrollableBox.size.height;
    return bottom >= -_viewportMargin && top <= viewportHeight + _viewportMargin;
  }

  void _startLoad() {
    final key = _activeKey;
    if (key == null || _triggered) return;
    _triggered = true;
    final rawSrc = _effectiveSrc(context);
    final resolved = _resolve(rawSrc);
    final cacheKey = _cacheKey(resolved);

    _cancelJob = widget.pool.schedule(() async {
      if (!mounted || _activeKey != key || widget.pool.disposed) return;
      try {
        final data = await loadCachedImage(cacheKey, () => _fetchBytes(resolved));
        if (!mounted || _activeKey != key || widget.pool.disposed) return;
        _compensateScrollIfAboveViewport(data);
        setState(() {
          _data = data;
          _loading = false;
          _errorReason = null;
        });
        widget.pool.notifySettled();
      } catch (error) {
        if (!mounted || _activeKey != key || widget.pool.disposed) return;
        setState(() {
          _data = null;
          _loading = false;
          _errorReason = classifyPreviewImageError(error);
        });
        widget.pool.notifySettled();
      }
    });
  }

  /// 在背景重讀本機圖片：不清空既有圖片與高度，內容相同不更新，讀取失敗保留舊圖。
  void _startRevalidate() {
    final key = _activeKey;
    if (key == null || _revalidating) return;
    final resolved = _resolve(_effectiveSrc(context));
    if (resolved.kind != MarkdownImageKind.localPath) {
      _needsRevalidate = false;
      return;
    }
    _needsRevalidate = false;
    _revalidating = true;
    final cacheKey = _cacheKey(resolved);

    _cancelJob = widget.pool.schedule(() async {
      if (!mounted || _activeKey != key || widget.pool.disposed) return;
      try {
        final fresh = await refreshCachedImage(cacheKey, () => _fetchBytes(resolved));
        if (!mounted || _activeKey != key || widget.pool.disposed) return;
        _revalidating = false;
        final prev = _data;
        final unchanged =
            prev != null &&
            !_decodeFailed &&
            prev.vector == fresh.vector &&
            prev.width == fresh.width &&
            prev.height == fresh.height &&
            _sameImageBytes(prev.bytes, fresh.bytes);
        if (!unchanged) {
          _compensateScrollIfAboveViewport(fresh);
          setState(() {
            _data = fresh;
            _decodeFailed = false;
            _loading = false;
            _errorReason = null;
          });
          widget.pool.notifySettled();
        }
      } catch (error) {
        if (!mounted || _activeKey != key || widget.pool.disposed) return;
        _revalidating = false;
        // 已有舊圖時（例如檔案正在寫入暫時讀不到）保留舊圖不覆蓋為錯誤或佔位。
        if (_data == null) {
          final reason = classifyPreviewImageError(error);
          if (_errorReason != reason) {
            setState(() => _errorReason = reason);
          }
        }
      } finally {
        if (mounted && _activeKey == key && _needsRevalidate && !_revalidating) {
          _scheduleVisibilityCheck();
        }
      }
    });
  }

  /// 圖片若已在可視區上方捲過才完成載入，照高度差補償捲動位置，避免使用者眼前內容跳動。
  void _compensateScrollIfAboveViewport(CachedImageData data) {
    final pos = _scrollPos;
    final prevH = _lastHeight;
    if (pos == null || prevH == null || !pos.hasPixels || !pos.hasContentDimensions) return;
    final box = context.findRenderObject();
    final scrollableBox = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || scrollableBox is! RenderBox || !scrollableBox.hasSize) return;
    final bottomY = box.localToGlobal(Offset(0, box.size.height), ancestor: scrollableBox).dy;
    if (bottomY > 0) return;
    final nextSize = _displaySize(data, box.size.width, cssPx(context));
    final delta = nextSize.height - prevH;
    if (delta.abs() > 1) {
      pos.correctBy(delta);
    }
  }

  Future<Uint8List> _fetchBytes(ResolvedMarkdownImage resolved) async {
    switch (resolved.kind) {
      case MarkdownImageKind.dataUri:
        final data = Uri.parse(resolved.url!).data;
        if (data == null) throw const PreviewImageFailure('格式不支持');
        return data.contentAsBytes();
      case MarkdownImageKind.remoteUrl:
        final uri = Uri.parse(resolved.url!);
        final response = await http.get(uri);
        if (response.statusCode == 404) throw const PreviewImageFailure('找不到文件');
        if (response.statusCode == 413) throw const PreviewImageFailure('文件太大');
        if (response.statusCode >= 300) {
          throw http.ClientException('HTTP ${response.statusCode}', uri);
        }
        return response.bodyBytes;
      case MarkdownImageKind.localPath:
        return _fetchLocalImage(resolved.candidates);
      case MarkdownImageKind.invalid:
        throw const PreviewImageFailure('格式不支持');
    }
  }

  Future<Uint8List> _fetchLocalImage(List<String> candidates) async {
    if (widget.session.isEmpty) throw const PreviewImageFailure('找不到文件');
    Object? lastError;
    Json? link;
    for (final candidate in candidates) {
      try {
        link = await widget.space.api.post<Json>('/sessions/${Uri.encodeComponent(widget.session)}/preview', {
          'path': candidate,
        });
        break;
      } catch (error) {
        lastError = error;
        if (!isPreviewNotFoundError(error)) rethrow;
      }
    }
    if (link == null) throw lastError ?? const PreviewImageFailure('找不到文件');
    final kind = link['kind'] as String?;
    final mime = (link['mime'] as String? ?? '').toLowerCase();
    if (kind != 'image' && !mime.contains('svg') && !mime.startsWith('image/')) {
      throw const PreviewImageFailure('格式不支持');
    }
    final url = Uri.parse(widget.space.server.connectAddress)
        .resolve(relayPath(link['url'] as String? ?? '', widget.space.relay));
    final client = widget.space.transport.client();
    try {
      final response = await client.get(url);
      if (response.statusCode == 404) throw const PreviewImageFailure('找不到文件');
      if (response.statusCode == 413) throw const PreviewImageFailure('文件太大');
      if (response.statusCode >= 300) throw http.ClientException('HTTP ${response.statusCode}', url);
      return response.bodyBytes;
    } finally {
      client.close();
    }
  }

  Size _displaySize(CachedImageData data, double columnWidth, double k) {
    final safeCol = columnWidth.isFinite && columnWidth > 0 ? columnWidth : 320.0;
    var maxW = safeCol;
    if (widget.widthPx != null) {
      maxW = math.min(maxW, widget.widthPx! * k);
    } else if (widget.widthFraction != null) {
      maxW = math.min(maxW, safeCol * widget.widthFraction!);
    }
    final natW = data.width > 0 ? data.width * k : maxW;
    final natH = data.height > 0 ? data.height * k : _placeholderHeight * k;
    final displayW = widget.widthPx != null || widget.widthFraction != null ? maxW : math.min(natW, maxW);
    final displayH = natW > 0 ? (natH * (displayW / natW)).clamp(16.0, 2400.0) : _placeholderHeight * k;
    return Size(displayW, displayH);
  }

  String _failureLabel(ResolvedMarkdownImage resolved) {
    final alt = widget.alt.trim();
    final name = resolved.displayName.trim();
    if (alt.isNotEmpty && name.isNotEmpty && alt != name) return '$alt · $name';
    if (alt.isNotEmpty) return alt;
    if (name.isNotEmpty) return name;
    return widget.src;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final standalone = MarkdownStandaloneImage.standaloneOf(context);
    final rawSrc = _effectiveSrc(context);
    final resolved = _resolve(rawSrc);

    if (_errorReason != null || _decodeFailed) {
      final reason = _decodeFailed ? '格式不支持' : _errorReason!;
      final label = _failureLabel(resolved);
      final chip = Container(
        margin: standalone ? EdgeInsets.zero : EdgeInsets.fromLTRB(0, 4 * k, 6 * k, 4 * k),
        padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
        decoration: BoxDecoration(
          color: c.muted,
          border: Border.all(color: c.border, width: 1 * k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            TapIconView(TapIcon.imageOff, size: 14 * k, color: c.mutedFg),
            SizedBox(width: 6 * k),
            Flexible(
              child: Text('$label（$reason）', style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
            ),
          ],
        ),
      );
      if (widget.inLink && widget.onLinkTap != null) {
        return Semantics(
          link: true,
          label: '$label（$reason）',
          onTap: widget.onLinkTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(onTap: widget.onLinkTap, child: chip),
          ),
        );
      }
      return chip;
    }

    final data = _data;
    return LayoutBuilder(
      builder: (context, constraints) {
        final colW = constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width - 40;
        if (data == null) {
          final boxW = widget.widthPx != null
              ? math.min(colW, widget.widthPx! * k)
              : widget.widthFraction != null
              ? colW * widget.widthFraction!
              : math.min(colW, 280.0 * k);
          final boxH = _placeholderHeight * k;
          _lastHeight = boxH;
          final label = _failureLabel(resolved);
          return Container(
            width: boxW,
            height: boxH,
            margin: EdgeInsets.fromLTRB(0, 4 * k, 6 * k, 4 * k),
            padding: EdgeInsets.symmetric(horizontal: 10 * k),
            decoration: BoxDecoration(
              color: c.muted,
              border: Border.all(color: c.border, width: 1 * k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * k,
                children: [
                  if (_loading) Spinner(size: 13 * k, color: c.mutedFg),
                  Flexible(
                    child: Text(
                      label.isEmpty ? '正在加载图片…' : label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.1429, height: 16, color: c.mutedFg),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final size = _displaySize(data, colW, k);
        _lastHeight = size.height;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final cacheWidth = (size.width * dpr * 1.5).round().clamp(128, 2560);
        final label = widget.alt.isNotEmpty ? widget.alt : resolved.displayName;

        void onTap() {
          if (widget.inLink && widget.onLinkTap != null) {
            widget.onLinkTap!();
            return;
          }
          showImageViewer(context, load: () async => data.bytes, label: label.isEmpty ? '图片' : label, vector: false);
        }

        void onDecodeFailed() {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_decodeFailed) setState(() => _decodeFailed = true);
          });
        }

        final media = data.vector
            ? CustomPaint(
                painter: Checkerboard(cell: 12 * k, base: c.surface, ink: c.muted),
                child: SvgPicture.memory(
                  data.bytes,
                  width: size.width,
                  height: size.height,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) {
                    onDecodeFailed();
                    return const SizedBox.shrink();
                  },
                ),
              )
            : Image.memory(
                data.bytes,
                width: size.width,
                height: size.height,
                fit: BoxFit.contain,
                cacheWidth: cacheWidth,
                filterQuality: FilterQuality.medium,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) {
                  onDecodeFailed();
                  return const SizedBox.shrink();
                },
              );

        return Padding(
          padding: standalone ? EdgeInsets.zero : EdgeInsets.fromLTRB(0, 4 * k, 6 * k, 4 * k),
          child: FocusTap(
            onTap: onTap,
            unit: k,
            child: Semantics(
              button: !widget.inLink,
              link: widget.inLink,
              label: widget.inLink ? (label.isEmpty ? '打开链接' : label) : (label.isEmpty ? '查看图片' : '查看图片：$label'),
              onTap: onTap,
              excludeSemantics: true,
              child: MouseRegion(
                cursor: widget.inLink ? SystemMouseCursors.click : SystemMouseCursors.zoomIn,
                child: GestureDetector(
                  onTap: onTap,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    child: SizedBox(width: size.width, height: size.height, child: media),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
