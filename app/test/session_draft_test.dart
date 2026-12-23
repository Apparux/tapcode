// 會話畫面的草稿存在這台（pages/session/session_screen.dart 與 state/draft_store.dart，網頁端 App.tsx 的 draftFor、changeDraft）：
// 打開會話時放回存著的草稿（上傳引用照樣是小膠囊）、改了就記（派工、顺便问排不進佇列的那句話見 dispatch_test、aside_sheet_test）。
// 會話串流連不上（測試裡沒有後端），畫面照會話清單給的狀態畫。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/composer_pills.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/away_store.dart';
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '修登录页',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 5},
});

void main() {
  testWidgets('打開會話時放回這台存著的草稿（上傳引用是小膠囊），改了就記', (tester) async {
    await phone(tester);
    const ref = '@.tap-code/uploads/shot-1a2b3c.png';
    final drafts = DraftStore.memory({'s1': '看 $ref 这里'});
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    await tester.pumpWidget(
      wrap(
        SessionScreen(
          session: _session,
          space: _Space(FakeApi()),
          now: 10,
          waiting: 0,
          visible: true,
          onMenu: () {},
          onMissing: (_) {},
          prefs: prefs,
        ),
        Brightness.light,
      ),
    );
    await tester.pump();
    expect(find.byType(ComposerPill), findsOneWidget);
    final field = tester.state<EditableTextState>(
      find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)),
    );
    expect(field.textEditingValue.text.length, 6);
    await tester.enterText(
      find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)),
      '${field.textEditingValue.text}，顺便看看',
    );
    await tester.pump();
    expect(drafts.text('s1'), '看 $ref 这里，顺便看看');
    // 換一個沒有存草稿的會話：空的。
    expect(drafts.text('s2'), '');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });
}
