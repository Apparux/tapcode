// 文字清晰度比對：同一字型、最終字級與位置，分別直接排版及經正式 UiScale 繪製。
// flutter build web --target tool/preview/text_clarity.dart --no-web-resources-cdn
// ?font=Inter|NotoSansSC&size=14&dark=1；同源 probe-fonts/<previous|candidate>-<字族>-<粗細>.font 提供對照檔。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/ui/ui_scale.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final query = Uri.base.queryParameters;
  final family = query['font'] ?? 'NotoSansSC';
  for (final variant in ['previous', 'candidate']) {
    for (final weight in [400, 500, 600, 700]) {
      final response = await http.get(Uri.base.resolve('probe-fonts/$variant-$family-$weight.font'));
      if (response.statusCode != 200) throw StateError('字型比對檔不存在：$variant-$family-$weight');
      // FontLoader 依字型本身的粗細資訊登記，保留正式設定的 400 至 700。
      await (FontLoader(variant)..addFont(Future.value(ByteData.sublistView(response.bodyBytes)))).load();
    }
  }
  runApp(_Specimen(family: family, size: int.tryParse(query['size'] ?? '') ?? 14, dark: query['dark'] == '1'));
}

class _Specimen extends StatelessWidget {
  const _Specimen({required this.family, required this.size, required this.dark});

  final String family;
  final int size;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final foreground = dark ? const Color(0xffededf1) : const Color(0xff202027);
    final scale = size / 13;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: ColoredBox(
        color: dark ? const Color(0xff0e0e13) : Colors.white,
        child: DefaultTextStyle(
          style: TextStyle(color: foreground, fontFamily: 'Inter', fontSize: 14, decoration: TextDecoration.none),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 44,
                child: Center(child: Text('$family · $size · DPR ${View.of(context).devicePixelRatio}')),
              ),
              for (final font in ['previous', 'candidate'])
                Expanded(
                  child: Column(
                    children: [
                      SizedBox(height: 20, child: Text('$font · direct / UiScale')),
                      Expanded(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(child: _lines(font, scale)),
                            Expanded(
                              child: UiScale(touch: false, size: size, child: _lines(font, 1)),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _lines(String font, double scale) => Padding(
    padding: EdgeInsets.all(16 * scale),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final weight in [FontWeight.w400, FontWeight.w500, FontWeight.w600, FontWeight.w700])
          for (final size in [11.0, 13.0, 15.0])
            SizedBox(
              height: 24 * scale,
              child: Align(
                alignment: Alignment.topLeft,
                child: Text(
                  family == 'Inter' ? 'Settings Workspace Approval Il1O0 012345' : '设置 工作目录 供应商 Aa09，继续输入',
                  maxLines: 1,
                  style: TextStyle(
                    fontFamily: font,
                    fontFamilyFallback: const ['Inter', 'NotoSansSC'],
                    fontSize: size * scale,
                    fontWeight: weight,
                    height: 1.5,
                  ),
                ),
              ),
            ),
      ],
    ),
  );
}
