// iOS 模擬器的獨立冷啟動驗收入口，不會編入發佈版。外部腳本切換系統 App 或結束程序，
// 觀察真正會話頁的輸入狀態與生命週期；送出也經該頁的 Composer，驗收端另查假 CLI 的收件紀錄。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:tap_code/main.dart' show TapApp;
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/handoff.dart';
import 'package:tap_code/state/control_identity.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/sign_in.dart';
import 'package:tap_code/state/workspace.dart';

class _Life with WidgetsBindingObserver {
  _Life(this.log);
  final File log;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      log.writeAsStringSync('$pid ${state.name}\n', mode: FileMode.append);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory.systemTemp;
  final config = jsonDecode(File('${tmp.path}/control-fixture.json').readAsStringSync()) as Map;
  final address = config['address'] as String;
  if (!InternetAddress(Uri.parse(address).host).isLoopback) throw StateError('验收仅允许回环地址');
  await ControlIdentity.initialize();
  final server = await signIn(address, config['token'] as String, register: false, phone: true);
  final servers = Servers(MemoryStore([server]));
  await servers.load();
  final prefs = Prefs.memory({'lastSession': config['session'], 'themeVariant': config['theme'] ?? 'light'});
  prefs.drafts.watch(servers);
  final workspace = Workspace(servers);
  WidgetsBinding.instance.addObserver(_Life(File('${tmp.path}/control-life')));
  runApp(TapApp(servers: servers, workspace: workspace, prefs: prefs));
  String? previous;
  final status = File('${tmp.path}/control-status');
  final send = File('${tmp.path}/control-send');
  Timer.periodic(const Duration(milliseconds: 200), (_) async {
    Composer? composer;
    var handoff = false, reserved = false;
    void inspect(Element node) {
      final widget = node.widget;
      if (widget is Composer) composer = widget;
      if (widget is Handoff) {
        handoff = true;
        reserved |= widget.reserved;
      }
      node.visitChildren(inspect);
    }

    final root = WidgetsBinding.instance.rootElement;
    if (root == null) return;
    inspect(root);
    if (composer == null) return;
    final state = jsonEncode({
      'process': pid,
      'canInput': composer!.canInput,
      'handoff': handoff,
      'reserved': reserved,
      'arrived': composer!.arrived,
    });
    if (state != previous) {
      previous = state;
      status.writeAsStringSync(state);
    }
    if (send.existsSync()) {
      final marker = send.readAsStringSync().trim();
      send.deleteSync();
      if (!RegExp(r'^control-probe-[a-z0-9-]{1,64}$').hasMatch(marker)) return;
      final sent = composer!.canInput && await composer!.onSend(marker, true);
      File('${tmp.path}/control-sent').writeAsStringSync('$marker:$sent');
    }
  });
}
