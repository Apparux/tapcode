// 網頁 CJK 可變字型驗收：比較真實 Inter 後備與直接 Noto 的四個字重，供 DPR 1／2 截圖逐像素量測。
import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextSelectionToolbarButton;
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'web_font_weight_refs.dart';

class WebFontWeights extends StatefulWidget {
  const WebFontWeights({super.key});

  @override
  State<WebFontWeights> createState() => _WebFontWeightsState();
}

class _WebFontWeightsState extends State<WebFontWeights> {
  final keys = <String, GlobalKey>{};
  Timer? timer;
  static const text = '中文永';
  bool loaded = false;

  @override
  void initState() {
    super.initState();
    loadReferences();
    timer = Timer.periodic(const Duration(seconds: 1), (_) => report());
  }

  Future<void> loadReferences() async {
    for (final entry in webFontWeightReferences.entries) {
      await (FontLoader(
        'Reference${entry.key}',
      )..addFont(Future.value(ByteData.sublistView(base64Decode(entry.value))))).load();
    }
    if (mounted) setState(() => loaded = true);
  }

  void report() {
    if (!mounted || !loaded) return;
    final rows = <Map<String, Object>>[];
    for (final entry in keys.entries) {
      final object = entry.value.currentContext?.findRenderObject();
      if (object is! RenderParagraph || !object.hasSize) continue;
      final origin = object.localToGlobal(Offset.zero);
      final boxes = object.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: 3));
      rows.add({
        'id': entry.key,
        'x': origin.dx,
        'y': origin.dy,
        'width': object.size.width,
        'height': object.size.height,
        'cjk': [
          for (final box in boxes)
            {
              'x': origin.dx + box.left,
              'y': origin.dy + box.top,
              'width': box.right - box.left,
              'height': box.bottom - box.top,
            },
        ],
      });
    }
    debugPrintSynchronously('WEB_FONT_WEIGHTS ${jsonEncode({'dpr': View.of(context).devicePixelRatio, 'rows': rows})}');
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: 'Inter', fontFamilyFallback: const ['NotoSansSC']),
    home: Material(
      color: const Color(0xffffffff),
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Inter + NotoSansSC / NotoSansSC / 同源静态字重',
                style: TextStyle(fontSize: 14, color: Color(0xff000000)),
              ),
              if (!loaded) const Text('正在载入字重参考…'),
              if (loaded)
                for (final size in [14.0, 32.0])
                  for (final weight in [FontWeight.w400, FontWeight.w500, FontWeight.w600, FontWeight.w700])
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Row(
                        children: [
                          for (final family in ['Inter', 'NotoSansSC', 'Reference${weight.value}'])
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SizedBox(
                                    height: 18,
                                    child: Text(
                                      '${size.toInt()} / ${weight.value}',
                                      style: const TextStyle(fontSize: 11, color: Color(0xff000000)),
                                    ),
                                  ),
                                  SizedBox(
                                    height: 48,
                                    child: RichText(
                                      key: keys.putIfAbsent('$family/${size.toInt()}/${weight.value}', GlobalKey.new),
                                      textDirection: TextDirection.ltr,
                                      text: TextSpan(
                                        text: text,
                                        style: TextStyle(
                                          fontFamily: family,
                                          fontFamilyFallback: const ['NotoSansSC'],
                                          fontSize: size,
                                          fontWeight: family.startsWith('Reference') ? FontWeight.w400 : weight,
                                          color: const Color(0xff000000),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
              // 使用官方控件本身，核對不繼承字型的選取工具列也能畫出中文。
              const Row(
                children: [
                  CupertinoTextSelectionToolbarButton.text(text: '复制'),
                  CupertinoTextSelectionToolbarButton.text(text: '全选'),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
