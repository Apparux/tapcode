// 從完整會話頁操作狀態列，驗證不必再經工作目錄或右側 Git 面板才能推送。
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/pages/session/branch_menu.dart';
import 'package:tap_code/pages/session/git_menus.dart' show GitMenuItem;
import 'package:tap_code/pages/session/git_panel.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/icons.dart' show TapIcon;
import 'package:tap_code/ui/keyboard_bar.dart' show keyboardBarHeight;

import 'takeover_layout_test.dart' show TakeoverHarness;

void main() {
  setUpAll(() => HttpOverrides.global = null);
  for (final desktop in [false, true]) {
    testWidgets('從底部直接預覽推送，目錄與檔案改從更多進入（${desktop ? '電腦' : '手機'}）', (tester) async {
      tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await verifyStatusBranch(tester, desktop: desktop);
    });
  }
  // 網頁端分支小選單的「推送…」右邊沒有「›」，排在第一個。
  for (final desktop in [false, true]) {
    for (final brightness in Brightness.values) {
      final name = '${desktop ? 'desktop' : 'phone'}_${brightness.name}';
      testWidgets('截圖：分支小選單（${desktop ? '電腦' : '手機'}，${brightness.name}）', (tester) async {
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await verifyStatusBranch(
          tester,
          desktop: desktop,
          brightness: brightness,
          screenshot: (frame) async {
            if (frame != 'branch') return;
            await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/status_branch_$name.png'));
          },
        );
      });
    }
  }
  testWidgets('手機鍵盤開啟時分支小選單與推送次層留在安全區內', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
    tester.view.padding = const FakeViewPadding(top: 59);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    addTearDown(tester.view.reset);
    await verifyStatusBranch(tester, desktop: false, keyboard: true);
  });
}

Future<void> verifyStatusBranch(
  WidgetTester tester, {
  required bool desktop,
  bool keyboard = false,
  Brightness brightness = Brightness.light,
  Future<void> Function(String frame)? screenshot,
}) async {
  final harness = await TakeoverHarness.start(tester);
  final opened = <String>[];
  const git = {'repo': true, 'branch': 'feature', 'ahead': 1, 'upstream': 'origin/feature'};
  harness.api.answer = (method, path) {
    if (path == '/sessions/s1/git') return git;
    if (path == '/sessions/s1/git/branches') {
      return {
        'local': [
          {'name': 'feature', 'current': true, 'ahead': 1},
        ],
        'remote': [],
      };
    }
    if (path.startsWith('/sessions/s1/git/push-preview')) {
      return {
        'branch': 'feature',
        'remote': 'origin',
        'target': 'origin/feature',
        'remotes': ['origin'],
        'commits': [
          {'hash': 'aa123456789', 'subject': '核对分支推送'},
        ],
      };
    }
    if (path == '/sessions/s1/git/push') {
      return {'status': git, 'message': '已推送到 origin/feature'};
    }
    if (path.startsWith('/projects/p1/files?')) {
      return {
        'files': ['README.md'],
      };
    }
    return null;
  };
  Future<void> tap(Finder target) async {
    await tester.tap(target);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
  }

  try {
    await tester.pumpWidget(harness.app(touch: !desktop, brightness: brightness, onManagePage: opened.add));
    await harness.waitForControl(tester, true);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    final branch = find.bySemanticsLabel(RegExp('^分支：feature'));
    expect(branch, findsOneWidget);
    expect(find.descendant(of: find.byType(StatusRow), matching: find.text('文件')), findsNothing);
    await tap(branch);
    expect(find.byType(BranchMenu), findsOneWidget);
    expect(find.byType(GitPanel), findsNothing);
    final scale = tester.view.devicePixelRatio;
    if (desktop) {
      expect(tester.state<NavigatorState>(find.byType(Navigator).first).canPop(), isFalse);
      final surface = find
          .ancestor(
            of: find.byType(BranchMenu),
            matching: find.byWidgetPredicate(
              (widget) => widget is Container && widget.constraints?.maxHeight.isFinite == true,
            ),
          )
          .first;
      final panel = tester.getRect(surface);
      expect(panel.width, lessThan(340));
      expect(panel.height, lessThan(600));
      expect(panel.top, greaterThanOrEqualTo(tester.view.viewPadding.top / scale + 7));
      expect(panel.bottom, lessThan((tester.view.physicalSize.height - tester.view.viewInsets.bottom) / scale));
    } else {
      // C9：手機狀態列分支改用滿寬一頁（showPageSheet + LevelsPage），不再擠在窄氣泡浮層。
      expect(tester.state<NavigatorState>(find.byType(Navigator).first).canPop(), isTrue);
      expect(tester.widget<BranchMenu>(find.byType(BranchMenu)).sheet, isTrue);
      final panel = tester.getRect(find.byType(BranchMenu));
      expect(panel.width, greaterThanOrEqualTo(340));
      expect(panel.top, greaterThanOrEqualTo(tester.view.viewPadding.top / scale));
      expect(
        panel.bottom,
        lessThanOrEqualTo((tester.view.physicalSize.height - tester.view.viewInsets.bottom) / scale),
      );
    }
    expect(find.text('更改工作目录'), findsNothing);
    final push = find.text('推送…').first;
    expect(tester.getTopLeft(push).dy, lessThan(tester.getTopLeft(find.text('更新代码')).dy));
    // 網頁端的「推送…」右邊沒有「›」：只有分支那一列有。
    final pushRow = find.ancestor(of: push, matching: find.byType(GitMenuItem)).first;
    expect(tester.widget<GitMenuItem>(pushRow).chevron, isFalse);
    expect(
      find.descendant(
        of: pushRow,
        matching: find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.chevronRight),
      ),
      findsNothing,
    );
    await screenshot?.call('branch');
    await tap(push);
    expect(find.text('核对分支推送'), findsOneWidget);
    expect(harness.api.requests, isNot(contains(('POST', '/sessions/s1/git/push'))));
    if (keyboard) {
      final bounds = tester.getRect(find.text('推送 1 个提交'));
      expect(bounds.top, greaterThanOrEqualTo(59));
      expect(bounds.bottom, lessThan(844 - 320 - keyboardBarHeight));
    }
    await screenshot?.call('push');
    await tap(find.text('推送 1 个提交'));
    expect(harness.api.requests, contains(('POST', '/sessions/s1/git/push')));
    final more = find.bySemanticsLabel(RegExp('^更多状态：'));
    await tap(more);
    expect(find.text('更改工作目录'), findsOneWidget);
    expect(find.text('文件'), findsOneWidget);
    await screenshot?.call('more');
    await tap(find.text('更改工作目录'));
    expect(opened, ['directory']);
    await tap(more);
    await tap(find.text('文件'));
    expect(find.text('README.md'), findsOneWidget);
  } finally {
    await harness.close(tester);
  }
}
