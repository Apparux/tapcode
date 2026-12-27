// 團隊成員固定顏色純函式測試。
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/member_color.dart';
import 'package:tap_code/theme/builtin_themes.dart';
import 'package:tap_code/theme/theme.dart';

/// 計算兩色在 CIELAB 空間的 CIEDE2000 色差（ΔE00）。
double _deltaE2000(Color c1, Color c2) {
  (double, double, double) toLab(Color c) {
    double lin(double ch) => ch <= 0.04045 ? ch / 12.92 : math.pow((ch + 0.055) / 1.055, 2.4).toDouble();
    final r = lin(c.r);
    final g = lin(c.g);
    final b = lin(c.b);
    final x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047;
    final y = (0.2126729 * r + 0.7151522 * g + 0.0721750 * b) / 1.00000;
    final z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883;
    double f(double t) => t > 0.008856 ? math.pow(t, 1 / 3).toDouble() : 7.787 * t + 16 / 116;
    final fx = f(x);
    final fy = f(y);
    final fz = f(z);
    return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz));
  }

  final (l1, a1, b1) = toLab(c1);
  final (l2, a2, b2) = toLab(c2);
  final avgL = (l1 + l2) / 2;
  final ch1 = math.sqrt(a1 * a1 + b1 * b1);
  final ch2 = math.sqrt(a2 * a2 + b2 * b2);
  final avgC = (ch1 + ch2) / 2;
  final avgC7 = math.pow(avgC, 7).toDouble();
  final g = 0.5 * (1 - math.sqrt(avgC7 / (avgC7 + math.pow(25, 7))));
  final a1p = (1 + g) * a1;
  final a2p = (1 + g) * a2;
  final c1p = math.sqrt(a1p * a1p + b1 * b1);
  final c2p = math.sqrt(a2p * a2p + b2 * b2);
  final avgCp = (c1p + c2p) / 2;
  final h1p = (math.atan2(b1, a1p) * 180 / math.pi) % 360;
  final h2p = (math.atan2(b2, a2p) * 180 / math.pi) % 360;
  final dLp = l2 - l1;
  final dCp = c2p - c1p;
  double dhp;
  if (c1p * c2p == 0) {
    dhp = 0;
  } else if ((h2p - h1p).abs() <= 180) {
    dhp = h2p - h1p;
  } else if (h2p - h1p > 180) {
    dhp = h2p - h1p - 360;
  } else {
    dhp = h2p - h1p + 360;
  }
  final dHp = 2 * math.sqrt(c1p * c2p) * math.sin(dhp * math.pi / 360);
  double avgHp;
  if (c1p * c2p == 0) {
    avgHp = h1p + h2p;
  } else if ((h1p - h2p).abs() <= 180) {
    avgHp = (h1p + h2p) / 2;
  } else if (h1p + h2p < 360) {
    avgHp = (h1p + h2p + 360) / 2;
  } else {
    avgHp = (h1p + h2p - 360) / 2;
  }
  final t =
      1 -
      0.17 * math.cos((avgHp - 30) * math.pi / 180) +
      0.24 * math.cos((2 * avgHp) * math.pi / 180) +
      0.32 * math.cos((3 * avgHp + 6) * math.pi / 180) -
      0.20 * math.cos((4 * avgHp - 63) * math.pi / 180);
  final dRo = 30 * math.exp(-math.pow((avgHp - 275) / 25, 2));
  final avgCp7 = math.pow(avgCp, 7).toDouble();
  final rc = 2 * math.sqrt(avgCp7 / (avgCp7 + math.pow(25, 7)));
  final sl = 1 + (0.015 * math.pow(avgL - 50, 2)) / math.sqrt(20 + math.pow(avgL - 50, 2));
  final sc = 1 + 0.045 * avgCp;
  final sh = 1 + 0.015 * avgCp * t;
  final rt = -math.sin(2 * dRo * math.pi / 180) * rc;
  return math.sqrt(
    math.pow(dLp / sl, 2) + math.pow(dCp / sc, 2) + math.pow(dHp / sh, 2) + rt * (dCp / sc) * (dHp / sh),
  );
}

Color _parseHex(String hex) {
  final clean = hex.replaceFirst('#', '');
  return Color(0xFF000000 | int.parse(clean, radix: 16));
}

void main() {
  group('memberPalette 與 memberColorAt', () {
    test('淺色與深色各固定 8 色且順序與規格逐一相符', () {
      expect(memberPaletteLight, const [
        Color(0xFF257DE0),
        Color(0xFFEE7FAC),
        Color(0xFFB671F9),
        Color(0xFF00A585),
        Color(0xFFE0641F),
        Color(0xFFA6409A),
        Color(0xFF4D8A00),
        Color(0xFF0089AD),
      ]);
      expect(memberPaletteDark, const [
        Color(0xFF338CED),
        Color(0xFFE8619B),
        Color(0xFF7A45D0),
        Color(0xFF00A888),
        Color(0xFFE76624),
        Color(0xFFB659AB),
        Color(0xFF6AA322),
        Color(0xFF0F9DC4),
      ]);
      for (var i = 0; i < memberColorCount; i++) {
        expect(memberColorAt(i, dark: false), memberPaletteLight[i]);
        expect(memberColorAt(i, dark: true), memberPaletteDark[i]);
      }
    });

    test('超出範圍或負數色號以模 8 安全回繞', () {
      expect(normalizeMemberColorIndex(8), 0);
      expect(normalizeMemberColorIndex(11), 3);
      expect(normalizeMemberColorIndex(-1), 7);
      expect(memberColorAt(9, dark: false), memberPaletteLight[1]);
      expect(memberColorAt(-2, dark: true), memberPaletteDark[6]);
    });
  });

  group('memberColor 與舊版退回順序', () {
    const brand = Color(0xFFD97757);

    test('統籌固定使用品牌色，不佔用 8 色編號', () {
      expect(resolveMemberColorIndex(colorIndex: 2, isLeader: true, fallbackOrder: 1), isNull);
      expect(memberColor(colorIndex: 2, isLeader: true, dark: false, brandColor: brand), brand);
      expect(memberColor(isLeader: true, fallbackOrder: 4, dark: true, brandColor: brand), brand);
    });

    test('一般成員優先使用後端 colorIndex，缺失時依 fallbackOrder 取號', () {
      expect(memberColor(colorIndex: 5, fallbackOrder: 1, dark: false, brandColor: brand), memberPaletteLight[5]);
      expect(memberColor(colorIndex: null, fallbackOrder: 3, dark: true, brandColor: brand), memberPaletteDark[3]);
      expect(memberColor(colorIndex: null, fallbackOrder: null, dark: false, brandColor: brand), memberPaletteLight[0]);
    });

    test('memberColorIndicesOf 排除統籌、保留既有 colorIndex，舊版依非統籌順序取號', () {
      final legacy = [
        (id: 'lead', leader: true, color: null),
        (id: 'm1', leader: false, color: null),
        (id: 'm2', leader: false, color: null),
        (id: 'acting', leader: true, color: null),
        (id: 'm3', leader: false, color: null),
      ];
      expect(
        memberColorIndicesOf(legacy, idOf: (m) => m.id, isLeaderOf: (m) => m.leader, colorIndexOf: (m) => m.color),
        {'m1': 0, 'm2': 1, 'm3': 2},
      );

      final modern = [
        (id: 'lead', leader: true, color: null),
        (id: 'm1', leader: false, color: 6),
        (id: 'm2', leader: false, color: 2),
      ];
      expect(
        memberColorIndicesOf(modern, idOf: (m) => m.id, isLeaderOf: (m) => m.leader, colorIndexOf: (m) => m.color),
        {'m1': 6, 'm2': 2},
      );
    });
  });

  group('背景混色公式', () {
    test('頭像底色為成員色 16%（深色 24%）混合表面色；時段底色為 22%（深色 32%）', () {
      const member = Color(0xFF257DE0);
      const surfaceLight = Color(0xFFFFFFFF);
      const surfaceDark = Color(0xFF141413);
      expect(
        memberAvatarBackground(member, surface: surfaceLight, dark: false),
        Color.lerp(surfaceLight, member, 0.16),
      );
      expect(memberAvatarBackground(member, surface: surfaceDark, dark: true), Color.lerp(surfaceDark, member, 0.24));
      expect(
        memberSegmentBackground(member, surface: surfaceLight, dark: false),
        Color.lerp(surfaceLight, member, 0.22),
      );
      expect(memberSegmentBackground(member, surface: surfaceDark, dark: true), Color.lerp(surfaceDark, member, 0.32));
    });
  });

  group('官方主題品牌色與八色色差下限', () {
    test('經典與 Claude 內建主題深淺品牌色與八色保持足夠色差，且第 3 色在全部官方主題均高於門檻', () {
      // 內建經典主題（紫）與預設 Claude 主題（陶土橘）深淺品牌色。
      final claudeVariants = builtinClaudeRaw['variants']! as Map<String, dynamic>;
      final claudeLight = _parseHex(((claudeVariants['light']! as Map)['tokens']! as Map)['--brand']! as String);
      final claudeDark = _parseHex(((claudeVariants['dark']! as Map)['tokens']! as Map)['--brand']! as String);

      for (var i = 0; i < memberColorCount; i++) {
        expect(
          _deltaE2000(TapColors.light.brand, memberPaletteLight[i]),
          greaterThanOrEqualTo(14.0),
          reason: '經典淺色品牌與第 $i 色色差過小',
        );
        expect(
          _deltaE2000(TapColors.dark.brand, memberPaletteDark[i]),
          greaterThanOrEqualTo(14.0),
          reason: '經典深色品牌與第 $i 色色差過小',
        );
        expect(
          _deltaE2000(claudeLight, memberPaletteLight[i]),
          greaterThanOrEqualTo(8.0),
          reason: 'Claude 淺色品牌與第 $i 色色差過小',
        );
        expect(
          _deltaE2000(claudeDark, memberPaletteDark[i]),
          greaterThanOrEqualTo(8.0),
          reason: 'Claude 深色品牌與第 $i 色色差過小',
        );
      }

      // 若本機倉庫存在 themes/default，驗證所有官方主題品牌色與第 3 色（紫調）深淺均明顯區隔。
      final themesDir = Directory('../themes/default');
      if (themesDir.existsSync()) {
        for (final entry in themesDir.listSync().whereType<Directory>()) {
          final manifest = File('${entry.path}/theme.json');
          if (!manifest.existsSync()) continue;
          final data = jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>;
          final variants = data['variants'] as Map<String, dynamic>?;
          if (variants == null) continue;
          for (final mode in ['light', 'dark']) {
            final tokens = (variants[mode] as Map<String, dynamic>?)?['tokens'] as Map<String, dynamic>?;
            final brandHex = tokens?['--brand'] as String?;
            if (brandHex == null || !brandHex.startsWith('#')) continue;
            final brand = _parseHex(brandHex);
            final color3 = mode == 'dark' ? memberPaletteDark[2] : memberPaletteLight[2];
            expect(
              _deltaE2000(brand, color3),
              greaterThanOrEqualTo(15.0),
              reason: '官方主題 ${data['id']} ($mode) 品牌色與成員第 3 色色差過小',
            );
          }
        }
      }
    });
  });
}
