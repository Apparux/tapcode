// 搬自 web/src/optionSlider.test.ts：同一批案例、同樣的預期值（網頁端傳回的字串 'close'、'pick' 在這裡是 SliderLeave）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/option_slider.dart';

final options = [
  'auto',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
].map((value) => OptionItem(value: value, label: value)).toList();

void main() {
  group('像素滑桿', () {
    test('「默认」放在滑桿外面，現在的值在第幾格', () {
      final (:levels, :reset, :index) = sliderLevels(options, 'high', 'auto');
      expect(levels.map((option) => option.value), ['low', 'medium', 'high', 'xhigh', 'max']);
      expect(reset?.value, 'auto');
      expect(index, 2);
      expect(sliderLevels(options, 'auto', 'auto').index, -1);
      expect(sliderLevels(options, 'max').levels, hasLength(6));
    });

    test('點在哪裡算最近的那一格，超出的算到兩端', () {
      expect(sliderStep(0, 5), 0);
      expect(sliderStep(0.12, 5), 0);
      expect(sliderStep(0.13, 5), 1);
      expect(sliderStep(0.5, 5), 2);
      expect(sliderStep(1, 5), 4);
      expect(sliderStep(1.4, 5), 4);
      expect(sliderStep(-0.3, 5), 0);
      expect(sliderStep(double.nan, 5), 0);
      expect(sliderStep(0.7, 1), 0);
    });

    test('挑了別的一級才算要換；CLI 選單裡還沒在用的那一級，挑它也算', () {
      expect(sliderChanged(null, 'high'), isFalse);
      expect(sliderChanged('high', 'high'), isFalse);
      expect(sliderChanged('xhigh', 'high'), isTrue);
      expect(sliderChanged('auto', 'high'), isTrue);
      expect(sliderChanged(null, '3', false), isTrue);
      expect(sliderChanged(null, null, false), isFalse);
    });

    test('點了外面：沒換就關，不用確認的照挑的換，要確認的（按了確認鍵才換）就是不換', () {
      expect(sliderLeave(false, true), SliderLeave.close);
      expect(sliderLeave(false, false), SliderLeave.close);
      expect(sliderLeave(true, false), SliderLeave.pick);
      expect(sliderLeave(true, true), SliderLeave.close);
    });
  });
}
