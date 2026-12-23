// 登入頁。對應 web/src/Login.tsx（訪問憑據、記住此設備、用配對碼登錄）與 web/src/PairPhone.tsx（配對中、核對數字）；
// 樣式照 web/src/styles.css 的 .login、.login-card 與 web/src/pairing.css。
// 原生 App 不是由該後端直接提供頁面，因此多一欄伺服器網址。
// 掃碼登入：網頁端是手機相機打開 `#/pair/<配對碼>`；App 在「用配对码登录」那一頁多一顆「扫描二维码」（qr_scan.dart，掃到就
// 填好網址與配對碼、接著配對）；Flutter 網頁版跟網頁端一樣照網址的 # 直接配對（Login.tsx 的 pairingCodeFromHash）。
// 配對的進度（鑰匙與領到的憑據）照網頁端存下來（網頁端存在分頁裡，重新整理後照網址的配對碼接著登入）：App 跟記住的伺服器
// 存在一起（state/servers.dart 的 Servers.pairing），重新打開時登入頁直接接著那一次；領到了卻一直確認不了時多一顆「重试」。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../api/address.dart';
import '../api/api.dart';
import '../api/pairing.dart';
import '../api/transport.dart';
import '../logic/access_token.dart';
import '../logic/compat.dart' show clientChannelVersion, ownClientChannel;
import '../logic/home_screen.dart';
import '../logic/pair_link.dart';
import '../logic/update.dart' show clientNewerBrief;
import '../platform/local_service.dart';
import '../platform/page.dart' as page;
import '../platform/platform.dart';
import '../platform/window_chrome.dart';
import '../state/direct_client_updater.dart';
import '../state/notice_feeds.dart' show nativeClientPlatform, ownClientVersion;
import '../state/prefs.dart';
import '../state/self_update.dart';
import '../state/servers.dart';
import '../state/sign_in.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/pairing_code_boxes.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/theme_part.dart';
import '../ui/ui_scale.dart';
import 'local_service.dart';
import 'qr_scan.dart';
import 'session/topbar.dart' show UpdateDot;
import 'settings/parts.dart' show SettingsCard, SettingsEntry;
import 'settings/update_page.dart' show showStandaloneClientUpdateSheet;

/// 連上了：記住的伺服器（`remember` 是使用者勾的「记住此设备」）。
typedef OnConnect = void Function(Server server, bool remember);

/// 「记住此设备」底下的說明：Flutter 網頁版存在這個瀏覽器；原生版存在這台裝置。
String rememberNote({bool web = isWebApp}) => web ? '凭据与未发送的草稿保存在这个浏览器，可随时在设置中清除' : '凭据与未发送的草稿保存在这台设备，可随时在设置中清除';

/// 配對領到了憑據、網路卻一直不穩、確認不了能用時的說明。網頁端（PairPhone.tsx）寫「…网络好了之后刷新这个页面会接着登录。」：
/// Flutter 網頁版的登入頁照寫（進度存在這個分頁裡，重新整理後接著登入）。原生版沒有「刷新页面」，寫對應的「重试」與重新打開；
/// 沒存進度的（[kept] 是 false：設定「服务器」裡直接連接的那一頁）只能在這一頁「重试」。
String collectedNote({required bool kept, bool web = isWebApp}) => switch ((web, kept)) {
  (true, true) => '网络一直不稳，凭据已经领到；网络好了之后刷新这个页面会接着登录。',
  (_, true) => '网络一直不稳，凭据已领取；网络恢复后点击「重试」或重新打开此应用，将继续登录。',
  _ => '网络一直不稳，凭据已领取；网络恢复后点击「重试」，将继续登录。',
};

/// 測試換掉配對用的後端（[PairPhone] 與附近連線的認領、領取與確認憑據），附帶已選定的 [ServerTransport]；null 時照連線層建立 [Api]。
Api Function(String address, String token, ServerTransport transport)? debugPairApi;

/// 連不上時的說明：網頁端寫「当前站点的执行内核」，原生端寫填的那個網址。
String describeConnectError(Object error) => switch (error) {
  FormatException(:final message) => message,
  ApiError(status: 0) => isWebApp ? '无法连接当前站点的执行内核，请检查网络或转发配置' : '无法连接该网址的执行内核，请检查网址与网络',
  ApiError(:final message) => message,
  _ => '$error',
};

enum _Mode { token, typing, pairing }

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.onConnect, this.message = '', this.servers, this.prefs});

  final OnConnect onConnect;

  /// 登入失效時帶過來的原因。
  final String message;

  /// 存配對進度的地方（[Servers.pairing]）：上次的配對還沒做完（領到的憑據還沒確認可用時網路不穩、App 被關掉）時，打開就接著
  /// 那一次登入。沒給時（測試）不存。
  final Servers? servers;

  /// 本機偏好（供未登入狀態下獨立選擇客戶端更新頻道與設定客戶端開發環境）。
  final Prefs? prefs;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _RevealableTokenController extends MaskedController {
  var revealed = false;

  void toggle() {
    revealed = !revealed;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) => revealed
      ? TextSpan(style: style, text: text)
      : super.buildTextSpan(context: context, style: style, withComposing: withComposing);
}

class _LoginPageState extends State<LoginPage> {
  // 網頁版的頁面就是那台後端給的：網址固定是頁面的來源，不顯示網址欄（跟 React 網頁端一樣）。
  final _address = TextEditingController(text: pageOrigin ?? '');
  final _addressFocus = FocusNode();
  final _token = _RevealableTokenController();
  final _short = TextEditingController();
  final _shortFocus = FocusNode();
  var _mode = _Mode.token;
  var _remember = true;
  var _busy = false;
  late var _error = widget.message;

  /// 掃到的（或網頁版網址帶著的）32 位配對碼；手動輸入的短碼在 [_short]。
  String? _pairCode;

  /// App 重新打開時恢復的受限路徑（nearby／tailnet）配對進度；唯有具備有效核對句柄且橋接支援時才恢復。
  PairingProgress? _resumedPairing;

  @override
  void initState() {
    super.initState();
    DirectClientUpdater.instance.attach(prefs: widget.prefs, servers: widget.servers, autoCheck: true);
    if (!isWebApp && nativeClientPlatform() != null) {
      SelfUpdateController.instance.ensureSynced();
    }
    // 網頁版被相機打開（網址帶著 #/pair/<配對碼>）：直接配對。
    final code = pairCodeFromFragment(pageFragment ?? '');
    final saved = widget.servers?.pairing;
    if (code != null) {
      _pairCode = code;
      _mode = _Mode.pairing;
    } else if (saved != null) {
      if (saved.hasRestrictedRoute) {
        final route = saved.transportRoute;
        if (route is BridgeRoute && routeSupported(route)) {
          _resumedPairing = saved;
          _address.text = saved.address;
          _pairCode = saved.code;
          _mode = _Mode.pairing;
        } else {
          // 缺少核對句柄或目前裝置不支援該橋接路徑時，不得退回未釘選直連，立即清除進度。
          unawaited(widget.servers?.dropPairing());
        }
      } else {
        // 上次的配對還沒做完（網頁端是重新整理後照網址的配對碼接著用分頁裡存的進度）：照存著的網址與配對碼接著那一次。
        _address.text = saved.address;
        _pairCode = saved.code;
        _mode = _Mode.pairing;
      }
    }
    for (final field in [_address, _token, _short]) {
      field.addListener(() => setState(() {}));
    }
  }

  /// 離開配對（取消或連上了）：拿掉掃到的配對碼、恢復進度與網址的 #。
  void _leavePairing() {
    _pairCode = null;
    _resumedPairing = null;
    clearPageFragment();
  }

  /// 掃碼：掃到配對網址就填好網址與配對碼、接著配對；若二維碼為本機迴環地址則保留使用者輸入或引導補填區域網地址。
  Future<void> _scan(PairScanner scan) async {
    final link = await scan(context);
    if (!mounted) return;
    if (link == null) {
      if (consumeQrManualPairingRequest()) {
        setState(() {
          _pairCode = null;
          _error = '';
          _mode = _Mode.typing;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _shortFocus.requestFocus();
        });
      }
      return;
    }
    final resolved = resolveScannedPairTarget(currentInput: _address.text, scanned: link);
    if (resolved.needsLanAddress) {
      setState(() {
        _address.text = '';
        _pairCode = resolved.code;
        _short.clear();
        _resumedPairing = null;
        _error = scannedLoopbackNeedsLanMessage;
        _mode = _Mode.typing;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _addressFocus.requestFocus();
      });
      return;
    }
    setState(() {
      _address.text = resolved.address;
      _pairCode = resolved.code;
      _short.clear();
      _resumedPairing = null;
      _error = '';
      _mode = _Mode.pairing;
    });
  }

  @override
  void dispose() {
    _address.dispose();
    _addressFocus.dispose();
    _token.dispose();
    _short.dispose();
    _shortFocus.dispose();
    super.dispose();
  }

  static String describe(Object error) => describeConnectError(error);

  Future<void> _submit() async {
    if (_busy || _token.text.trim().isEmpty) return;
    // 夾著的空白拿掉；有放不進請求標頭的字時直接說格式有誤，不去連（以前把英文的錯誤原樣寫出來）。
    final token = cleanToken(_token.text);
    if (token == null) {
      setState(() => _error = '访问凭据格式有误');
      return;
    }
    setState(() {
      _error = '';
      _busy = true;
    });
    final phone = _phone(context);
    try {
      // 記住此設備：換成這台裝置自己的憑據（可以在設定裡單獨登出），存的不是 token 本身。
      widget.onConnect(await signIn(_address.text, token, register: _remember, phone: phone), _remember);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = describe(error);
        _busy = false;
      });
    }
  }

  static bool _phone(BuildContext context) => MediaQuery.sizeOf(context).shortestSide < 600;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 網頁端的固定 CSS 像素（卡片寬 400、間距 16、留白 24…）：滑鼠操作時乘 desktopPx，電腦上才是 400 而不是 430.8。
    final k = cssPx(context);
    // 鍵盤打開時卡片置中在鍵盤上面看得到的範圍（網頁端的 useViewportBox）。
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final padding = MediaQuery.paddingOf(context);
    final edge = 24 * k;
    final top = padding.top > edge ? padding.top : edge;
    // 鍵盤打開時捲動的範圍到鍵盤上緣為止（聚焦的輸入框會捲進看得到的地方），底下只留 24。
    final bottom = keyboard > 0 || padding.bottom < edge ? edge : padding.bottom;
    final card = switch (_mode) {
      _Mode.token => _tokenCard(c, k),
      _Mode.typing => _typingCard(c, k),
      _Mode.pairing => PairPhone(
        key: ValueKey('${_pairCode ?? _short.text}|${_resumedPairing?.routeHandle ?? ''}'),
        address: _address.text,
        code:
            (_short.text.trim().isNotEmpty ? resolvePairingCodeInput(_short.text) : _pairCode) ??
            cleanCode(_short.text),
        phone: _phone(context),
        servers: widget.servers,
        routeType: _resumedPairing?.routeType,
        routeKey: _resumedPairing?.routeKey,
        spkiSha256: _resumedPairing?.spkiSha256,
        routeHandle: _resumedPairing?.routeHandle,
        verifiedName: _resumedPairing?.verifiedName,
        expectedBackendId: _resumedPairing?.expectedBackendId,
        transportRoute: _resumedPairing?.transportRoute,
        onEditAddress: isWebApp || pairCodeFromFragment(pageFragment ?? '') != null
            ? null
            : () {
                setState(() {
                  _resumedPairing = null;
                  _error = '';
                  _mode = _Mode.typing;
                });
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) _addressFocus.requestFocus();
                });
              },
        onCancel: () => setState(() {
          _leavePairing();
          _mode = _Mode.token;
        }),
        onConnect: (server) {
          _leavePairing();
          widget.onConnect(server, true);
        },
      ),
    };
    final mobile = UiScale.mobileOf(context);
    final framed = mobile
        ? ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 400 * k),
            child: card,
          )
        : Container(
            constraints: BoxConstraints(maxWidth: 448 * k),
            padding: EdgeInsets.all(28 * k),
            decoration: BoxDecoration(
              color: c.panelBg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusXl * k),
              boxShadow: TapTheme.of(context).shadows.shadowFloat,
            ),
            child: card,
          );
    // .login：整頁 --bg 的底，卡片在中間；電腦版以圓角浮卡承載，手機版滿寬貼合安全區，卡片浮於 c.bg 畫布之上。
    // Mac 版頂端拖動區鋪在捲動內容底層（卡片下方），卡片捲到頂端時不阻擋按鈕點擊與滾輪捲動。
    final body = Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: LayoutBuilder(
        builder: (context, box) => WindowChrome.isMacOS
            ? SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: box.maxHeight),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        height: math.max(38 * k, WindowChrome.heightOf(context)),
                        child: const WindowDragSurface(),
                      ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(edge, top, edge, bottom),
                        child: Center(child: framed),
                      ),
                    ],
                  ),
                ),
              )
            : SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(edge, top, edge, bottom),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: box.maxHeight - top - bottom),
                  child: Center(child: framed),
                ),
              ),
      ),
    );
    return ThemeProtected(
      child: ColoredBox(color: c.bg, child: body),
    );
  }

  /// 圖示、標題與說明：卡片的間距 16 加標題的上外距 6、說明的上外距 −8（都是 CSS 像素）。
  Widget _heading(TapColors c, double k, TapIcon icon, String title, String lead) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      BrandMark(icon),
      SizedBox(height: 22 * k),
      Text(
        title,
        style: TapText.sans(20.4286, height: 30.6429, weight: FontWeight.w600, color: c.fg, letterSpacing: -0.408571),
      ),
      SizedBox(height: 8 * k),
      Text(lead, style: TapText.sans(13, height: 22.1, color: c.mutedFg)),
    ],
  );

  Widget _addressField(TapColors c, double k) {
    final unit = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return Semantics(
      label: '网址',
      textField: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ExcludeSemantics(
            child: Text(
              '网址',
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
            ),
          ),
          SizedBox(height: 6 * unit),
          FieldBox(controller: _address, focus: _addressFocus, placeholder: 'https://', keyboard: TextInputType.url),
        ],
      ),
    );
  }

  static bool _isClientCompatError(String error) =>
      error.contains('更新客户端') || error.contains('版本不兼容') || error.contains('协议版本') || error.contains('切换至开发版客户端');

  void _openStandaloneClientUpdate() {
    unawaited(showStandaloneClientUpdateSheet(context, prefs: widget.prefs, servers: widget.servers));
  }

  Widget _buildClientUpdateEntry() {
    final updater = DirectClientUpdater.instance;
    final selfUpdate = SelfUpdateController.instance..ensureSynced();
    final listenable = Listenable.merge([updater, selfUpdate, if (widget.prefs != null) widget.prefs!]);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        // 登入頁開的獨立「客户端更新」面板不照任何一台判定相容，這裡也不照工作區裡上一台的相容等級。
        final pendingContinue = selfUpdate.hasPendingInstall;
        final release = updater.noticeRelease(knownServers: const [], isServerIncompatible: false);
        final ownChannel = ownClientChannel(version: ownClientVersion);
        final currentVer = clientChannelVersion(ownClientVersion, channel: ownChannel);
        final hasDot = pendingContinue || release != null;
        return SettingsEntry(
          title: '客户端更新',
          icon: hasDot ? TapIcon.cloudDownload : TapIcon.monitorSmartphone,
          meta: [pendingContinue ? '继续安装' : (release != null ? clientNewerBrief(release) : currentVer)],
          trailing: hasDot ? const Padding(padding: EdgeInsets.only(right: 4), child: UpdateDot()) : null,
          onTap: _openStandaloneClientUpdate,
        );
      },
    );
  }

  Widget _tokenCard(TapColors c, double k) {
    final ready = !_busy && _token.text.trim().isNotEmpty;
    final scan = isWebApp ? null : pairScanner;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16 * k,
      children: [
        _heading(c, k, TapIcon.squareTerminal, 'Tap Code', '连接执行机器，在手机和电脑上继续同一个 Claude Code、Codex 或终端会话。'),
        if (scan != null)
          TapButton(
            label: '扫描二维码',
            icon: TapIcon.camera,
            primary: !ready,
            block: true,
            onPressed: _busy ? null : () => _scan(scan),
          ),
        if (!isWebApp) _addressField(c, k),
        Stack(
          children: [
            LabeledField(
              label: '访问凭据',
              controller: _token,
              placeholder: '粘贴执行内核生成的 token',
              mono: true,
              onSubmitted: (_) => _submit(),
            ),
            Positioned(
              right: 4 * k,
              bottom: 3 * k,
              width: 32 * k,
              height: 32 * k,
              child: TouchHitPad(
                minWidth: 38,
                minHeight: 38,
                child: FocusTap(
                  onTap: _token.toggle,
                  radius: TapSizes.radiusSm * k,
                  unit: k,
                  child: Semantics(
                    container: true,
                    button: true,
                    label: _token.revealed ? '隐藏访问凭据' : '显示访问凭据',
                    excludeSemantics: true,
                    onTap: _token.toggle,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _token.toggle,
                        child: ColoredBox(
                          color: c.bg,
                          child: Center(
                            child: TapIconView(
                              _token.revealed ? TapIcon.eyeOff : TapIcon.eye,
                              size: 15 * k,
                              color: c.mutedFg,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        CheckRow(
          value: _remember,
          onChanged: (value) => setState(() => _remember = value),
          title: '记住此设备',
          note: rememberNote(),
        ),
        if (_error.isNotEmpty) ...[
          FormError(_error),
          if (!isWebApp && nativeClientPlatform() != null && _isClientCompatError(_error))
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(
                label: '检查客户端更新',
                icon: TapIcon.cloudDownload,
                small: true,
                onPressed: _openStandaloneClientUpdate,
              ),
            ),
        ],
        TapButton(
          label: _busy ? '正在连接' : '连接',
          icon: TapIcon.arrowRight,
          primary: scan == null || ready,
          block: true,
          busy: _busy,
          onPressed: ready ? _submit : null,
        ),
        Center(
          child: TapTextButton(
            label: '用配对码登录',
            icon: TapIcon.qrCode,
            onPressed: () => setState(() {
              _error = '';
              _mode = _Mode.typing;
            }),
          ),
        ),
        if (LocalService.supported)
          SettingsCard(
            children: [
              SettingsEntry(
                title: '本机执行内核',
                icon: TapIcon.server,
                meta: [LocalService.loginMeta],
                onTap: () => showLocalService(context, onConnect: (server) => widget.onConnect(server, _remember)),
              ),
              if (!isWebApp && nativeClientPlatform() != null) _buildClientUpdateEntry(),
            ],
          )
        else ...[
          if (!isWebApp && nativeClientPlatform() != null) SettingsCard(children: [_buildClientUpdateEntry()]),
          _CommandHint(c, k),
        ],
        // 網頁版在 iPhone、iPad 的 Safari 裡：建議添加到主屏幕使用（logic/home_screen.dart）。
        if (suggestHomeScreen(page.pageUserAgent, standalone: page.standalonePage, touchPoints: page.pageTouchPoints))
          HomeScreenHint(c, k),
      ],
    );
  }

  Widget _typingCard(TapColors c, double k) {
    final typedCode = resolvePairingCodeInput(_short.text);
    final hasScannedCode = _pairCode != null && _short.text.trim().isEmpty;
    final ready =
        typedCode != null ||
        (hasScannedCode && (isWebApp || (_address.text.trim().isNotEmpty && !isLoopbackHost(_address.text))));
    final scan = pairScanner;
    void pair() {
      if (!ready) return;
      final String normalized;
      try {
        normalized = normalizeAddress(_address.text);
      } on FormatException catch (error) {
        setState(() => _error = error.message);
        return;
      }
      if (hasScannedCode && !isWebApp && isLoopbackHost(normalized)) {
        setState(() => _error = scannedLoopbackNeedsLanMessage);
        _addressFocus.requestFocus();
        return;
      }
      setState(() {
        _error = '';
        _mode = _Mode.pairing;
      });
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16 * k,
      children: [
        _heading(c, k, TapIcon.qrCode, '用配对码登录', '在已经登录的电脑上打开「设置 → 设备与登录 → 扫码登录新设备」，输入二维码旁边的配对码。'),
        if (!isWebApp) _addressField(c, k),
        if (hasScannedCode)
          ScannedPairingCard(
            onClearToManual: () {
              setState(() {
                _pairCode = null;
                _error = '';
              });
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _shortFocus.requestFocus();
              });
            },
          ),
        PairingCodeBoxes(
          label: '配对码',
          controller: _short,
          focusNode: _shortFocus,
          hintRight: hasScannedCode ? '也可输入 8 位配对码覆盖' : '不区分大小写 · 支持粘贴',
          onChanged: (value) {
            if (_pairCode != null && value.trim().isNotEmpty) {
              setState(() => _pairCode = null);
            }
          },
          onSubmitted: (_) => pair(),
        ),
        if (_error.isNotEmpty) ...[
          FormError(_error),
          if (!isWebApp && nativeClientPlatform() != null && _isClientCompatError(_error))
            Align(
              alignment: Alignment.centerLeft,
              child: TapButton(
                label: '检查客户端更新',
                icon: TapIcon.cloudDownload,
                small: true,
                onPressed: _openStandaloneClientUpdate,
              ),
            ),
        ],
        TapButton(label: '配对', icon: TapIcon.arrowRight, primary: true, block: true, onPressed: ready ? pair : null),
        // App 才有：用相機掃二維碼（網址與配對碼都在裡面）。
        if (scan != null) TapButton(label: '扫描二维码', icon: TapIcon.camera, block: true, onPressed: () => _scan(scan)),
        // 次要切換方式與「用配对码登录」統一置中對齊。
        Center(
          child: TapTextButton(
            label: '改用访问凭据登录',
            onPressed: () => setState(() {
              _pairCode = null;
              _error = '';
              _mode = _Mode.token;
            }),
          ),
        ),
      ],
    );
  }
}

/// 建議添加到主屏幕使用（`.login-home`，網頁端 Login.tsx）：卡片最下面一段淡灰底的說明，左邊品牌色的 SquarePlus 15，粗體的標題
/// 接著為什麼與怎麼添加。
class HomeScreenHint extends StatelessWidget {
  const HomeScreenHint(this.c, this.k, {super.key});

  final TapColors c;

  /// 網頁端的 CSS 像素在這裡乘多少（滑鼠操作時 desktopPx）。
  final double k;

  @override
  Widget build(BuildContext context) {
    // 12.5×縮放、行高 1.55。
    final style = TapText.sans(11.6071, height: 17.9911, color: c.mutedFg);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: TapIconView(TapIcon.squarePlus, size: 15 * k, color: c.brand),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '建议添加到主屏幕使用',
                  style: TapText.sans(11.6071, height: 17.9911, weight: FontWeight.w600, color: c.fg),
                ),
                Text('$homeScreenReason$homeScreenSteps', style: style),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 「还没有 token？」那一塊（`.command-preview.is-hint`）。
class _CommandHint extends StatelessWidget {
  const _CommandHint(this.c, this.k);

  final TapColors c;

  /// 網頁端的 CSS 像素在這裡乘多少（滑鼠操作時 desktopPx）。
  final double k;

  @override
  Widget build(BuildContext context) => Container(
    padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
    decoration: BoxDecoration(
      color: c.panelBg,
      border: Border.all(color: c.border, width: k),
      borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 命令那一行在網頁端是外層 div 的字（`calc(14 * var(--u))`、行高 1.5）裡的行內 code：外層的字當 strut，跟 12.5×縮放
        // 的等寬字照基線排，行框被撐到 20.4（App 以前只有等寬字自己的 17.4，整張卡片矮 3、置中之後整頁低 1.6）。
        Text.rich(
          TextSpan(
            style: TapText.mono(
              11.6071,
              height: 17.4107,
              color: c.fg,
            ).copyWith(leadingDistribution: TextLeadingDistribution.even),
            children: [
              TextSpan(
                text: r'$',
                style: TextStyle(color: c.success),
              ),
              // 部署後只有實例命令在 PATH 上，而且它帶著正確的資料目錄；tap-code-server 直接執行會寫到錯的地方。
              const TextSpan(text: ' tap-code token create'),
            ],
          ),
          strutStyle: StrutStyle(
            fontFamily: TapText.sansFamily,
            fontFamilyFallback: TapText.sansFallback,
            fontSize: 13,
            height: 1.5,
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
        SizedBox(height: 6 * k),
        Text(
          '还没有 token？请在服务器上执行这条命令（系统级实例加 sudo），将输出中的 token 粘贴到上方。',
          style: TapText.sans(11.1429, height: 17.8286, color: c.mutedFg),
        ),
      ],
    ),
  );
}

/// 配對中（`PairPhone`）：認領、顯示核對數字、等已登入的裝置允許、領憑據、確認憑據能用。
class PairPhone extends StatefulWidget {
  const PairPhone({
    super.key,
    required this.address,
    required this.code,
    required this.phone,
    required this.onConnect,
    required this.onCancel,
    this.onEditAddress,
    this.bare = false,
    this.cancelLabel = '改用访问凭据登录',
    this.servers,
    this.routeType,
    this.routeKey,
    this.spkiSha256,
    this.routeHandle,
    this.verifiedName,
    this.expectedBackendId,
    this.transportRoute,
  });

  final String address;
  final String code;
  final bool phone;
  final ValueChanged<Server> onConnect;
  final VoidCallback onCancel;

  /// 取消當前撥號並返回修改伺服器網址（保留已填的網址與配對碼）。
  final VoidCallback? onEditAddress;

  /// 放在設定「服务器」的「直接连接」那一頁裡：不畫圖示與「扫码登录」的標題（那一頁自己有標題）。
  final bool bare;
  final String cancelLabel;

  /// 存配對進度的地方（登入頁給：重新打開 App 時接著登入，見 [Servers.pairing]）。沒給時只記在這一頁：「重试」接著做，離開
  /// 這一頁就沒了。
  final Servers? servers;

  /// 若本次配對屬於非手動路徑（nearby／tailnet），記下路由、核對句柄與 TLS pin 作為信任邊界；
  /// 附近／tailnet 路徑一律經 [transportFor] 走對應 [BridgeRoute]，絕不退回未釘選直連。
  final String? routeType;
  final String? routeKey;
  final String? spkiSha256;
  final String? routeHandle;
  final String? verifiedName;

  /// 若由可信 QR 指定了預期 backendId，取得 `/info` 後必須核對一致，否則中止並拒絕保存。
  final String? expectedBackendId;

  /// 已核對的傳輸路徑；非手動路徑必須為帶非空句柄的 [BridgeRoute]。
  final TransportRoute? transportRoute;

  bool get _requiresPinnedTransport =>
      (routeType != null && routeType != 'manual') ||
      routeKey != null ||
      spkiSha256 != null ||
      routeHandle != null ||
      transportRoute is BridgeRoute;

  String? get _effectiveHandle {
    if (transportRoute case BridgeRoute(:final handle)) {
      if (routeHandle != null && routeHandle != handle) return null;
      return handle.isNotEmpty ? handle : null;
    }
    return routeHandle != null && routeHandle!.isNotEmpty ? routeHandle : null;
  }

  TransportRoute? get _effectiveTransportRoute {
    if (!_requiresPinnedTransport) return TransportRoute.manual;
    final explicit = transportRoute;
    if (explicit != null) {
      if (explicit is! BridgeRoute || explicit.handle.isEmpty) return null;
      if (routeHandle != null && routeHandle != explicit.handle) return null;
      if (routeType == 'nearby' &&
          (explicit.kind != BridgeRouteKind.nearby || spkiSha256 == null || spkiSha256!.isEmpty)) {
        return null;
      }
      if (routeType == 'tailnet' && explicit.kind != BridgeRouteKind.tailnet) return null;
      return explicit;
    }
    final handle = routeHandle;
    if (handle == null || handle.isEmpty) return null;
    return switch (routeType) {
      'nearby' when spkiSha256 != null && spkiSha256!.isNotEmpty => BridgeRoute(
        kind: BridgeRouteKind.nearby,
        handle: handle,
        origin: address,
      ),
      'tailnet' => BridgeRoute(kind: BridgeRouteKind.tailnet, handle: handle, origin: address),
      _ => null,
    };
  }

  @override
  State<PairPhone> createState() => _PairPhoneState();
}

class _PairPhoneState extends State<PairPhone> {
  ({String by, String check})? _phase;
  var _error = '';
  var _shaky = false;
  var _alive = true;

  /// 這一次的進度（鑰匙與領到的憑據）：「重试」接著用；有 [PairPhone.servers] 時也存在那裡。
  PairingProgress? _progress;

  /// 領到了憑據、確認時網路一直不穩：進度留著，可以「重试」。
  var _again = false;

  /// Flutter 網頁版的登入頁照網頁端：說明寫重新整理這個頁面，不另外放「重试」（網頁端沒有這一顆）。
  bool get _refreshes => isWebApp && widget.servers != null;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void dispose() {
    _alive = false;
    super.dispose();
  }

  Api _api(String address, [String token = '']) {
    final ServerTransport transport;
    if (widget._requiresPinnedTransport) {
      final route = widget._effectiveTransportRoute;
      if (route is! BridgeRoute || route.handle.isEmpty) {
        throw TransportError('附近连接需要先完成指纹核对', Uri.tryParse(address), 'invalid_route');
      }
      // 局域網／tailnet 配對一律走 transportFor 指定的核對句柄，絕不退回預設 client 或直連。
      transport = transportFor(address, route);
    } else {
      transport = transportFor(address);
    }
    return (debugPairApi ?? (addr, tok, tr) => Api(addr, tok, '/api/v1', tr))(address, token, transport);
  }

  /// 暫時的失敗就等一下再試（1、2、4、5、5… 秒），超過期限或後端明確說不行就丟出去。
  Future<T> _retrying<T>(Future<T> Function() step, DateTime until) async {
    var delay = const Duration(seconds: 1);
    while (true) {
      try {
        final result = await step();
        if (_alive && _shaky) setState(() => _shaky = false);
        return result;
      } on ApiError catch (failure) {
        if (!_alive || !failure.transient || clock.now().add(delay).isAfter(until)) rethrow;
        setState(() => _shaky = true);
        await Future<void>.delayed(delay);
        delay = delay * 2 > const Duration(seconds: 5) ? const Duration(seconds: 5) : delay * 2;
      }
    }
  }

  Future<void> _run() async {
    var collected = false;
    final servers = widget.servers;
    try {
      final address = normalizeAddress(widget.address);
      const persistPairing = true;
      final effectiveHandle = widget._effectiveHandle;
      final anonymous = _api(address);
      // 存過的接著用（重新打開的 App、「重试」）：同一把鑰匙再認領一次後端照樣回答，領到的憑據不再領第二次。新的鑰匙先存好再
      // 認領：認領之後才存的話，App 這時被關掉，下次換了一把鑰匙，後端當成別的裝置。
      var progress =
          _progress ??
          servers?.pairingFor(
            address,
            widget.code,
            routeType: widget.routeType,
            routeKey: widget.routeKey,
            spkiSha256: widget.spkiSha256,
            routeHandle: effectiveHandle,
          );
      if (progress == null) {
        progress = PairingProgress.start(
          address,
          widget.code,
          clock.now(),
          routeType: widget.routeType,
          routeKey: widget.routeKey,
          spkiSha256: widget.spkiSha256,
          routeHandle: effectiveHandle,
          verifiedName: widget.verifiedName,
          expectedBackendId: widget.expectedBackendId,
        );
        if (persistPairing) await servers?.keepPairing(progress);
      }
      _progress = progress;
      if (!_alive) return;
      final key = progress.key;
      var credential = progress.credential;
      if (credential == null) {
        final deadline = clock.now().add(pairingWindow);
        final claimed = await _retrying(
          () => claimPairing(anonymous, widget.code, deviceName(phone: widget.phone), key.verifier),
          deadline,
        );
        if (!_alive) return;
        setState(() => _phase = (by: claimed.by, check: key.check));
        while (credential == null) {
          credential = await _retrying(() => collectPairing(anonymous, widget.code, key.secret), deadline);
          if (!_alive) return;
          if (credential == null) await Future<void>.delayed(const Duration(milliseconds: 1500));
          if (!_alive) return;
        }
        // 領到了先記下來：之後確認失敗、App 重新打開都用這一把，不再領（這把憑據第一次用上之後，後端就不讓再領了）。
        progress = progress.collected(credential);
        _progress = progress;
        if (persistPairing) await servers?.keepPairing(progress);
      }
      collected = true;
      final api = _api(address, credential.token);
      final info = await _retrying(() => Info.read(api), clock.now().add(verifyWindow));
      if (!_alive) return;
      final expectedId = widget.expectedBackendId;
      if (expectedId != null && expectedId.isNotEmpty && info.backendId != expectedId) {
        throw const FormatException('服务器身份与配对信息不一致，已停止连接。');
      }
      final name = info.label.isEmpty ? hostOf(address) : info.label;
      _progress = null;
      // 非手動路徑不將 LAN／tailnet 位址寫入 Server.address，避免覆寫手動網址或讓舊版 App 誤當一般網址直連；
      // 同時掛上已核對的路徑與句柄，確保恢復配對進度完成後的連線直接沿同一 BridgeRoute 送出。
      final routes = <ServerRoute>[];
      String? activeRouteKey;
      if (widget.routeType == 'nearby' &&
          widget.routeKey != null &&
          widget.routeKey!.startsWith('nearby:') &&
          widget.routeKey!.length > 'nearby:'.length &&
          widget.spkiSha256 != null &&
          widget.spkiSha256!.isNotEmpty &&
          effectiveHandle != null &&
          effectiveHandle.isNotEmpty) {
        final serviceId = widget.routeKey!.substring('nearby:'.length);
        final verifiedHost = widget.verifiedName != null && widget.verifiedName!.isNotEmpty
            ? widget.verifiedName!
            : hostOf(address);
        final route = NearbyServerRoute(
          serviceId: serviceId,
          verifiedName: verifiedHost,
          spkiSha256: widget.spkiSha256!,
          lastAddress: address,
          routeHandle: effectiveHandle,
        );
        routes.add(route);
        activeRouteKey = route.key;
      } else if (widget.routeType == 'tailnet' &&
          widget.routeKey != null &&
          widget.routeKey!.startsWith('tailnet:') &&
          effectiveHandle != null &&
          effectiveHandle.isNotEmpty) {
        final rest = widget.routeKey!.substring('tailnet:'.length);
        final sep = rest.indexOf(':');
        final uri = Uri.tryParse(address);
        if (sep > 0 && sep + 1 < rest.length && uri != null && uri.host.isNotEmpty) {
          final route = TailnetServerRoute(
            networkId: rest.substring(0, sep),
            peerStableId: rest.substring(sep + 1),
            host: uri.host,
            port: uri.hasPort ? uri.port : 443,
            routeHandle: effectiveHandle,
          );
          routes.add(route);
          activeRouteKey = route.key;
        }
      }
      final serverAddress = widget._requiresPinnedTransport ? '' : address;
      widget.onConnect(
        Server(
          id: info.backendId,
          name: name,
          address: serverAddress,
          token: credential.token,
          device: credential.device,
          routes: routes,
          activeRouteKey: activeRouteKey,
        ),
      );
      // 交出去之後才清掉進度（記住的伺服器先開始存）：兩件事之間 App 被關掉，下次照樣接著登入，不會兩邊都沒有。
      unawaited(servers?.dropPairing());
    } catch (failure) {
      if (!_alive) return;
      // 領到了、一直確認不了（網路不穩）：進度留著，「重试」或重新打開 App 時接著登入。其他的（後端說不行、一直連不上直到
      // 配對過期）清掉，下次從頭配對。
      final keep = collected && failure is ApiError && failure.transient;
      if (!keep) {
        _progress = null;
        unawaited(servers?.dropPairing());
      }
      setState(() {
        _shaky = false;
        _again = keep;
        _error = switch (failure) {
          ApiError(transient: true) when collected => collectedNote(kept: servers != null),
          ApiError(transient: true) => '网络一直连不上，请检查网络后在电脑上重新生成二维码。',
          ApiError(status: 401) when collected => '领到的凭据已经失效，请在电脑上重新生成二维码。',
          TransportUnsupported(:final message) => message,
          TransportError(:final message) => message,
          FormatException(:final message) => message,
          ApiError(:final message) => message,
          _ => '$failure',
        };
      });
    }
  }

  /// 「重试」：網路好了，接著用這一次領到的憑據確認、登入。
  void _retry() {
    setState(() {
      _error = '';
      _again = false;
      _phase = null;
    });
    unawaited(_run());
  }

  /// 改用別的方式登入：不再接著這一次配對（網頁端的 clearProgress），還在跑的這一次停下來、不再存進度。
  void _cancel() {
    _alive = false;
    _progress = null;
    unawaited(widget.servers?.dropPairing());
    widget.onCancel();
  }

  /// 停下當前配對請求並返回表單修改網址。
  void _editAddress() {
    final edit = widget.onEditAddress;
    if (edit == null) return;
    _alive = false;
    _progress = null;
    unawaited(widget.servers?.dropPairing());
    edit();
  }

  String get _dialTarget {
    final raw = widget.address.trim();
    if (raw.isEmpty) return '';
    try {
      return normalizeAddress(raw);
    } on FormatException {
      return raw;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final phase = _phase;
    // 間距、轉圈都是網頁端的固定 CSS 像素：滑鼠操作時乘 desktopPx。
    final k = cssPx(context);
    Widget waiting(String text) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Spinner(size: 15 * k, color: c.mutedFg),
        SizedBox(width: 8 * k),
        Flexible(
          child: Text(
            _shaky ? '网络不稳，正在重试…' : text,
            overflow: TextOverflow.ellipsis,
            style: TapText.sans(12.0714, color: c.mutedFg),
          ),
        ),
      ],
    );
    // .pair-phone：置中的一欄，間距 10。
    return Column(
      spacing: 10 * k,
      children: [
        if (!widget.bare) ...[
          const BrandMark(TapIcon.smartphone),
          Padding(
            padding: EdgeInsets.only(top: 6 * k),
            child: Text(
              '扫码登录',
              style: TapText.sans(
                20.4286,
                height: 30.6429,
                weight: FontWeight.w600,
                color: c.fg,
                letterSpacing: -0.408571,
              ),
            ),
          ),
        ],
        if (_error.isNotEmpty) ...[
          FormError(_error),
          // App 才有（網頁端是重新整理這個頁面）：網路好了接著用領到的憑據登入。
          if (_again && !_refreshes)
            TapButton(label: '重试', icon: TapIcon.rotateCw, primary: true, block: !widget.bare, onPressed: _retry),
        ] else if (phase != null) ...[
          Text(
            '在「${phase.by}」上确认这台设备。那边显示的数字应该是',
            textAlign: TextAlign.center,
            style: TapText.sans(13, height: 22.1, color: c.mutedFg),
          ),
          PairCheck(phase.check),
          waiting('等待确认…'),
        ] else
          waiting(_dialTarget.isEmpty ? '正在连接…' : '正在连接 $_dialTarget …'),
        if (widget.onEditAddress != null)
          TapTextButton(label: '取消 / 修改地址', icon: TapIcon.arrowLeft, onPressed: _editAddress),
        TapTextButton(
          label: widget.cancelLabel,
          icon: widget.onEditAddress == null ? TapIcon.arrowLeft : null,
          onPressed: _cancel,
        ),
      ],
    );
  }
}

/// 配對中的核對數字（`.pair-check.is-large`）：上面隔 4、34×縮放的等寬粗字、字距 0.14em、置中。行高照外層繼承的 1.5
/// （目標行高 47.4；不給行高時字型本身僅 37），多出來的高度採 CSS 上下均分，避免數字偏低貼近「等待确认…」。
class PairCheck extends StatelessWidget {
  const PairCheck(this.check, {super.key});

  final String check;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Semantics(
      label: '核对数字 $check',
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsets.only(top: 4 * cssPx(context)),
        child: Text(
          check,
          style: TapText.mono(31.5714, height: 31.5714 * 1.5, weight: FontWeight.w600, color: c.fg).copyWith(
            letterSpacing: 31.5714 * 0.14,
            fontFeatures: const [FontFeature.tabularFigures()],
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
      ),
    );
  }
}
