// MemberAvatar 與 MemberColorDot 元件測試。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/member_color.dart';
import 'package:tap_code/pages/team/team_member_avatar.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_icon.dart';
import 'package:tap_code/ui/member_avatar.dart';

Widget _wrap(Widget child, {required bool dark}) => TapTheme(
  colors: dark ? TapColors.dark : TapColors.light,
  shadows: dark ? TapShadows.dark : TapShadows.light,
  dark: dark,
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Center(child: child),
  ),
);

void main() {
  testWidgets('一般成員以 16%（淺色）／24%（深色）成員色混底色包覆 AgentIcon，尺寸依呼叫端給定', (tester) async {
    for (final dark in [false, true]) {
      await tester.pumpWidget(_wrap(const MemberAvatar(agent: 'claude', size: 28, colorIndex: 2), dark: dark));
      final colors = dark ? TapColors.dark : TapColors.light;
      final expectedBg = memberAvatarBackground(
        memberColorAt(2, dark: dark),
        surface: colors.surface,
        dark: dark,
      );

      final box = tester.widget<Container>(find.byType(Container));
      final deco = box.decoration! as BoxDecoration;
      expect(deco.color, expectedBg);
      expect(tester.getSize(find.byType(MemberAvatar)), const Size(28, 28));
      expect(find.byType(AgentIcon), findsOneWidget);
    }
  });

  testWidgets('統籌頭像使用主題品牌色而非成員色盤', (tester) async {
    await tester.pumpWidget(
      _wrap(const MemberAvatar(agent: 'codex', size: 24, colorIndex: 3, isLeader: true), dark: false),
    );
    final box = tester.widget<Container>(find.byType(Container));
    final deco = box.decoration! as BoxDecoration;
    expect(deco.color, memberAvatarBackground(TapColors.light.brand, surface: TapColors.light.surface, dark: false));
  });

  testWidgets('小於 14px 時不畫方塊，退化為 6px 成員色圓點', (tester) async {
    await tester.pumpWidget(_wrap(const MemberAvatar(agent: 'agy', size: 12, colorIndex: 4), dark: false));
    expect(find.byType(AgentIcon), findsNothing);
    expect(find.byType(MemberColorDot), findsOneWidget);
    expect(tester.getSize(find.byType(MemberColorDot)), const Size(6, 6));
    final dot = tester.widget<Container>(find.byType(Container));
    final deco = dot.decoration! as BoxDecoration;
    expect(deco.shape, BoxShape.circle);
    expect(deco.color, memberPaletteLight[4]);
  });

  testWidgets('舊版無 colorIndex 時照 fallbackOrder 取色', (tester) async {
    await tester.pumpWidget(_wrap(const MemberColorDot(fallbackOrder: 6), dark: true));
    final dot = tester.widget<Container>(find.byType(Container));
    final deco = dot.decoration! as BoxDecoration;
    expect(deco.color, memberPaletteDark[6]);
    expect(deco.border, isNull);
  });

  testWidgets('統籌圓點為品牌色空心圓環（線寬至少 1.5px），成員為固定色實心圓', (tester) async {
    await tester.pumpWidget(_wrap(const MemberColorDot(size: 8, isLeader: true), dark: false));
    final leaderBox = tester.widget<Container>(find.byType(Container));
    final leaderDeco = leaderBox.decoration! as BoxDecoration;
    expect(leaderDeco.shape, BoxShape.circle);
    expect(leaderDeco.color, isNull);
    final border = leaderDeco.border! as Border;
    expect(border.top.color, TapColors.light.brand);
    expect(border.top.width, greaterThanOrEqualTo(1.5));

    // 小於 14px 的統籌頭像亦退化為空心圓環。
    await tester.pumpWidget(_wrap(const MemberAvatar(agent: 'claude', size: 12, isLeader: true), dark: true));
    final smallLeader = tester.widget<Container>(find.byType(Container));
    final smallDeco = smallLeader.decoration! as BoxDecoration;
    expect(smallDeco.shape, BoxShape.circle);
    expect(smallDeco.color, isNull);
    expect((smallDeco.border! as Border).top.color, TapColors.dark.brand);

    // 一般成員維持實心圓。
    await tester.pumpWidget(_wrap(const MemberColorDot(size: 8, colorIndex: 2), dark: false));
    final memberBox = tester.widget<Container>(find.byType(Container));
    final memberDeco = memberBox.decoration! as BoxDecoration;
    expect(memberDeco.shape, BoxShape.circle);
    expect(memberDeco.color, memberPaletteLight[2]);
    expect(memberDeco.border, isNull);
  });

  testWidgets('已離開或無法識別席位的成員頭像使用說明灰，不借用現任成員色盤', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const TeamSeatAvatar(sessionId: 's-left', agent: 'codex', team: null, size: 22, colorIndex: 1, left: true),
        dark: false,
      ),
    );
    final box = tester.widget<Container>(find.byType(Container));
    final deco = box.decoration! as BoxDecoration;
    expect(deco.color, memberAvatarBackground(TapColors.light.mutedFg, surface: TapColors.light.surface, dark: false));
  });
}
