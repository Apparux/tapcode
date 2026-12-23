// 設定「通知」最上面那一段（網頁版，網頁端 NotifySetting.tsx 的 BrowserNotifySetting）：「系统通知」打開時向瀏覽器要權限並訂閱
// 推送，頁面關著、手機鎖屏也收得到；開著時多一列「测试推送」。不能推送的裝置（iPhone 沒加到主屏幕、沒有 HTTPS）寫明原因、
// 不能打開：網頁版不在頁面開著時自己發通知。
// macOS 版也用這一段：打開時向系統要權限，允許後才連後端的通知串流、由這個 App 顯示系統通知（state/desktop_notices.dart，
// 照舊的托管 App）；字照 [NotifyTexts.app]，「测试通知」送到通知串流。iOS 版不用這一段（寫明可用通知渠道）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../platform/page.dart' as page;
import '../../state/desktop_notices.dart';
import '../../state/web_push.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';

/// 這一段寫的字：網頁版照網頁端的 BrowserNotifySetting，macOS 版照舊的托管 App 裡的那一段（AppNotifySetting）改寫成開關。
class NotifyTexts {
  const NotifyTexts({required this.on, required this.denied, required this.testTitle, required this.testNote});

  static const browser = NotifyTexts(
    on: '等你确认、一轮完成时提醒你；页面关着、手机锁屏也会收到。',
    denied: '通知权限已被浏览器拒绝，请在浏览器的网站设置中允许。',
    testTitle: '测试推送',
    testNote: '推一条测试通知到这台设备',
  );

  /// macOS 版：關掉視窗 App 就結束（macos/Runner/AppDelegate.swift），之後不再提醒。
  static const app = NotifyTexts(
    on: '等你确认、一轮完成时提醒你；窗口不在前台时也会收到，关闭窗口后不再提醒。',
    denied: '通知权限已被拒绝，请在「系统设置 → 通知 → Tap Code」中允许。',
    testTitle: '测试通知',
    testNote: '发送一条测试通知到此应用',
  );

  /// 可以打開、已經打開時的說明。
  final String on;

  /// 權限被拒絕時的說明。
  final String denied;
  final String testTitle;
  final String testNote;
}

/// 這一段用到的瀏覽器與後端（測試換成假的）。
class PushAccess {
  const PushAccess({
    required this.supported,
    required this.permission,
    required this.request,
    required this.unavailable,
    required this.subscribe,
    required this.unsubscribe,
    required this.test,
    this.texts = NotifyTexts.browser,
    this.changes,
  });

  /// 網頁版：這個瀏覽器與 [api]（本機）。
  factory PushAccess.browser(Api api) => PushAccess(
    supported: () => page.notificationsSupported,
    permission: () => page.notificationPermission,
    request: page.requestNotificationPermission,
    unavailable: page.pushUnavailable,
    subscribe: () => WebPush.instance.subscribe(api),
    unsubscribe: () => WebPush.instance.unsubscribe(api),
    test: () => WebPush.instance.test(api),
  );

  /// macOS 版：系統的通知權限與 [api]（本機）的通知串流。打開、關掉只改偏好，連線跟著偏好與權限（DesktopNotices.watch）。
  factory PushAccess.desktop(Api api, [DesktopNotices? notices]) {
    final desktop = notices ?? DesktopNotices.instance;
    return PushAccess(
      supported: () => true,
      permission: () => desktop.permission,
      request: desktop.request,
      unavailable: () => null,
      subscribe: () async {},
      unsubscribe: () async {},
      test: () => desktop.test(api),
      texts: NotifyTexts.app,
      changes: desktop,
    );
  }

  /// 有沒有瀏覽器的系統通知。
  final bool Function() supported;

  /// 通知權限：default、granted、denied。
  final String Function() permission;

  /// 要權限（要在點擊的當下呼叫）。
  final Future<String> Function() request;

  /// 頁面關著時不能推送的原因；能推送時是 null。
  final String? Function() unavailable;
  final Future<void> Function() subscribe;
  final Future<void> Function() unsubscribe;
  final Future<PushTest> Function() test;
  final NotifyTexts texts;

  /// 權限可能在這一段之外改變（macOS 的系統設定，回到前景時重讀）：改變時照 [permission] 重畫。
  final Listenable? changes;
}

class WebNotifySetting extends StatefulWidget {
  const WebNotifySetting({super.key, required this.access, required this.enabled, required this.onChange});

  final PushAccess access;

  /// 偏好的「系统通知」（權限也給了才算開著）。
  final bool enabled;
  final ValueChanged<bool> onChange;

  @override
  State<WebNotifySetting> createState() => _WebNotifySettingState();
}

class _WebNotifySettingState extends State<WebNotifySetting> {
  late String _permission = widget.access.supported() ? widget.access.permission() : 'denied';
  var _busy = false;
  var _error = '';
  String? _tested;

  @override
  void initState() {
    super.initState();
    widget.access.changes?.addListener(_changed);
  }

  @override
  void didUpdateWidget(WebNotifySetting old) {
    super.didUpdateWidget(old);
    if (old.access.changes != widget.access.changes) {
      old.access.changes?.removeListener(_changed);
      widget.access.changes?.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.access.changes?.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final access = widget.access;
    final next = access.supported() ? access.permission() : 'denied';
    if (next != _permission && mounted) setState(() => _permission = next);
  }

  /// 失敗的原因：瀏覽器的錯誤只寫訊息（網頁端 NotifySetting.tsx 的 error.message），不帶「AbortError: 」這類名稱。
  static String _reason(Object error) => switch (error) {
    final StateError error => error.message,
    _ => '$error'.replaceFirst(RegExp(r'^[A-Za-z]*Error: '), ''),
  };

  Future<void> _toggle(bool next) async {
    final access = widget.access;
    final unavailable = access.unavailable();
    setState(() {
      _error = '';
      _tested = null;
    });
    if (!next) {
      widget.onChange(false);
      if (unavailable == null) unawaited(access.unsubscribe().catchError((Object _) {}));
      return;
    }
    if (!access.supported()) return;
    // iPhone 只在點按的當下給要權限：先要權限（前面不能有 await），再做其他要等的事。
    final result = access.permission() == 'default' ? await access.request() : access.permission();
    if (!mounted) return;
    setState(() => _permission = result);
    widget.onChange(result == 'granted');
    if (result != 'granted' || unavailable != null) return;
    setState(() => _busy = true);
    try {
      await access.subscribe();
    } catch (error) {
      if (mounted) setState(() => _error = '推送订阅失败：${_reason(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test() async {
    setState(() {
      _busy = true;
      _tested = '正在发送…';
    });
    try {
      final result = await widget.access.test();
      if (mounted) setState(() => _tested = pushTestText(result));
    } catch (error) {
      if (mounted) setState(() => _tested = '发送失败：${error is ApiError ? error.message : _reason(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final access = widget.access;
    final supported = access.supported();
    final unavailable = access.unavailable();
    final texts = access.texts;
    final on = widget.enabled && _permission == 'granted';
    final note = !supported
        ? '此浏览器不支持系统通知；iPhone 需先添加到主屏幕。'
        : _permission == 'denied'
        ? texts.denied
        : _error.isNotEmpty
        ? _error
        : unavailable != null
        ? '此浏览器无法接收系统通知：$unavailable。'
        : texts.on;
    final usable = !_busy && supported && _permission != 'denied' && (unavailable == null || on);
    return SettingsSection(
      children: [
        SettingSwitch(title: '系统通知', note: note, value: on, onChanged: usable ? (value) => _toggle(value) : null),
        if (on && unavailable == null)
          SettingRow(
            title: texts.testTitle,
            note: _tested ?? texts.testNote,
            // `.button.is-small`（觸控 34、滑鼠 28）。
            trailing: Semantics(
              container: true,
              child: TapButton(label: '发送', small: true, onPressed: _busy ? null : _test),
            ),
          ),
      ],
    );
  }
}
