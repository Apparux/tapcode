// 載入繁體轉換引擎（engine.dart）與插件的設定。對應 plugins/default/lang-convert/src/zhtw/load.ts 與 settings.ts 用得到的部分：
// - 字典與規則在 assets/zhtw/zhtw.json（約 1.1 MB，壓縮後約 460 KB），第一次需要時才讀、分段建好（打字、捲動不會被
//   卡住），之後重複使用同一個引擎；建好先自己試轉一次，轉不動就當成載入失敗，輸入卡說原因、可以重試。
// - 設定照伺服器上的（GET /plugins/lang-convert/settings，網頁端存的原字：寫法、同步預覽、發送前自動轉換的預設、個人
//   詞庫、轉換方向）；插件在「插件」裡停用了就不出現（GET /plugins）。設定頁在 settings_page.dart；伺服器上的設定變了
//   （事件連線的 `plugins`）就重讀。
// 只有簡體轉臺灣用語這一個方向：設定成別的方向時輸入卡不出現它（其他方向的 OpenCC 引擎還沒有 Dart 版）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../api/api.dart';
import '../../state/plugins.dart';
import 'engine.dart';
import 'punctuation.dart';
import 'settings.dart' show resolvePreviewSetting;
import 'text.dart';

enum ZhTwState { idle, loading, ready, failed }

ZhTwData _parse(String text) => ZhTwData.fromJson((jsonDecode(text) as Map).cast<String, dynamic>());

/// 引擎（整個 App 一份）：載入到哪裡了、建好的引擎、失敗的原因。
class ZhTwLoader extends ChangeNotifier {
  ZhTwLoader({Future<String> Function()? read})
    : _usesAssetBundle = read == null,
      _read = read ?? (() => rootBundle.loadString(asset));

  static const asset = 'assets/zhtw/zhtw.json';

  /// App 用的那一份。
  static final shared = ZhTwLoader();

  final bool _usesAssetBundle;
  final Future<String> Function() _read;
  var state = ZhTwState.idle;
  ZhTwEngine? engine;
  String? error;
  Future<ZhTwEngine>? _loading;

  /// 目前進行中的載入工作（供 `folding.dart` 共用同一趟解析，避免雙開 `compute` isolate）。
  Future<ZhTwEngine>? get inFlight => _loading;

  /// 載入（只載一次；失敗了下次再試）。
  Future<ZhTwEngine> load() => _loading ??= _load();

  Future<ZhTwEngine> _load() async {
    state = ZhTwState.loading;
    error = null;
    notifyListeners();
    try {
      final text = await _read();
      if (_usesAssetBundle) rootBundle.evict(asset);
      // 原生在另一個 isolate 解開 JSON（網頁版照樣在這裡）；建引擎分段做，不卡住畫面。
      final data = await compute(_parse, text);
      final built = await buildZhTwEngine(data);
      final out = built.convert('这个问题是什么');
      if (out != '這個問題是什麼') throw StateError('转换自检没通过（这个问题是什么 → $out）');
      engine = built;
      state = ZhTwState.ready;
      notifyListeners();
      return built;
    } catch (failure) {
      _loading = null;
      final message = '$failure';
      error = message.length > 160 ? message.substring(0, 160) : message;
      state = ZhTwState.failed;
      notifyListeners();
      rethrow;
    }
  }
}

/// 插件的設定（網頁端 settings.ts，存在伺服器上的是 localStorage 的原字）。
class ZhTwSettings {
  const ZhTwSettings({
    this.enabled = true,
    this.taiwan = true,
    this.style = ZhTwStyle.everyday,
    this.preview = false,
    this.convertOnSend = const {},
    this.personal = const {},
  });

  /// 解開 `{settings: {pair, style, preview, convertOnSend, personal…}}` 裡的 settings：
  /// 同步預覽只認明確存過的值（見 settings.dart 的 resolvePreviewSetting），從未存過一律關閉。
  factory ZhTwSettings.fromJson(Object? json, {bool enabled = true}) {
    final settings = json is Map ? json : const {};
    Object? decode(String key) {
      final raw = settings[key];
      if (raw is! String || raw.isEmpty) return null;
      try {
        return jsonDecode(raw);
      } catch (_) {
        return null;
      }
    }

    final pair = decode('pair');
    final sends = decode('convertOnSend');
    final personal = decode('personal');
    return ZhTwSettings(
      enabled: enabled,
      taiwan: pair is! Map || (pair['from'] == 'cn' && pair['to'] == 'tw'),
      style: settings['style'] == 'formal' ? ZhTwStyle.formal : ZhTwStyle.everyday,
      preview: resolvePreviewSetting(json is Map ? json : null),
      convertOnSend: {
        if (sends is Map)
          for (final agent in const ['claude', 'codex']) agent: sends[agent] == true,
      },
      personal: {
        if (personal is List)
          for (final pair in personal)
            if (pair is List && pair.length == 2 && pair[0] is String && pair[1] is String)
              pair[0] as String: pair[1] as String,
      },
    );
  }

  /// 插件啟用著（「插件」裡沒停用）。
  final bool enabled;

  /// 轉換方向是簡體轉臺灣用語（App 只有這個方向）。
  final bool taiwan;
  final ZhTwStyle style;

  /// 同步預覽（預設關閉，只保留明確存過的選擇）。
  final bool preview;

  /// 「发送前自动转为繁体」的預設：各 CLI 一個（預設都關）。
  final Map<String, bool> convertOnSend;

  /// 個人詞庫：簡體原文 → 寫法。
  final Map<String, String> personal;

  /// 輸入卡上出現這個插件。
  bool get active => enabled && taiwan;

  /// 在輸入卡上改了（同步預覽、寫法、個人詞庫）：存上伺服器之前先照新的畫。
  ZhTwSettings copyWith({ZhTwStyle? style, bool? preview, Map<String, String>? personal}) => ZhTwSettings(
    enabled: enabled,
    taiwan: taiwan,
    style: style ?? this.style,
    preview: preview ?? this.preview,
    convertOnSend: convertOnSend,
    personal: personal ?? this.personal,
  );
}

/// 各台的設定（同一台的輸入卡共用一份；暫時性讀取失敗時沿用上次已知狀態或保守關閉），記著讀的時候是插件清單的第幾版：
/// 伺服器上的插件或插件設定變了（[PluginStore.revision]，其他裝置改的、在設定裡保存的），下次要時重讀。
final _settings = Expando<(int, Future<ZhTwSettings>)>();
final _lastKnown = Expando<ZhTwSettings>();
final _transientSettings = Expando<ZhTwSettings>();
final _needsListRetry = Expando<bool>();
final _listRetries = Expando<_ListRetry>();

/// 插件清單讀取暫時性失敗時的指數退避重試：同一台伺服器（同一個 [Api]）上的輸入卡與小輸入框共用同一個計時器，
/// 間隔依 2、4、8、16、32、60 秒逐步拉長（上限 60 秒），避免伺服器長時間連不上時各欄位重複密集發送請求。
/// 一旦成功讀到清單、收到 [PluginStore.remoteChanged] 重連通知，或該 [Api] 上所有輸入卡皆已釋放，即取消計時器並停止。
const _retryBaseSeconds = 2;
const _retryMaxSeconds = 60;

Duration zhTwListRetryDelay(int attempt) {
  if (attempt <= 0) return const Duration(seconds: _retryBaseSeconds);
  var seconds = _retryBaseSeconds;
  for (var i = 0; i < attempt && seconds < _retryMaxSeconds; i++) {
    seconds *= 2;
  }
  return Duration(seconds: seconds > _retryMaxSeconds ? _retryMaxSeconds : seconds);
}

class _ListRetry {
  final listeners = <VoidCallback>{};
  Timer? timer;
  var attempts = 0;

  void watch(Api api, VoidCallback listener) {
    listeners.add(listener);
    if (timer != null || _needsListRetry[api] != true) return;
    final delay = zhTwListRetryDelay(attempts);
    attempts++;
    timer = Timer(delay, () {
      timer = null;
      if (listeners.isEmpty || _needsListRetry[api] != true) return;
      for (final callback in [...listeners]) {
        callback();
      }
    });
  }

  void reset() {
    timer?.cancel();
    timer = null;
    attempts = 0;
  }

  void unwatch(VoidCallback listener) {
    listeners.remove(listener);
    if (listeners.isEmpty) reset();
  }
}

/// 上次讀取插件清單遇到暫時性錯誤、尚待重試。
bool zhTwNeedsListRetry(Api api) => _needsListRetry[api] == true;

/// 登記在該 [api] 的共用退避計時器上等待下次清單重試。
void zhTwWatchListRetry(Api api, VoidCallback onRetry) => (_listRetries[api] ??= _ListRetry()).watch(api, onRetry);

/// 輸入卡釋放時解除登記；當該 [api] 已無掛載中的輸入卡時立即取消計時器。
void zhTwUnwatchListRetry(Api api, VoidCallback onRetry) => _listRetries[api]?.unwatch(onRetry);

/// 伺服器連線恢復或修訂號變更時重置退避計時器，以便立即重讀。
void zhTwResetListRetry(Api api) => _listRetries[api]?.reset();

Future<ZhTwSettings> zhTwSettingsOf(Api api, {bool force = false}) {
  final revision = pluginStoreOf(api).revision;
  final cached = _settings[api];
  if (cached != null && cached.$1 == revision) return cached.$2;
  // 退避計時器倒數期間新掛載的小輸入框直接沿用暫時設定並加入共用計時器，不額外打斷退避節奏重複發送請求。
  if (!force && _needsListRetry[api] == true && _listRetries[api]?.timer != null) {
    return Future.value(_transientSettings[api] ?? _lastKnown[api] ?? const ZhTwSettings(enabled: false));
  }
  var cacheable = true;
  final next = _readSettings(api, onTransientError: () => cacheable = false);
  _settings[api] = (revision, next);
  next.whenComplete(() {
    if (!cacheable && identical(_settings[api]?.$2, next)) {
      _settings[api] = null;
    }
  });
  return next;
}

Future<ZhTwSettings> _readSettings(Api api, {required VoidCallback onTransientError}) async {
  var enabled = true;
  var listFailedTransiently = false;
  try {
    final list = await api.get<Map<String, dynamic>>('/plugins');
    _needsListRetry[api] = false;
    _transientSettings[api] = null;
    _listRetries[api]?.reset();
    for (final plugin in list['plugins'] as List? ?? const []) {
      if (plugin is Map && (plugin['manifest'] as Map?)?['id'] == 'lang-convert') {
        enabled = plugin['installed'] != false && plugin['enabled'] != false;
      }
    }
  } catch (error) {
    final knownList = pluginStoreOf(api).list;
    if (knownList != null) {
      _needsListRetry[api] = false;
      _transientSettings[api] = null;
      _listRetries[api]?.reset();
      final entry = knownList.byId('lang-convert');
      enabled = entry != null && entry.installed && entry.enabled;
    } else if (error is ApiError && error.status == 404) {
      // 尚無 `/plugins` 接口的舊版後端：預設插件維持啟用；同步預覽照設定（從未存過為關閉）。
      _needsListRetry[api] = false;
      _transientSettings[api] = null;
      _listRetries[api]?.reset();
      enabled = true;
    } else {
      // 暫時性錯誤（連線中斷、逾時或 5xx 等）且無上次已知清單：標記待退避重試，並繼續嘗試讀取設定以保留既有使用者的自動轉換。
      listFailedTransiently = true;
      _needsListRetry[api] = true;
      onTransientError();
      if (_lastKnown[api] case final previous?) {
        _transientSettings[api] = previous;
        return previous;
      }
      enabled = false;
    }
  }
  try {
    final json = await api.get<Map<String, dynamic>>('/plugins/lang-convert/settings');
    final rawSettings = json['settings'];
    if (listFailedTransiently) {
      // 全新安裝後端寫入的是 `{"preview": "0"}`（或尚未寫入為 null）；若伺服器已有非預設關閉的既有設定（例如開啟了
      // `convertOnSend`、`preview: "1"` 或個人詞庫），在清單暫時讀不到期間先套用設定，使既有使用者送出時自動轉換不漏掉。
      final hasActiveUserConfig =
          rawSettings is Map && (rawSettings['preview'] != '0' || rawSettings.keys.any((k) => k != 'preview'));
      final resolved = ZhTwSettings.fromJson(rawSettings, enabled: hasActiveUserConfig);
      _transientSettings[api] = resolved;
      return resolved;
    }
    final resolved = ZhTwSettings.fromJson(rawSettings, enabled: enabled);
    _lastKnown[api] = resolved;
    return resolved;
  } catch (error) {
    if (!listFailedTransiently && error is ApiError && error.status == 404) {
      final fallback = ZhTwSettings(enabled: enabled);
      _lastKnown[api] = fallback;
      return fallback;
    }
    onTransientError();
    if (listFailedTransiently) {
      final fallback = _lastKnown[api] ?? const ZhTwSettings(enabled: false);
      _transientSettings[api] = fallback;
      return fallback;
    }
    final previous = _lastKnown[api];
    if (previous != null) {
      return ZhTwSettings(
        enabled: enabled,
        taiwan: previous.taiwan,
        style: previous.style,
        preview: previous.preview,
        convertOnSend: previous.convertOnSend,
        personal: previous.personal,
      );
    }
    return ZhTwSettings(enabled: enabled);
  }
}

/// 「发送前自动转为繁体」能不能切換：Claude Code 與 Codex 才有（終端從不自動轉換）。
bool canConvertOnSend(String agent) => agent == 'claude' || agent == 'codex';

/// 這則草稿轉換時用的選項：寫法與個人詞庫、這則草稿點選過的寫法，以及整則草稿大致是不是簡體（決定簡繁同形的片段要
/// 不要轉）。網頁端 load.ts 的 draftOptions。
ConvertOptions draftOptions(ZhTwEngine zh, String draft, Map<String, String> choices, ZhTwSettings settings) =>
    ConvertOptions(
      style: settings.style,
      personal: settings.personal,
      choices: choices,
      assumeSimplified: zh.leansSimplified(draft),
    );

/// 轉換草稿的一段文字：字與詞（引擎）之後，標點也換成臺灣的寫法（網頁端的 draftConverter）。
String Function(String text) draftConverter(
  ZhTwEngine zh,
  String draft,
  Map<String, String> choices,
  ZhTwSettings settings,
) {
  final options = draftOptions(zh, draft, choices, settings);
  return (text) => taiwanPunctuation(zh.convert(text, options));
}

/// 整則草稿的同步預覽（斜杠命令照原文）。
DraftPreview previewOf(ZhTwEngine zh, String draft, Map<String, String> choices, ZhTwSettings settings) {
  if (isSlashCommand(draft)) return (nodes: [PreviewNode(PreviewKind.text, draft)], converted: false);
  return buildPreview(zh, draft, draftOptions(zh, draft, choices, settings));
}
