// 一個會話的串流（/api/v1/sessions/{id}/stream）：終端的輸出、輸入權、連著的裝置、程序的狀態，與送進 CLI 的輸入。
// 對應 web/src/useSession.ts 與後端 server/src/stream.rs：
// - 連上先送 auth（從哪個游標接著要、只要最近一段、這頁是什麼），後端回 attached、（前面的輸出沒留下時）gap、留著的輸出、
//   size、control、status。
// - 回放等 PTY 的大小到了才交出去：接上之後收到的輸出先攢著，收到 size 時先通知（畫面照它改終端的大小），再照收到的順序
//   交給 onOutput，回放照 PTY 的寬度解析（以前照這台的寬度或預設的 120 欄解析，電腦用寬的全螢幕畫面時手機上整個亂掉，
//   要等 CLI 重畫）。萬一沒有 size，收到 control 或 status 時也交出去（logic/replay_hold.dart）。
// - 後端記下改大小以後（server/src/replay.rs 的 Resize），回放裡夾著 resize（先是第一框那時的大小，之後每一次都在它記著的
//   那一框後面）：照順序交給 onResize 改終端、交出輸出（照當時的大小解析），最後才通知 size。舊版的後端不送，照上一條。
// - 輸出是二進位訊框：0x11、8 位元組的序號、資料（web/src/protocol.ts 的 decodeOutput）。
// - 按鍵是二進位訊框：0x01、4 位元組遞增的編號、資料（encodeInput）；整段訊息用 JSON 的 submit。都等後端的
//   input_ack 才算送出（按鍵 5 秒、訊息 10 秒沒回就說不知道送出了沒）。
// - 初次開啟與原持有者可申請空著的輸入權（acquire）；明確確認切換才接管（takeover），觀看頁面不競爭空位。送出申請到後端
//   回覆之前是 [SessionStream.acquiring]：會話畫面不當成「在別台」（logic/control_reclaim.dart 的 acquiringAfter）。
// - 登入時帶這一頁的識別碼（[SessionStream.page]，重新連線時沿用）：網路斷掉時後端還以為舊的連線在，同一頁重新連上時
//   後端照它把舊連線握著的輸入權交過來、斷開舊的（logic/control_reclaim.dart 的 newPageKey）。
// - 斷線照 backoff 重連，從手上的游標接著要；被別台在「设备」裡斷開、憑據失效、會話不在了就不再重連。
// - 從頭接上時要不要只拿最近一段，連上那一刻才問（手機只看對話時只拿一段）；完整的在背景補齊（下一條），補不成又有人
//   在等時 [SessionStream.loadAll] 從頭重新接上拿完整的，握著輸入權的話接上時只申請空著的輸入權回來（logic/control_reclaim.dart）。
// - 在背景補齊（[SessionStream.fetchFull]）：另開一條只收不送的連線拿完整的回放，這一條照舊（輸入、輸入權、連線狀態
//   不受影響）；補齊的終端換上之後 [SessionStream.adoptFull] 讓這一條從那裡接著寫（網頁端 fullReplay.ts 照這裡做）。
//   那一條的回放也等它自己收到的 PTY 大小到了才交出去，之後改大小照它收到的順序（見 [ReplayFetch]）。
// - 終端較早的輸出沒有保留（gap）：記下那一刻（[SessionStream.gap]），畫面看終端時提示。
// - 原生版與網頁版建立 Inflater 後在登入時送 `deflate: true`，同一條連線共用 deflate 串流。
// 還沒做的：看不到的會話暫停串流。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logic/control_reclaim.dart';
import '../logic/replay_hold.dart';
import '../platform/platform.dart';
import '../state/control_identity.dart' show ControlKeys;
import 'api.dart';
import 'events.dart' show backoff;
import 'models.dart' show ScreenWait;
import 'pairing.dart' show clientLabel;
import 'transport.dart';

/// 串流的連線狀態（useSession.ts 的 StreamLink）。
enum StreamLink { connecting, online, reconnecting, offline }

/// 對話分頁輕量回放上限（L0：僅保留供讀取底部狀態與選單的最近輸出）。
const chatReplayTail = (bytes: 32 * 1024, lines: 120);

/// 終端互動視窗回放上限（L1：即時進入終端互動所需的歷史區間）。
const interactiveReplayTail = (bytes: 256 * 1024, lines: 1500);

/// 從頭接上時只要最近這麼多位元組、這麼多行（REPLAY_TAIL：手機只看對話時不必下載整份回放）。
const replayTail = (bytes: 256 * 1024, lines: 3000);

/// 連著這個會話的一個頁面（後端 sessions.rs 的 Attendee）。
class SessionDevice {
  SessionDevice(Map<String, dynamic> json)
    : id = json['id'] as String? ?? '',
      device = json['device'] as String? ?? '',
      name = json['name'] as String? ?? '',
      client = json['client'] as String?,
      active = json['active'] == true,
      controlling = json['controlling'] == true,
      agent = json['agent'] as String?,
      via = json['via'] as String?,
      since = (json['since'] as num?)?.toInt() ?? 0;

  final String id;
  final String device;
  final String name;
  final String? client;
  final bool active;
  final bool controlling;

  /// 那個頁面的 User-Agent（認出 iPhone、Mac 與瀏覽器）；連上的時間（毫秒）。
  final String? agent;
  final int since;

  /// 經另一台執行內核中轉過來的頁面：中轉那台的名稱（server/src/sessions.rs 的 `Relayed`）；直連的是 null。
  final String? via;
}

/// 輸入沒送成（帶著給使用者看的原因與後端錯誤代碼）。
class InputError implements Exception {
  const InputError(this.message, {this.code});

  final String message;
  final String? code;

  bool get isNotController => code == 'not_controller';

  @override
  String toString() => message;
}

/// 會話串流的網址。`base` 是路徑的前綴（連上的其他伺服器經本機後端轉過去，見 api.dart）。
Uri streamUrl(String address, String session, [String base = '/api/v1']) {
  final uri = Uri.parse(address);
  return uri.replace(scheme: uri.scheme == 'https' ? 'wss' : 'ws', path: '$base/sessions/$session/stream');
}

/// 二進位的輸出訊框：0x11、8 位元組（大端）的序號、資料。不是輸出時是 null。
({int sequence, Uint8List data})? decodeOutput(Uint8List frame) {
  if (frame.length < 9 || frame[0] != 0x11) return null;
  // 分成高低兩個 32 位元讀：網頁版（dart2js）沒有 getUint64，一呼叫就丟錯。序號不會超過 2^53，合起來不失準。
  final bytes = ByteData.sublistView(frame, 1, 9);
  final sequence = bytes.getUint32(0) * 0x100000000 + bytes.getUint32(4);
  return (sequence: sequence, data: Uint8List.sublistView(frame, 9));
}

/// 二進位的輸入訊框：0x01、4 位元組（大端）的編號、資料。
Uint8List encodeInput(int id, List<int> data) {
  final frame = Uint8List(5 + data.length);
  frame[0] = 1;
  ByteData.sublistView(frame, 1, 5).setUint32(0, id);
  frame.setRange(5, frame.length, data);
  return frame;
}

class SessionStream {
  SessionStream({
    required this.address,
    required this.token,
    this.base = '/api/v1',
    required this.session,
    required this.onChanged,
    this.onOutput,
    this.onResize,
    this.onReplay,
    this.onModes,
    this.onBatch,
    ControlKeys? identity,
    this.tail = _alwaysTail,
    this.tailLimits,
    ServerTransport? transport,
  }) : page = identity?.page ?? newPageKey(),
       ownerKey = identity?.ownerKey,
       transport = transport ?? ServerTransport.standard {
    // 下一個微任務才開始連：建構的當下呼叫 onChanged，畫面那一方還沒拿到這個物件（在 initState 裡建的）。
    scheduleMicrotask(_connect);
  }

  final String address;
  final String token;

  /// 路徑的前綴（見 [streamUrl]）。
  final String base;
  final String session;

  /// 連到那台的方式（跟這台的 Api 同一個）；背景補齊完整回放的第二條連線也用它（[ReplayFetch]）。
  final ServerTransport transport;

  /// 狀態變了（連線、輸入權、裝置、大小、程序狀態、提示）：畫面重畫。
  final void Function() onChanged;

  /// 終端的輸出；`live` 是接上之後新來的（不是回放）。
  final void Function(Uint8List data, bool live)? onOutput;

  /// 回放裡記著的一次改大小（後端記下改大小以後才送）：照順序改終端的大小，前面交出去的輸出照原本的大小、之後的照這個大小
  /// 解析。沒給的照以前，回放照 PTY 現在的大小解析（[size] 到了先通知）。
  final void Function(int cols, int rows)? onResize;

  /// 要從頭重播輸出了（第一次接上、後端重啟後游標對不上）：照著畫的終端先清掉。
  final void Function()? onReplay;

  /// `tail` 跳過較早輸出時，後端掃描前段得出的關鍵 DEC 私有模式還原序列（在重設終端後、回放訊框寫入前套用）。
  final void Function(String modes)? onModes;

  /// 批次傾倒接上初期攢著的多筆回放與改大小訊框時包裹外層，供終端合併監聽器通知。
  final void Function(void Function() fn)? onBatch;

  /// 從頭接上時要不要只拿最近一段（手機只看對話時）：連上那一刻才問（要不要看終端，得看那時的畫面）。
  final bool Function() tail;

  /// `tail` 為真時採用的位元組與行數上限；未指定時預設使用 [replayTail]。
  final ({int bytes, int lines}) Function()? tailLimits;

  static bool _alwaysTail() => true;

  /// 元件測試注入假串流連線，讓不必開真伺服器的測試也能在合併入口中驗證輸入權。
  @visibleForTesting
  static Future<TapSocket> Function(String url, Duration timeout)? debugConnect;

  /// 代表這一頁的識別碼（logic/control_reclaim.dart 的 newPageKey）：這個串流重新連線時沿用。網路斷掉後重新連上時，後端照它
  /// 認出這一頁還握著輸入權的舊連線，把輸入權交過來（第一則輸入權就是這一條的）。
  final String page;
  final String? ownerKey;

  StreamLink link = StreamLink.connecting;
  bool mine = false;
  bool occupied = false;
  bool reserved = false;

  /// 送出申請、在等後端回覆（打開會話、原持有者重新接上）：輸入權還沒到手，但也不在別台（logic/control_reclaim.dart 的
  /// acquiringAfter）。收到接上那一刻的狀態之後最多再等 [acquireWait]，還沒拿到就不等，照最後收到的狀態顯示。
  bool acquiring = false;
  Timer? _acquireTimer;

  /// 原本握著輸入權、被別台明確接過去了。
  bool displaced = false;
  List<SessionDevice> devices = const [];
  String? selfId;
  bool kicked = false;
  String? processStatus;
  int? exitCode;

  /// CLI 在等你時終端畫面上等待區域的全文（後端的 `screen` 訊息，接上時送一次、之後變了再送；不等你時是 null）。畫面原文
  /// 只經這個會話自己的串流送，會話清單只帶指紋與代數。卡片上的按鍵照它顯示與送出。
  ScreenWait? screen;
  ({int cols, int rows})? size;

  /// 給使用者看的提示（連線錯誤）；畫面看過就清掉。
  String notice = '';

  /// 終端較早的輸出沒有保留（後端只留最近的、後端重啟後游標對不上）的那一刻（毫秒，網頁端 useSession 的 gap）；畫面看
  /// 終端時提示，8 秒後或按了關閉就清成 0。
  int gap = 0;

  /// 這一次從頭接上只拿了最近一段；要完整的呼叫 [loadAll]，或在背景 [fetchFull] 再 [adoptFull]。
  bool partial = false;

  /// 執行內核仍有比目前視窗更早的終端輸出可供按需載入（`first > 1`）。
  bool hasOlder = false;

  /// 這一條連線收到的最新輸出序號。
  int get cursor => _cursor;

  /// 背景補齊那一條連線（[fetchFull]）在後端的附著 ID：不列進這台看到的「设备」。
  String? _fetchAttachment;

  /// 為了完整回放自己重新接上、還在接回輸入權（這段期間連線不算斷，終端畫面照樣能打字）。
  bool get reclaiming => _reclaim;

  TapSocket? _socket;
  Inflater? _inflater;
  String? _pendingModes;
  var _connected = false;
  var _disposed = false;
  var _fatal = false;
  var _attempts = 0;
  var _cursor = 0;
  bool _adoptedAhead = false;
  var _authAfter = 0;
  var _replayed = 0;
  var _generation = 0;

  /// 接上之後、PTY 的大小到之前收到的輸出（資料、是不是新來的）與回放裡記著的改大小：大小到了照順序交給 onOutput、onResize。
  final _early = ReplayHold<({Uint8List data, bool live})>();
  var _inputId = 0;
  var _opened = false;
  var _holding = false;

  /// [loadAll] 之後從頭接上都要完整的；完整的送完（收到 status）時呼叫 [_loaded] 一次。
  var _full = false;
  void Function()? _loaded;

  /// 握著輸入權時為了完整回放自己重新接上：接上時只申請空著的輸入權，期間不把輸入權當成被拿走。
  var _reclaim = false;
  var _skipReclaimHoldOnce = false;
  var _grantedBeforeAttached = false;
  var _sawControlOnSocket = false;
  var _sawDevicesOnSocket = false;
  var _everSawDevices = false;
  var _lastKnownHasOtherDevice = false;
  var _serverReserved = false;
  var _active = false;
  var _foreground = true;
  var _lastInboundMs = 0;
  var _pendingTakeover = false;
  Timer? _reclaimTimer;
  Timer? _heartbeat;
  Timer? _takeoverRetry;
  ({bool mine, bool occupied})? _lastControl;
  Timer? _retry;
  Timer? _probe;
  final _reclaimWaiters = <Completer<bool>>[];

  /// 目前連線清單中是否有這台以外的其他裝置。
  bool get hasOtherDevice =>
      hasOtherConnectedDevice([for (final item in devices) (id: item.id, device: item.device)], selfId);

  /// 後端串流 `control` 訊息明確回報輸入權正保留給另一台離線裝置。
  bool get serverReserved => _serverReserved;

  /// 已收到伺服器裝置清單、確認場上沒有這台以外的任何裝置，且後端未標記離線他台保留。
  bool get knownSingleDevice {
    if (_serverReserved) return false;
    if (_sawDevicesOnSocket) return !hasOtherDevice;
    if (_everSawDevices) return !_lastKnownHasOtherDevice;
    return false;
  }

  /// 等 `input_ack` 的輸入：完成值是執行內核帶回的送出記錄 ID（只有直接送出的訊息有，按鍵與舊版內核是 null）。
  final _pending = <int, ({Completer<String?> done, Timer timer})>{};

  Future<void>? _opening;

  // 醒來與重試可能同時要求連線；共用進行中的開啟，避免留下不再接收事件卻仍握著輸入權的舊連線。
  // 僅於完成對象仍為目前這一次握手時才清空 [_opening]，避免被強制重連取代的舊握手事後清掉新連線。
  Future<void> _connect() {
    final active = _opening;
    if (active != null) return active;
    late final Future<void> task;
    task = SocketClosures.track(_open()).whenComplete(() {
      if (identical(_opening, task)) _opening = null;
    });
    return _opening = task;
  }

  Future<void> _open() async {
    if (_disposed || _fatal) return;
    final generation = ++_generation;
    _retry?.cancel();
    _retry = null;
    final skipHold = _skipReclaimHoldOnce;
    _skipReclaimHoldOnce = false;
    _reclaim = skipHold ? false : _holding;
    _lastControl = null;
    _sawControlOnSocket = false;
    _sawDevicesOnSocket = false;
    _serverReserved = false;
    link = _attempts > 0 ? StreamLink.reconnecting : StreamLink.connecting;
    _release();
    onChanged();
    final TapSocket socket;
    try {
      socket = await (debugConnect ?? transport.socket)(streamUrl(address, session, base).toString(), Api.timeout);
    } catch (error) {
      if (generation != _generation || _disposed) return;
      // 連線層立即阻擋：不再重連，提示照代碼的文案（「重新连接」時再試一次）。
      if (error is TransportError && error.blocking) {
        _fatal = true;
        notice = error.message;
      }
      _closed(null);
      return;
    }
    if (_disposed || generation != _generation) {
      await socket.close();
      return;
    }
    _socket = socket;
    _dropEarly();
    _closeInflater();
    // 這條連線的解壓縮（一條連線一個，後端也是）。
    final inflater = _inflater = createInflater();
    final after = _cursor;
    _authAfter = after;
    _adoptedAhead = false;
    final wanted = after == 0 && !_full && tail();
    final limits = wanted ? (tailLimits?.call() ?? replayTail) : null;
    final wantAcquire = _reclaim || shouldAcquireControl(_opened, _holding);
    _grantedBeforeAttached = false;
    if (after == 0) {
      partial = wanted;
      hasOlder = false;
      _pendingModes = null;
      onReplay?.call();
    }
    socket.add(
      jsonEncode({
        'type': 'auth',
        'token': token,
        'after': after,
        if (limits != null) ...{'tail': limits.bytes, 'tailLines': limits.lines},
        if (inflater != null) 'deflate': true,
        if (wantAcquire) 'acquire': true,
        // 「设备」那一層的名稱：原生版「Tap-Code 应用」，網頁版「Tap-Code 网页应用」（pairing.dart 的 clientLabel）。
        'client': clientLabel,
        'page': page,
        'ownerKey': ?ownerKey,
      }),
    );
    socket.messages.listen(
      (data) => _handle(socket, data, inflater),
      onDone: () {
        inflater?.close();
        if (identical(_inflater, inflater)) _inflater = null;
        _closed(socket);
      },
      onError: (_) {
        inflater?.close();
        if (identical(_inflater, inflater)) _inflater = null;
        _closed(socket);
      },
      cancelOnError: true,
    );
  }

  void _handle(TapSocket socket, Object? data, Inflater? inflater) {
    if (_disposed || _socket != socket) return;
    _lastInboundMs = clock.now().millisecondsSinceEpoch;
    if (_probe != null) {
      _probe?.cancel();
      _probe = null;
    }
    // 壓縮過的：解開成原本的文字或二進位再處理；解不開就斷線重連（網頁端也是）。
    if (data is List<int> && inflater != null && data.isNotEmpty && data[0] == packedMark) {
      try {
        data = inflater.inflate(asBytes(data));
      } catch (_) {
        socket.close();
        return;
      }
    }
    if (data is List<int>) {
      final frame = decodeOutput(data is Uint8List ? data : Uint8List.fromList(data));
      // 舊核心的合併框只有結尾序號；若跳過補齊點，無法從位元組猜出分界。從補齊點續接。
      if (_adoptedAhead && frame != null) {
        if (frame.sequence > _cursor) {
          reconnect();
          return;
        }
        if (frame.sequence == _cursor) _adoptedAhead = false;
      }
      if (frame != null && frame.sequence > _cursor) {
        final live = frame.sequence > _replayed;
        // PTY 的大小還沒到：先攢著（游標照樣往前，重連、補齊照收到的算）。
        if (!_early.hold(frame.sequence, (data: frame.data, live: live))) onOutput?.call(frame.data, live);
        _cursor = frame.sequence;
      }
      return;
    }
    if (data is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final message = decoded.cast<String, dynamic>();
    switch (message['type']) {
      case 'attached':
        _replayed = (message['latest'] as num?)?.toInt() ?? 0;
        selfId = message['attachmentId'] as String?;
        if (_authAfter == 0) {
          final first = (message['first'] as num?)?.toInt() ?? 1;
          hasOlder = partial && (first > 1 || (_replayed > 0 && message['first'] == null));
        }
        if (message['modes'] case final String modes when modes.isNotEmpty) {
          _pendingModes = modes;
        } else {
          _pendingModes = null;
        }
        // 接著送來的回放等 PTY 的大小（size）到了再交出去。
        _early.start();
        link = StreamLink.online;
        _connected = true;
        _attempts = 0;
        _syncHeartbeat();
        final status = (message['session'] as Map?)?['status'];
        if (status is String) processStatus = status;
        final attachedMine =
            message['mine'] == true || (message['control'] is Map && (message['control'] as Map)['mine'] == true);
        if (attachedMine) _grantedBeforeAttached = true;
        if (_pendingTakeover) {
          _pendingTakeover = false;
          _takeoverRetry?.cancel();
          _takeoverRetry = null;
          if (!attachedMine) {
            _send({'type': 'takeover'});
            acquiring = true;
          }
        }
        // 接回：後端還記著自己剛關掉的舊連線握著輸入權，等待它釋放後續接；等太久就照最後收到的狀態處理。後端認得同一頁
        // （登入時帶的 page）時，舊連線握著的輸入權在接上時就交給這一條，接上那一刻的狀態就是你的。
        // 送出申請到拿到之前不算「在別台」：後端先送接上那一刻的狀態（不是你的），處理完申請才送新的。
        if (_reclaim || shouldAcquireControl(_opened, _holding)) {
          if (_grantedBeforeAttached) {
            acquiring = false;
            if (_reclaim) {
              _reclaim = false;
              _reclaimTimer?.cancel();
            }
            if (!mine) _applyControl(true, true);
            _settleReclaimWaiters();
          } else if (!acquiring) {
            _send({'type': 'acquire'});
            acquiring = true;
          }
        }
        if (_reclaim) {
          _reclaimTimer?.cancel();
          _reclaimTimer = Timer(reclaimWait, () {
            if (!_reclaim || _socket != socket) return;
            _reclaim = false;
            final last = _lastControl;
            _applyControl(last?.mine ?? false, last?.occupied ?? false);
            onChanged();
          });
        }
      case 'control':
        // 後端先送大小再送輸入權：還在攢的話是沒送大小，照收到的順序先交出去。
        _flushEarly();
        _sawControlOnSocket = true;
        final nowMine = message['mine'] == true;
        if (nowMine) {
          _pendingTakeover = false;
          _takeoverRetry?.cancel();
          _takeoverRetry = null;
        }
        if (!_connected && nowMine) _grantedBeforeAttached = true;
        final busy = message['occupied'] == true;
        reserved = message['reserved'] == true && busy && !nowMine;
        _serverReserved = reserved;
        _lastControl = (mine: nowMine, occupied: busy);
        switch (reclaimStep(_reclaim, nowMine, busy)) {
          case ReclaimStep.wait:
            break;
          case ReclaimStep.acquire:
            _send({'type': 'acquire'});
          case ReclaimStep.done:
            _reclaim = false;
            _reclaimTimer?.cancel();
            _applyControl(nowMine, busy);
          case ReclaimStep.apply:
            _applyControl(nowMine, busy);
        }
        _settleReclaimWaiters();
      case 'devices':
        devices = [
          if (message['items'] is List)
            for (final item in message['items'] as List)
              if (item is Map) SessionDevice(item.cast<String, dynamic>()),
        ].where((device) => device.id != _fetchAttachment).toList();
        _sawDevicesOnSocket = true;
        _everSawDevices = true;
        _lastKnownHasOtherDevice = hasOtherDevice;
        _settleReclaimWaiters();
      case 'resize':
        {
          // 回放裡記著的一次改大小（序號 after 那一框之後）：排在攢著的輸出後面；不在攢時照順序改終端。畫面不必重畫。
          final cols = (message['cols'] as num?)?.toInt();
          final rows = (message['rows'] as num?)?.toInt();
          if (cols == null || rows == null) return;
          final after = (message['after'] as num?)?.toInt() ?? _cursor;
          if (!_early.resize(after, cols, rows)) onResize?.call(cols, rows);
          return;
        }
      case 'size':
        final cols = (message['cols'] as num?)?.toInt();
        final rows = (message['rows'] as num?)?.toInt();
        if (cols != null && rows != null) size = (cols: cols, rows: rows);
        if (_early.holding && _early.sized && onResize != null) {
          // 回放裡記著每一次改大小：照順序改終端、交出輸出（照當時的大小解析），最後才通知（畫面照 PTY 現在的大小）。
          _flushEarly();
          onChanged();
          return;
        }
        if (_early.holding) {
          // 接上之後第一次收到大小（舊版的後端不記改大小）：先通知（畫面照它改終端的大小），再把攢著的回放交出去，照 PTY 的
          // 寬度解析。
          onChanged();
          _flushEarly();
          return;
        }
      case 'screen':
        final raw = message['screen'];
        screen = raw is Map ? ScreenWait.fromJson(raw.cast<String, dynamic>()) : null;
      case 'status':
        _flushEarly();
        processStatus = message['status'] as String?;
        exitCode = (message['exitCode'] as num?)?.toInt();
        // 接上時後端先送回放、最後送狀態：送到這裡，回放都到了。
        final loaded = _loaded;
        _loaded = null;
        loaded?.call();
      case 'gap':
        // 終端前面的輸出沒有保留：記下那一刻（畫面看終端時提示）。
        // 1) 手上的游標比後端的還新（後端重啟了）：游標歸零、重連從頭接。
        // 2) 增量續接（_authAfter > 0）遭遇環形回放缺口：後端緊接著會送出完整剩餘回放（含起始尺寸），
        //    必須先清空舊終端再接收，避免把全新回放疊寫在舊畫面與錯位游標後面造成大量重複行。
        gap = DateTime.now().millisecondsSinceEpoch;
        final latest = (message['latest'] as num?)?.toInt() ?? 0;
        if (_cursor > latest) {
          _cursor = 0;
          _authAfter = 0;
          _early.clear();
          socket.close();
        } else if (_authAfter > 0) {
          _authAfter = 0;
          _cursor = 0;
          partial = false;
          hasOlder = false;
          _pendingModes = null;
          _early.clear();
          _early.start();
          onReplay?.call();
        }
      case 'input_ack':
        final item = _pending.remove((message['id'] as num?)?.toInt());
        if (item != null) {
          item.timer.cancel();
          item.done.complete(message['origin'] is String ? message['origin'] as String : null);
        }
      case 'pong':
        _probe?.cancel();
        _probe = null;
      case 'resync_required':
        socket.close();
      case 'error':
        // 某一個輸入失敗（帶著是哪一個）：讓送出的那一方知道，由它說明。
        final failed = _pending.remove((message['id'] as num?)?.toInt());
        if (failed != null) {
          failed.timer.cancel();
          final code = message['code'] is String ? message['code'] as String : null;
          if (code == 'not_controller') {
            _reclaim = false;
            _reclaimTimer?.cancel();
            _waitAcquire(false);
            mine = false;
          }
          failed.done.completeError(InputError(message['message'] as String? ?? '无法输入', code: code));
          break;
        }
        if (message['code'] == 'kicked') {
          _fatal = true;
          kicked = true;
          socket.close();
          break;
        }
        notice = message['message'] as String? ?? '执行内核连接错误';
        if (const ['unauthorized', 'not_found', 'server_unauthorized'].contains(message['code'])) {
          _fatal = true;
          socket.close();
        }
    }
    onChanged();
  }

  void _closeInflater() {
    _inflater?.close();
    _inflater = null;
  }

  /// 大小還沒到就斷了（或換成新的一條）：攢著的不照錯的寬度解析，游標退回第一框前面，重連時從那裡再要一次（補齊換上過的
  /// 已經從攢著的拿掉，不再要）。
  void _dropEarly() {
    _pendingModes = null;
    final first = _early.clear();
    if (first != null) _cursor = first - 1;
  }

  /// 攢著的輸出照收到的順序交給 onOutput（夾在中間的改大小交給 onResize），之後收到的直接交（PTY 的大小到了，或萬一沒送
  /// 大小）。
  void _flushEarly() {
    if (_disposed) {
      _pendingModes = null;
      _early.clear();
      return;
    }
    final modes = _pendingModes;
    _pendingModes = null;
    void flush() {
      if (modes != null) onModes?.call(modes);
      _early.release((frame) => onOutput?.call(frame.data, frame.live), onResize);
    }

    final batch = onBatch;
    if (batch != null && (modes != null || _early.holding)) {
      batch(flush);
    } else {
      flush();
    }
  }

  void _applyControl(bool nowMine, bool busy) {
    // 原本握著輸入權、現在被另一頁面明確接管：提示，但不自動搶回。
    if (_holding && !nowMine && busy) displaced = true;
    if (nowMine) displaced = false;
    final acquire = shouldAcquireControl(_opened, _holding);
    _holding = nowMine;
    mine = nowMine;
    occupied = busy;
    // 空出的輸入權只由初次開啟或原持有者申請，觀看頁面不參與重連時的競爭。
    var asked = false;
    if (!nowMine && !busy && acquire) {
      _send({'type': 'acquire'});
      asked = true;
    }
    _opened = true;
    _waitAcquire(acquiringAfter(acquiring, asked, nowMine, busy));
  }

  /// 還在不在等申請的回覆：在等時（收到接上那一刻的狀態之後）最多再等 [acquireWait]。
  void _waitAcquire(bool waiting) {
    acquiring = waiting;
    if (!waiting) {
      _acquireTimer?.cancel();
      _acquireTimer = null;
    } else {
      _acquireTimer ??= Timer(acquireWait, () {
        _acquireTimer = null;
        if (_disposed || !acquiring) return;
        acquiring = false;
        _settleReclaimWaiters();
        onChanged();
      });
    }
  }

  void _settleReclaimWaiters({bool forceFail = false}) {
    if (_reclaimWaiters.isEmpty) return;
    if (forceFail) {
      final waiters = List<Completer<bool>>.of(_reclaimWaiters);
      _reclaimWaiters.clear();
      for (final waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete(false);
      }
      return;
    }
    if (!_connected || !_sawControlOnSocket) return;
    if (!mine && (_reclaim || acquiring)) return;
    final granted = mine;
    final waiters = List<Completer<bool>>.of(_reclaimWaiters);
    _reclaimWaiters.clear();
    // 排入微任務：讓同一批送達的緊鄰 `devices` 訊框先處理完，呼叫端拿到最新裝置清單後再決定後續提示。
    scheduleMicrotask(() {
      for (final waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete(granted && !_disposed);
      }
    });
  }

  void _syncHeartbeat() {
    final shouldRun = !_disposed && !_fatal && _active && _foreground && _connected && _socket != null;
    if (!shouldRun) {
      _heartbeat?.cancel();
      _heartbeat = null;
      return;
    }
    _heartbeat ??= Timer.periodic(streamHeartbeatInterval, (_) {
      if (_disposed || _fatal || !_active || !_foreground || !_connected || _socket == null || _probe != null) return;
      final nowMs = clock.now().millisecondsSinceEpoch;
      if (_lastInboundMs > 0 && nowMs - _lastInboundMs < streamHeartbeatInterval.inMilliseconds ~/ 2) return;
      _probeSocket();
    });
  }

  void _probeSocket() {
    final socket = _socket;
    if (_disposed || _fatal || socket == null) return;
    _probe?.cancel();
    _probe = Timer(streamProbeTimeout, () {
      _probe = null;
      if (_disposed || _fatal || _socket != socket) return;
      _forceReconnectSocket(socket);
    });
    _send({'type': 'ping'});
  }

  void _forceReconnectSocket(TapSocket socket) {
    _socket = null;
    _closeInflater();
    unawaited(socket.close());
    _dropEarly();
    _reclaim = false;
    _reclaimTimer?.cancel();
    _reclaimTimer = null;
    _lastControl = null;
    _release();
    for (final item in _pending.values) {
      item.timer.cancel();
      item.done.completeError(const InputError('连接中断，发送状态未知；请查看会话后再决定是否重发'));
    }
    _pending.clear();
    _retry?.cancel();
    _retry = null;
    _attempts = 0;
    _generation++;
    _opening = null;
    unawaited(_connect());
  }

  void _release() {
    _connected = false;
    _syncHeartbeat();
    devices = const [];
    // 申請是這一條連線的：新的一條接上時再決定要不要申請。
    _waitAcquire(false);
    // 自己重新接上、還在接回輸入權：先不放掉（終端不變唯讀、鍵盤不收起）。
    if (_reclaim) return;
    mine = false;
  }

  void _closed(TapSocket? socket) {
    if (_disposed || (socket != null && _socket != socket)) return;
    _socket = null;
    _closeInflater();
    _probe?.cancel();
    _probe = null;
    _dropEarly();
    link = StreamLink.offline;
    // 真的斷線：不再接回，照常放掉輸入權。
    _reclaim = false;
    _reclaimTimer?.cancel();
    _lastControl = null;
    _serverReserved = false;
    _release();
    _settleReclaimWaiters(forceFail: true);
    for (final item in _pending.values) {
      item.timer.cancel();
      item.done.completeError(const InputError('连接中断，发送状态未知；请查看会话后再决定是否重发'));
    }
    _pending.clear();
    onChanged();
    if (!_fatal) _retry = Timer(backoff(_attempts++), _connect);
  }

  void _send(Map<String, Object?> value) {
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.add(jsonEncode(value));
    } catch (_) {}
  }

  Future<String?> _await(int id, Duration timeout) {
    final done = Completer<String?>();
    final timer = Timer(timeout, () {
      if (_pending.remove(id) != null) {
        done.completeError(const InputError('未收到输入确认，发送状态未知；请查看会话后再决定是否重发'));
        // 送出逾時可能代表底層連線已無聲中斷，立即發起一次 ping 探測以盡快重連恢復。
        if (_connected && _socket != null && _probe == null) _probeSocket();
      }
    });
    _pending[id] = (done: done, timer: timer);
    return done.future;
  }

  /// 送按鍵（終端的位元組）。等後端寫完才算送出。
  Future<void> send(List<int> data) {
    final socket = _socket;
    if (!_connected || socket == null) return Future.error(const InputError('连接已断开，内容未发送'));
    final id = ++_inputId;
    final waiting = _await(id, const Duration(seconds: 5));
    socket.add(encodeInput(id, data));
    return waiting;
  }

  /// 送出一則訊息（對話頁的輸入卡）：後端貼上、等 CLI 畫出來再按回車（`enter` 為假時只貼上）。
  /// 回傳執行內核的送出記錄 ID（對話裡出現這一則時，紀錄項目的 `origin.id` 相同）；舊版內核沒有時是 null。
  Future<String?> submit(String text, {bool enter = true}) {
    final socket = _socket;
    if (!_connected || socket == null) return Future.error(const InputError('连接已断开，内容未发送'));
    final id = ++_inputId;
    // 後端要等 CLI 畫出粘貼（最多 1.5 秒），前面可能還有一則在送：多給一點時間。
    final waiting = _await(id, const Duration(seconds: 10));
    socket.add(jsonEncode({'type': 'submit', 'id': id, 'text': text, 'enter': enter}));
    return waiting;
  }

  /// 送一則控制訊息（「断开」那個頁面：`{type: 'kick', id}`）。
  void action(Map<String, Object?> message) => _send(message);

  /// 只申請未保留的輸入權；就算本機先前看到空位，核心也不會覆寫剛接管的裝置。
  void acquire() => _send({'type': 'acquire'});

  /// 接過輸入權（「在这台设备上输入」）。
  void takeover() => _send({'type': 'takeover'});

  /// 點擊「切换到这台」：若目前未連上或送出 `takeover` 後在 [retryAfter] 內無回應（例如舊連線已無聲斷開），
  /// 自動重新連線並在新連線接上後再送一次 `takeover`。
  void takeoverWithReconnect({Duration retryAfter = takeoverRetryTimeout}) {
    if (_disposed) return;
    _takeoverRetry?.cancel();
    _takeoverRetry = null;
    if (!_connected || _socket == null) {
      _pendingTakeover = true;
      reconnect(keepPendingTakeover: true);
      return;
    }
    _pendingTakeover = true;
    final sentOn = _socket;
    _send({'type': 'takeover'});
    _takeoverRetry = Timer(retryAfter, () {
      _takeoverRetry = null;
      if (_disposed || mine || !_pendingTakeover) return;
      if (_socket == sentOn || !_connected) {
        reconnect(keepPendingTakeover: true);
      }
    });
  }

  /// 送出訊息被拒絕、但用戶端原本認為輸入權在這台時：強制重新建立會話串流，僅以 `acquire`（不送 `takeover`，絕不搶走
  /// 已接管的其他裝置）嘗試取回輸入權，並回傳重連後是否確實握有輸入權。
  Future<bool> reclaimAfterDenial({Duration timeout = streamProbeTimeout}) {
    if (_disposed || _fatal) return Future.value(false);
    _holding = true;
    _skipReclaimHoldOnce = true;
    final waiter = Completer<bool>();
    _reclaimWaiters.add(waiter);
    reconnect();
    return waiter.future.timeout(
      timeout,
      onTimeout: () {
        _reclaimWaiters.remove(waiter);
        return mine && _connected;
      },
    );
  }

  /// 看過了（「有新回复」的圓點不再亮）。
  void seen() => _send({'type': 'seen'});

  /// 正在看這個會話（分頁選中、App 在前景）：會話的「设备」照它寫，並只在可見時啟動前景靜默心跳。
  void presence(bool active) {
    final becameActive = active && !_active;
    _active = active;
    _syncHeartbeat();
    if (_connected) {
      _send({'type': 'presence', 'active': active});
      if (becameActive && _foreground) probeIfStale();
    }
  }

  /// 同步會話畫面是否真正在前景螢幕上（例如瀏覽器分頁隱藏或 App 退至背景時為 false，立即暫停心跳計時）。
  void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    _syncHeartbeat();
  }

  /// 若目前斷線則立即重連；若已連線且距上一次收到伺服器訊框已達 [threshold]，送一次 `ping` 探測存活。
  void probeIfStale([Duration threshold = streamHeartbeatInterval]) {
    if (_fatal || _disposed) return;
    if (_socket == null) {
      _retry?.cancel();
      _retry = null;
      _attempts = 0;
      unawaited(_connect());
      return;
    }
    final nowMs = clock.now().millisecondsSinceEpoch;
    if (_probe == null && _lastInboundMs > 0 && nowMs - _lastInboundMs >= threshold.inMilliseconds) {
      _probeSocket();
    }
  }

  /// 這個頁面在看終端畫面、剛好塞滿幾欄幾列：後端照所有在看的頁面決定終端的大小。
  void view({required bool active, int? cols, int? rows}) =>
      _send({'type': 'view', 'active': active, 'cols': ?cols, 'rows': ?rows});

  /// App 回到前景或事件連線恢復：斷線退避中立即清退避並重連；在線時送 ping 探測，4 秒無回應立即強關舊連線並重連。
  void wake() {
    if (_fatal || _disposed) return;
    final socket = _socket;
    if (socket == null) {
      _retry?.cancel();
      _retry = null;
      _attempts = 0;
      unawaited(_connect());
      return;
    }
    _probeSocket();
  }

  /// 只拿了最近一段（[partial]），現在要完整的回放（要看終端）：從頭重新接上（照著畫的終端經 onReplay 清掉），回放都到了
  /// 呼叫 [done]。之後從頭接上都要完整的。握著輸入權的話接上時只申請空著的輸入權回來。平常改在背景補齊（[fetchFull]），這個只在
  /// 補不成、又有人在等時用（state/terminal_preload.dart 的 fallback）：重新接上的這段期間輸入卡「正在连接…」、送出會失敗。
  void loadAll({void Function()? done}) {
    if (_disposed) return;
    _reclaim = _holding;
    _lastControl = null;
    _full = true;
    _cursor = 0;
    _authAfter = 0;
    _replayed = 0;
    _generation++;
    _opening = null;
    _early.clear();
    _pendingModes = null;
    _loaded = done;
    partial = false;
    hasOlder = false;
    _retry?.cancel();
    final socket = _socket;
    // 先放掉舊的連線（不當成斷線、不重連），再從頭接上。
    _socket = null;
    _closeInflater();
    socket?.close();
    for (final item in _pending.values) {
      item.timer.cancel();
      item.done.completeError(const InputError('连接中断，发送状态未知；请查看会话后再决定是否重发'));
    }
    _pending.clear();
    _attempts = 0;
    _connect();
  }

  /// 在背景另開一條只收不送的連線拿完整的回放（手機只看對話時只拿了最近一段，切到終端前先補齊）。這一條連線不動：
  /// 輸入、輸入權、連線狀態照舊，打字、送出都不受影響。那一條收到的 PTY 大小交給 [onSize]（回放之前先交一次，之後改大小
  /// 照收到的順序），回放與之後新來的輸出交給 [onFrame]（序號遞增），前面的輸出沒有保留時呼叫 [onGap]，回放到齊（收到
  /// status）時呼叫 [onReplayed]；連不上、斷了、後端回錯誤時呼叫 [onFailed]。用完 [ReplayFetch.close]。
  FullReplay fetchFull({
    required void Function(int cols, int rows) onSize,
    required void Function(int sequence, Uint8List data) onFrame,
    required void Function() onGap,
    required void Function() onReplayed,
    required void Function() onFailed,
    int? tailBytes,
    int? tailLines,
    void Function(String modes)? onModes,
    void Function(bool hasOlder)? onMeta,
  }) => ReplayFetch._(
    this,
    onSize,
    onFrame,
    onGap,
    onReplayed,
    onFailed,
    tailBytes: tailBytes,
    tailLines: tailLines,
    onModes: onModes,
    onMeta: onMeta,
  );

  /// 換上了在背景補齊到 [sequence] 的終端：若 [stillPartial] 為真（僅補齊 L1 視窗且仍有更早輸出），保留 [partial] 與
  /// [hasOlder] 供後續按需載入完整歷史；否則之後從頭接上都要完整的。這一條連線不再寫到 [sequence] 為止的輸出。
  void adoptFull(int sequence, {bool stillPartial = false}) {
    _full = !stillPartial;
    partial = stillPartial;
    hasOlder = stillPartial;
    if (sequence > _cursor) {
      _cursor = sequence;
      _adoptedAhead = true;
    }
    // 還攢著、等大小的那幾框裡，補齊的那一份已經有的不再交出去。
    _early.drop(sequence);
  }

  /// 被斷開或連線卡死時，使用者按「重新连接」：推進世代號取消舊握手、先關閉並置空舊連線，再立刻重連。
  void reconnect({bool keepPendingTakeover = false}) {
    if (_disposed) return;
    _fatal = false;
    kicked = false;
    notice = '';
    _attempts = 0;
    _generation++;
    _opening = null;
    _retry?.cancel();
    _retry = null;
    _probe?.cancel();
    _probe = null;
    if (!keepPendingTakeover) {
      _pendingTakeover = false;
      _takeoverRetry?.cancel();
      _takeoverRetry = null;
    }
    final socket = _socket;
    _socket = null;
    _closeInflater();
    if (socket != null) unawaited(socket.close());
    _dropEarly();
    _reclaim = false;
    _reclaimTimer?.cancel();
    _reclaimTimer = null;
    _lastControl = null;
    _serverReserved = false;
    _release();
    for (final item in _pending.values) {
      item.timer.cancel();
      item.done.completeError(const InputError('连接中断，发送状态未知；请查看会话后再决定是否重发'));
    }
    _pending.clear();
    unawaited(_connect());
  }

  void close() {
    _disposed = true;
    _pendingModes = null;
    _early.clear();
    _closeInflater();
    _retry?.cancel();
    _probe?.cancel();
    _heartbeat?.cancel();
    _takeoverRetry?.cancel();
    _reclaimTimer?.cancel();
    _acquireTimer?.cancel();
    _settleReclaimWaiters(forceFail: true);
    // 切走並銷毀會話畫面時直接清除待確認的輸入請求而不完成 Future：已送出的 submit 多半已寫入後端，
    // 不回傳失敗避免誤還原；輸入卡在送出期間已由宿主保護本機草稿存檔。
    for (final item in _pending.values) {
      item.timer.cancel();
    }
    _pending.clear();
    _socket?.close();
    _socket = null;
  }
}

/// 在背景拿完整回放的那一條連線（測試換成假的）。
abstract interface class FullReplay {
  /// 收掉（補齊了，或不要了）。
  void close();
}

/// [SessionStream.fetchFull] 的那一條連線：只收不送（不要輸入權、不回報畫面大小與在不在眼前），從頭拿完整的回放。
/// 後端先送回放、再送 PTY 的大小：回放先攢著，大小到了先交 [_onSize] 再交回放（照 PTY 的寬度解析，跟會話那一條一樣）；
/// 後端記下改大小以後，回放裡記著的每一次改大小照位置夾在輸出之間交給 [_onSize]，最後才交現在的大小。之後的大小照收到的
/// 順序交（夾在前後的輸出之間）。萬一沒送大小，收到 control 或 status 時也交出去。
class ReplayFetch implements FullReplay {
  ReplayFetch._(
    this._stream,
    this._onSize,
    this._onFrame,
    this._onGap,
    this._onReplayed,
    this._onFailed, {
    this._tailBytes,
    this._tailLines,
    this._onModes,
    this._onMeta,
  }) {
    // 下一個微任務才開始連：連不上時的 [_onFailed] 不在建構的當下呼叫（呼叫的一方還沒拿到這個物件）。
    scheduleMicrotask(() => unawaited(_open()));
  }

  final SessionStream _stream;
  final void Function(int cols, int rows) _onSize;
  final void Function(int sequence, Uint8List data) _onFrame;
  final void Function() _onGap;
  final void Function() _onReplayed;
  final void Function() _onFailed;
  final int? _tailBytes;
  final int? _tailLines;
  final void Function(String modes)? _onModes;
  final void Function(bool hasOlder)? _onMeta;
  TapSocket? _socket;
  Inflater? _inflater;
  String? _pendingModes;
  String? _attachment;
  var _closed = false;
  var _replayed = false;
  var _last = 0;

  /// 接上之後、PTY 的大小到之前收到的回放（序號、資料）與回放裡記著的改大小。
  final _early = ReplayHold<(int, Uint8List)>();

  Future<void> _open() => SocketClosures.track(_connect());

  Future<void> _connect() async {
    final TapSocket socket;
    try {
      socket = await (SessionStream.debugConnect ?? _stream.transport.socket)(
        streamUrl(_stream.address, _stream.session, _stream.base).toString(),
        Api.timeout,
      );
    } catch (_) {
      _gone();
      return;
    }
    if (_closed) {
      await socket.close();
      return;
    }
    _socket = socket;
    final inflater = _inflater = createInflater();
    // 預設從頭要完整的（不帶 tail）；指定視窗時只取最近區間。之後什麼都不送：後端不會給它輸入權，也不算「正在看」。
    socket.add(
      jsonEncode({
        'type': 'auth',
        'token': _stream.token,
        'after': 0,
        if (_tailBytes != null) ...{'tail': _tailBytes, if (_tailLines != null) 'tailLines': _tailLines},
        if (inflater != null) 'deflate': true,
        'client': 'Tap-Code 应用',
      }),
    );
    socket.messages.listen(
      (data) => _handle(data, inflater),
      onDone: () {
        inflater?.close();
        if (identical(_inflater, inflater)) _inflater = null;
        _gone();
      },
      onError: (_) {
        inflater?.close();
        if (identical(_inflater, inflater)) _inflater = null;
        _gone();
      },
      cancelOnError: true,
    );
  }

  void _handle(Object? data, Inflater? inflater) {
    if (_closed) return;
    if (data is List<int> && inflater != null && data.isNotEmpty && data[0] == packedMark) {
      try {
        data = inflater.inflate(asBytes(data));
      } catch (_) {
        _gone();
        return;
      }
    }
    if (data is List<int>) {
      final frame = decodeOutput(data is Uint8List ? data : Uint8List.fromList(data));
      if (frame != null && frame.sequence > _last) {
        _last = frame.sequence;
        if (!_early.hold(frame.sequence, (frame.sequence, frame.data))) _onFrame(frame.sequence, frame.data);
      }
      return;
    }
    if (data is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    switch (decoded['type']) {
      case 'attached':
        _attachment = decoded['attachmentId'] as String?;
        _stream._fetchAttachment = _attachment;
        final first = (decoded['first'] as num?)?.toInt() ?? 1;
        if (decoded['modes'] case final String modes when modes.isNotEmpty) {
          _pendingModes = modes;
        } else {
          _pendingModes = null;
        }
        _onMeta?.call(_tailBytes != null && first > 1);
        _early.start();
      case 'gap':
        _onGap();
      case 'resize':
        // 回放裡記著的一次改大小：排在攢著的輸出後面（不在攢時照收到的順序交）。
        final width = (decoded['cols'] as num?)?.toInt();
        final height = (decoded['rows'] as num?)?.toInt();
        if (width != null && height != null) {
          final after = (decoded['after'] as num?)?.toInt() ?? _last;
          if (!_early.resize(after, width, height)) _onSize(width, height);
        }
      case 'size':
        final cols = (decoded['cols'] as num?)?.toInt();
        final rows = (decoded['rows'] as num?)?.toInt();
        // 回放裡記著改大小：照順序交出去（輸出照當時的大小解析），最後才是現在的大小。沒有的照以前，先交大小。
        final ordered = _early.sized;
        if (cols != null && rows != null && !ordered) _onSize(cols, rows);
        if (!_closed) _flushEarly();
        if (cols != null && rows != null && ordered && !_closed) _onSize(cols, rows);
      case 'control':
        _flushEarly();
      case 'status':
        _flushEarly();
        // 後端先送回放、最後送狀態：送到這裡，回放都到了（之後的狀態變化不管）。
        if (!_replayed && !_closed) {
          _replayed = true;
          _onReplayed();
        }
      case 'error' || 'resync_required':
        _gone();
    }
  }

  /// 攢著的回放照收到的順序交出去（大小到了，或萬一沒送大小），夾在中間的改大小交給 [_onSize]；之後收到的直接交。
  void _flushEarly() {
    final modes = _pendingModes;
    _pendingModes = null;
    if (modes != null && !_closed) _onModes?.call(modes);
    _early.release(
      (frame) {
        if (!_closed) _onFrame(frame.$1, frame.$2);
      },
      (cols, rows) {
        if (!_closed) _onSize(cols, rows);
      },
    );
  }

  /// 連不上或斷了：收掉並通知。
  void _gone() {
    if (_closed) return;
    close();
    _onFailed();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _pendingModes = null;
    _early.clear();
    _inflater?.close();
    _inflater = null;
    if (_attachment != null && _stream._fetchAttachment == _attachment) _stream._fetchAttachment = null;
    final socket = _socket;
    _socket = null;
    if (socket != null) unawaited(socket.close());
  }
}
