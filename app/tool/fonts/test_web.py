"""網頁不預載原生大字型；西文全量無損壓縮，中文四字重精簡為介面與高頻核心 WOFF2 且保留完整逐字形筆畫提示。"""
import re
import unittest
from pathlib import Path

from fontTools.ttLib import TTFont

from web_profile import manifest
from web_fonts import ROOT, LATIN, CJK, ui_code_chars


class WebFontsTest(unittest.TestCase):
    def test_profile(self):
        source = (Path(__file__).resolve().parents[2] / 'pubspec.yaml').read_text()
        web = manifest(source)
        self.assertNotIn('    - assets/fonts/extra/', web)
        self.assertNotIn('.otf', web)
        self.assertNotIn('.ttf', web)
        self.assertNotIn('NotoSansSC-variable', web)
        assets = re.findall(r'asset: (.+\.woff2)', web)
        self.assertEqual(len(set(assets)), 9)
        self.assertIn('family: Roboto\n      fonts:\n        - asset: assets/fonts/web/NotoSansSC-400.woff2', web)
        self.assertIn('cupertino_icons:', web)
        self.assertIn('weight: 500', web)
        self.assertIn('weight: 600', web)
        self.assertIn('weight: 700', web)
        self.assertEqual(source, (Path(__file__).resolve().parents[2] / 'pubspec.yaml').read_text())

    def test_latin_lossless(self):
        for filename in LATIN:
            with self.subTest(font=filename):
                original = TTFont(ROOT / filename)
                compressed = TTFont(ROOT / 'web' / (Path(filename).stem + '.woff2'))
                self.assertEqual(original.getBestCmap(), compressed.getBestCmap())
                self.assertEqual(original['hmtx'].metrics, compressed['hmtx'].metrics)
                self.assertEqual(original['OS/2'].usWeightClass, compressed['OS/2'].usWeightClass)
                for table in ['hhea', 'OS/2', 'cvt ', 'fpgm', 'prep', 'fvar']:
                    if table in original:
                        self.assertEqual(original.getTableData(table), compressed.getTableData(table), table)
                original.close()
                compressed.close()

    def test_cjk_subset_budget_and_glyph_hints(self):
        # 400、500、700 必須保留 CFF1 逐字形 hstem/vstem/hintmask 與真實 StdHW/StdVW，不能退化回無逐字形提示的 CFF2；
        # 同時四個字重合計體積控制在 1.8 MB 以內，避免首屏下載十幾 MB。
        self.assertFalse((ROOT / 'web/NotoSansSC-variable.woff2').exists())
        required = ui_code_chars()
        total_bytes = 0
        for filename in CJK:
            path = ROOT / 'web' / (Path(filename).stem + '.woff2')
            total_bytes += path.stat().st_size
            original = TTFont(ROOT / filename)
            font = TTFont(path)
            orig_cmap = original.getBestCmap()
            web_cmap = font.getBestCmap()
            # 原生字型裡有的每個介面字元都必須保留在網頁核心子集中。
            expected_ui = required & set(orig_cmap.keys())
            self.assertTrue(expected_ui.issubset(web_cmap.keys()), f'{path.name} 缺少介面字元')
            # 保留字元的字寬與垂直度量與原生完全一致。
            self.assertEqual(original['OS/2'].usWeightClass, font['OS/2'].usWeightClass)
            self.assertEqual(original['hhea'].ascent, font['hhea'].ascent)
            self.assertEqual(original['hhea'].descent, font['hhea'].descent)
            for ch in '复制全选中文永工作了':
                self.assertEqual(
                    original['hmtx'][orig_cmap[ord(ch)]],
                    font['hmtx'][web_cmap[ord(ch)]],
                    f'{path.name} 字元 {ch} 字寬不符',
                )
            if filename.endswith('.otf'):
                self.assertIn('CFF ', font)
                top = font['CFF '].cff.topDictIndex[0]
                cs = top.CharStrings
                for char in '工作了永':
                    charstr = cs[web_cmap[ord(char)]]
                    charstr.decompile()
                    hints = [op for op in charstr.program if isinstance(op, str) and ('stem' in op or 'hint' in op)]
                    self.assertTrue(hints, f'{path.name} 字形 {char} 缺少筆畫提示指令')
                priv = top.FDArray[0].Private
                self.assertGreater(getattr(priv, 'StdHW', 0), 50)
                self.assertGreater(getattr(priv, 'StdVW', 0), 50)
            else:
                self.assertEqual(font['OS/2'].usWeightClass, 600)
                self.assertIn('prep', font)
            original.close()
            font.close()
        self.assertLess(total_bytes, 1_800_000, f'網頁中文字型總計過大：{total_bytes} bytes')


if __name__ == '__main__':
    unittest.main()
