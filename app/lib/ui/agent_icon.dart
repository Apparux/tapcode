// 會話所用 CLI 的圖示。對應 web/src/AgentIcon.tsx：接好的 CLI 照它適配器裡的圖示畫（lib/cli/），終端是
// lucide 的 square-terminal，加進來的 CLI（Gemini CLI、OpenCode…）是圓角方框裡寫名稱的第一個字。
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../logic/agent_kinds.dart';
import '../theme/theme.dart';
import 'icon.dart';

class AgentIcon extends StatelessWidget {
  const AgentIcon(this.agent, {super.key, this.size = 15, this.name});

  final String agent;
  final double size;

  /// 加進來的 CLI 的名稱（後端 /info 的 CLI 清單）；沒有時寫 ID 的第一個字。
  final String? name;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final cli = cliOf(agent);
    if (cli != null) {
      final mark = cli.mark;
      if (mark.asset case final asset?) {
        final px = (size * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 512);
        return Semantics(
          label: cli.name,
          child: Image.asset(
            asset,
            width: size,
            height: size,
            cacheWidth: px,
            cacheHeight: px,
            filterQuality: FilterQuality.medium,
          ),
        );
      }
      final gradient = mark.gradient;
      final rule = mark.evenOdd ? ' fill-rule="evenodd" clip-rule="evenodd"' : '';
      final svg = gradient == null
          ? '<svg xmlns="http://www.w3.org/2000/svg" viewBox="${mark.viewBox}"><path d="${mark.path}" fill="${mark.fill}"$rule/></svg>'
          : '<svg xmlns="http://www.w3.org/2000/svg" viewBox="${mark.viewBox}"><defs><linearGradient id="g" '
                'gradientUnits="userSpaceOnUse" x1="${gradient.from[0]}" y1="${gradient.from[1]}" x2="${gradient.to[0]}" '
                'y2="${gradient.to[1]}">${gradient.stops.map((stop) => '<stop offset="${stop.$1}" stop-color="${stop.$2}"/>').join()}'
                '</linearGradient></defs><path d="${mark.path}" fill="url(#g)"$rule/></svg>';
      return Semantics(
        label: cli.name,
        child: SvgPicture.string(svg, width: size, height: size),
      );
    }
    if (!isShell(agent)) {
      final label = (name ?? agent).trim();
      final letter = label.isEmpty ? '?' : String.fromCharCode(label.runes.first).toUpperCase();
      // 方框是 SVG；字另外疊上去（flutter_svg 不畫 <text>）。字級照網頁端：24 的格子裡 11.5、粗體。
      return Semantics(
        label: label,
        excludeSemantics: true,
        child: SizedBox(
          width: size,
          height: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              SvgPicture.string(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect x="2.75" y="2.75" width="18.5" '
                'height="18.5" rx="5" fill="none" stroke="currentColor" stroke-width="1.75"/></svg>',
                width: size,
                height: size,
                theme: SvgTheme(currentColor: c.fg2),
              ),
              Text(
                letter,
                style: TapText.sans(size * 11.5 / 24, height: size * 11.5 / 24, weight: FontWeight.w700, color: c.fg2),
              ),
            ],
          ),
        ),
      );
    }
    return Semantics(
      label: '终端',
      child: TapIconView(TapIcon.squareTerminal, size: size, color: c.fg2),
    );
  }
}
