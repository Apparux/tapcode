// 命令補全列由既有會話與新會話首句共用；新會話選擇命令只填文字，不啟動 CLI。
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../logic/composer.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/form.dart' show hitOf;

class SlashSuggestionRows extends StatefulWidget {
  const SlashSuggestionRows({
    super.key,
    required this.commands,
    required this.picked,
    required this.px,
    required this.onPick,
  });

  final List<SlashCommand> commands;
  final int picked;
  final double px;
  final ValueChanged<SlashCommand> onPick;

  @override
  State<SlashSuggestionRows> createState() => _SlashSuggestionRowsState();
}

class _SlashSuggestionRowsState extends State<SlashSuggestionRows> {
  final _rowKeys = <int, GlobalKey>{};

  GlobalKey _keyFor(int index) => _rowKeys.putIfAbsent(index, GlobalKey.new);

  @override
  void didUpdateWidget(SlashSuggestionRows old) {
    super.didUpdateWidget(old);
    if (widget.commands.length < _rowKeys.length) {
      _rowKeys.removeWhere((index, _) => index >= widget.commands.length);
    }
    if (widget.commands.isNotEmpty && widget.picked != old.picked) {
      final selected = widget.picked.clamp(0, widget.commands.length - 1);
      final forward = widget.picked > old.picked;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final ctx = _rowKeys[selected]?.currentContext;
        if (ctx == null || Scrollable.maybeOf(ctx) == null) return;
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          alignmentPolicy: forward
              ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
              : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final colors = theme.colors;
    final dark = theme.dark;
    final selected = widget.picked.clamp(0, math.max(0, widget.commands.length - 1));
    final selectedBg = mix(colors.brand, dark ? 0.18 : 0.10, colors.panelBg, space: MixSpace.oklab);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, item) in widget.commands.indexed)
          Semantics(
            key: _keyFor(index),
            button: true,
            selected: index == selected,
            label: '${item.command} ${item.hint}',
            excludeSemantics: true,
            onTap: () => widget.onPick(item),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.onPick(item),
              child: Container(
                constraints: BoxConstraints(minHeight: hitOf(context)),
                padding: EdgeInsets.symmetric(horizontal: 10 * widget.px, vertical: 6 * widget.px),
                decoration: BoxDecoration(
                  color: index == selected ? selectedBg : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * widget.px),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  spacing: 12 * widget.px,
                  children: [
                    Flexible(
                      child: Text(
                        item.command,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(12.0714, height: 18, color: colors.brand),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        item.hint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.6071, height: 17.4, color: colors.mutedFg),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
