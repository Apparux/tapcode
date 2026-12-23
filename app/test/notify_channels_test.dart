// 設定 → 通知 → 通知渠道（lib/pages/settings/notify_channels.dart，照 web/src/NotifyChannels.tsx）：清單一個渠道一列、
// 「添加通知渠道」；添加之後同一個面板換成那個渠道的一頁；改了就存（撤销）、启用、测试通知、删除都送到假的後端。截圖跟網頁端
// 的通知頁、添加頁、渠道頁比（手機與電腦、淺色與深色）。
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'golden_tones.dart';
import 'settings_test.dart' show fakeInfo, open, tapText;

/// 時刻固定在本機的 2026/11/24 15:30：「今天 14:02」這類字每次一樣。
final _now = DateTime(2026, 11, 24, 15, 30);
int _at(int hour, int minute) => DateTime(2026, 11, 24, hour, minute).millisecondsSinceEpoch;
const _key = 'ynJ5Ft4atkMkWeo2PAvFhF';

/// 假的後端裡的通知渠道：照接口回應，記下收到的請求。
class _Channels {
  final requests = <(String, String, Object?)>[];
  final list = <Map<String, Object?>>[
    {
      'id': 'c1',
      'name': '我的 iPhone',
      'kind': 'bark',
      'format': null,
      'url': 'https://api.day.app/$_key',
      'secret': null,
      'enabled': true,
      'createdAt': 1,
      'last': {'at': _at(14, 2), 'event': 'finished', 'ok': true, 'status': 200},
    },
    {
      'id': 'c2',
      'name': '值班群',
      'kind': 'webhook',
      'format': 'dingtalk',
      'url': 'https://oapi.dingtalk.com/robot/send?access_token=0123456789abcdef',
      'secret': 'SECd0b6f0c3ab8e6a2c',
      'enabled': true,
      'createdAt': 2,
      'last': {'at': _at(14, 5), 'event': 'needs_you', 'ok': true, 'status': 200},
    },
    {
      'id': 'c3',
      'name': '企业微信群机器人',
      'kind': 'webhook',
      'format': 'wecom',
      'url': 'https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=693a91f6',
      'secret': null,
      'enabled': false,
      'createdAt': 3,
      'last': null,
    },
    {
      'id': 'c4',
      'name': '旧手机',
      'kind': 'bark',
      'format': null,
      'url': 'https://api.day.app/$_key',
      'secret': null,
      'enabled': true,
      'createdAt': 4,
      'last': {
        'at': _at(9, 41),
        'event': 'test',
        'ok': false,
        'status': 400,
        'reason': 'HTTP 400：failed to get device token: failed to get [***] device token from database',
      },
    },
  ];

  Object? answer(String method, String path, Object? body) {
    if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'notifyChannels': true});
    if (!path.startsWith('/push/channels')) return null;
    requests.add((method, path, body));
    final parts = path.split('/');
    if (method == 'GET') return {'channels': list};
    if (method == 'POST' && path == '/push/channels') {
      final input = (body! as Map).cast<String, Object?>();
      final added = <String, Object?>{
        'id': 'n${list.length + 1}',
        'name': input['name'] ?? (input['kind'] == 'bark' ? 'Bark' : '钉钉群机器人'),
        'kind': input['kind'],
        'format': input['format'],
        'url': input['url'],
        'secret': input['secret'],
        'enabled': true,
        'createdAt': 9,
        'last': null,
      };
      list.add(added);
      return added;
    }
    final index = list.indexWhere((item) => item['id'] == parts[3]);
    if (method == 'POST' && path.endsWith('/test')) {
      list[index] = {
        ...list[index],
        'last': {'at': _at(15, 29), 'event': 'test', 'ok': true, 'status': 200},
      };
      return {'ok': true, 'status': 200, 'reason': null, 'last': list[index]['last']};
    }
    if (method == 'PATCH') {
      final patch = (body! as Map).cast<String, Object?>();
      list[index] = {...list[index], ...patch, if (patch['secret'] == '') 'secret': null};
      return list[index];
    }
    if (method == 'DELETE') {
      list.removeAt(index);
      return {'ok': true};
    }
    return null;
  }
}

Future<void> _scrollTo(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in lightOnly) {
    testWidgets('手機：通知頁的通知渠道、渠道頁與添加頁（${brightness.name}）', (tester) async {
      await withClock(Clock.fixed(_now), () async {
        final channels = _Channels();
        // 格式的選單畫在 Navigator 的 Overlay：主題包在 MaterialApp 的 builder 裡（themeOverlay）。
        await open(tester, brightness: brightness, themeOverlay: true, extra: channels.answer);
        // 第一層分為本设备的「系统通知」與服务器的「通知渠道」，各自顯示狀態摘要與範圍說明。
        expect(find.bySemanticsLabel(RegExp(r'^系统通知，此客户端不显示系统通知')), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp(r'^通知渠道，3 个通知渠道')), findsOneWidget);
        expect(find.text('当前设备的显示、通知与版本更新'), findsOneWidget);
        expect(find.text('影响此服务器上的所有设备与会话'), findsOneWidget);
        await tapText(tester, '系统通知');
        expect(find.textContaining('如需接收锁屏或群消息提醒'), findsOneWidget);
        await tapText(tester, '前往通知渠道');
        expect(find.bySemanticsLabel('我的 iPhone，Bark，api.day.app，已发送 今天 14:02'), findsOneWidget);
        expect(find.bySemanticsLabel('值班群，钉钉群机器人，oapi.dingtalk.com，已发送 今天 14:05'), findsOneWidget);
        expect(find.bySemanticsLabel('企业微信群机器人，qyapi.weixin.qq.com，已停用'), findsOneWidget);
        expect(find.bySemanticsLabel('旧手机，Bark，api.day.app，发送失败 今天 09:41'), findsOneWidget);
        await _scrollTo(tester, find.text('添加通知渠道'));
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/notify_channels_phone_${brightness.name}.png'),
        );
        // 失敗的那一個：最近一次發送照實寫原因。
        await tester.tap(find.bySemanticsLabel(RegExp(r'^旧手机，')));
        await tester.pumpAndSettle();
        expect(find.text('更改自动保存'), findsOneWidget);
        expect(find.text('Bark（iPhone 锁屏推送）'), findsOneWidget);
        expect(
          find.text(
            '今天 09:41 · 测试通知 · 发送失败：HTTP 400：failed to get device token: failed to get [***] device token from database',
          ),
          findsOneWidget,
        );
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/notify_channel_phone_${brightness.name}.png'),
        );
        await tester.tap(find.bySemanticsLabel('返回').last);
        await tester.pumpAndSettle();
        // 添加：類型 Webhook、格式钉钉，多一欄加签密钥與說明。
        await tester.tap(find.bySemanticsLabel(RegExp(r'^添加通知渠道')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Webhook'));
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('格式'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('钉钉群机器人').last);
        await tester.pumpAndSettle();
        expect(find.text('加签密钥'), findsOneWidget);
        expect(find.textContaining('请添加关键词「Tap-Code」'), findsOneWidget);
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/notify_channel_add_phone_${brightness.name}.png'),
        );
      });
    });
  }

  testWidgets('添加 Bark 之後同一個面板換成渠道頁；测试、改名稱、撤销、停用、删除都送到後端', (tester) async {
    await withClock(Clock.fixed(_now), () async {
      final channels = _Channels();
      await open(tester, extra: channels.answer);
      await tapText(tester, '通知渠道');
      await _scrollTo(tester, find.text('添加通知渠道'));
      await tester.tap(find.bySemanticsLabel(RegExp(r'^添加通知渠道')));
      await tester.pumpAndSettle();
      expect(find.text('添加通知渠道'), findsWidgets);
      // 網址還沒填：「添加」按不下。
      await tester.tap(find.text('添加'));
      await tester.pumpAndSettle();
      expect(channels.requests.where((request) => request.$1 == 'POST'), isEmpty);
      await tester.enterText(find.bySemanticsLabel('网址'), 'https://api.day.app/$_key/这里改成你自己的推送内容');
      await tester.enterText(find.bySemanticsLabel('名称'), '客厅的 iPad');
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加'));
      await tester.pumpAndSettle();
      final added = channels.requests.singleWhere((request) => request.$1 == 'POST');
      expect(added.$3, {'kind': 'bark', 'url': 'https://api.day.app/$_key/这里改成你自己的推送内容', 'name': '客厅的 iPad'});
      // 同一個面板換成那個渠道的一頁，標題是名稱。
      expect(find.text('更改自动保存'), findsOneWidget);
      expect(find.text('客厅的 iPad'), findsWidgets);
      // 渠道頁的「最近一次发送」（後面清單裡那一列也寫著）。
      expect(find.text('尚未发送'), findsWidgets);
      // 测试通知。
      await tester.tap(find.text('发送'));
      await tester.pumpAndSettle();
      expect(
        channels.requests.any((request) => request.$1 == 'POST' && request.$2 == '/push/channels/n5/test'),
        isTrue,
      );
      expect(find.text('已发送，请在接收端查看'), findsOneWidget);
      // 改名稱：離開輸入框時存，寫「已保存」與「撤销」；撤销把原來的名稱存回去。
      await tester.enterText(find.bySemanticsLabel('名称'), '书房的 iPad');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      expect(channels.requests.where((request) => request.$1 == 'PATCH').last.$3, {'name': '书房的 iPad'});
      expect(find.text('已保存'), findsOneWidget);
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(channels.requests.where((request) => request.$1 == 'PATCH').last.$3, {'name': '客厅的 iPad'});
      expect(find.text('撤销'), findsNothing);
      // 停用。
      await tester.tap(find.bySemanticsLabel(RegExp(r'^启用')));
      await tester.pumpAndSettle();
      expect(channels.requests.where((request) => request.$1 == 'PATCH').last.$3, {'enabled': false});
      expect(find.text('已停用，不发送通知'), findsOneWidget);
      // 删除：先確認，0.6 秒後按得下。
      await _scrollTo(tester, find.text('删除此渠道'));
      await tester.tap(find.text('删除此渠道'));
      await tester.pumpAndSettle();
      expect(find.textContaining('删除后不再向「客厅的 iPad」发送通知'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(find.text('删除此渠道').last);
      await tester.pumpAndSettle();
      expect(channels.requests.last.$1, 'DELETE');
      expect(find.text('更改自动保存'), findsNothing);
      expect(find.bySemanticsLabel(RegExp(r'^客厅的 iPad，')), findsNothing);
    });
  });

  for (final brightness in lightOnly) {
    testWidgets('電腦：通知頁與渠道頁（${brightness.name}）', (tester) async {
      await withClock(Clock.fixed(_now), () async {
        final channels = _Channels();
        await open(tester, brightness: brightness, desktop: true, extra: channels.answer);
        await tapText(tester, '通知渠道');
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/notify_channels_desktop_${brightness.name}.png'),
        );
        await tester.tap(find.bySemanticsLabel(RegExp(r'^值班群，')));
        await tester.pumpAndSettle();
        expect(find.text('加签密钥'), findsOneWidget);
        expect(find.text('钉钉群机器人'), findsWidgets);
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/notify_channel_desktop_${brightness.name}.png'),
        );
      });
    });
  }
}
