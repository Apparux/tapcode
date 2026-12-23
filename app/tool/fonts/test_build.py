"""字型子集保留上游提示與度量；測試使用合成字型，不需要網路或私有系統字型。"""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.t2CharStringPen import T2CharStringPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables.ttProgram import Program

SCRIPT = Path(__file__).with_name("build.py")
SPEC = importlib.util.spec_from_file_location("font_build", SCRIPT)
build = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(build)


def synthetic(cff=False):
    """同一個簡單輪廓帶上可辨識的提示，驗證取子集確實保留提示而非只驗檔案存在。"""
    font = FontBuilder(1000, isTTF=not cff)
    font.setupGlyphOrder([".notdef", "A"])
    font.setupCharacterMap({65: "A"})
    glyphs = {}
    for name in [".notdef", "A"]:
        pen = T2CharStringPen(600, None) if cff else TTGlyphPen(None)
        if name == "A":
            pen.moveTo((50, 0))
            pen.lineTo((300, 700))
            pen.lineTo((550, 0))
            pen.closePath()
        glyph = pen.getCharString() if cff else pen.glyph()
        if name == "A":
            if cff:
                glyph.program = [glyph.program[0], 20, 40, "hstem", *glyph.program[1:]]
            else:
                glyph.program = Program()
                glyph.program.fromAssembly(["PUSHB[ ]", "0", "MDAP[0]"])
        glyphs[name] = glyph
    if cff:
        font.setupCFF("HintProbe", {"FullName": "Hint Probe", "FamilyName": "Hint Probe", "Weight": "Regular"}, glyphs, {})
    else:
        font.setupGlyf(glyphs)
    font.setupHorizontalMetrics({name: (600, 50) for name in glyphs})
    font.setupHorizontalHeader(ascent=800, descent=-200)
    font.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    font.setupNameTable({"familyName": "Hint Probe", "styleName": "Regular", "psName": "HintProbe"})
    font.setupPost()
    buffer = io.BytesIO()
    font.save(buffer)
    return buffer.getvalue()


class SubsetTests(unittest.TestCase):
    def test_hinting_and_format_preserved_without_changing_metrics(self):
        for cff in [False, True]:
            with self.subTest(cff=cff), tempfile.TemporaryDirectory() as tmp:
                data = synthetic(cff)
                source = TTFont(io.BytesIO(data))
                with patch.object(build, "OUT", Path(tmp)), patch.dict(build.FAMILIES, {"Probe": {}}):
                    path, count = build.build("Probe", data, {65}, 400)
                self.assertEqual(path.suffix, ".otf" if cff else ".ttf")
                self.assertEqual(count, 1)
                result = TTFont(path)
                self.assertEqual(build.vertical_metrics(result), build.vertical_metrics(source))
                self.assertEqual(result["hmtx"][result.getBestCmap()[65]], (600, 50))
                if cff:
                    charstring = result["CFF "].cff.topDictIndex[0].CharStrings[result.getBestCmap()[65]]
                    charstring.decompile()
                    self.assertIn("hstem", charstring.program)
                else:
                    self.assertEqual(result["glyf"][result.getBestCmap()[65]].program.getBytecode(), source["glyf"]["A"].program.getBytecode())

    def test_weight_sources_allow_static_and_variable_in_the_same_family(self):
        family = build.FAMILIES["NotoSansSC"]
        for weight in [400, 500, 700]:
            url, checksum = build.source_for(family, weight)
            self.assertIn(build.NOTO_CJK, url)
            self.assertTrue(url.endswith(".otf"))
            self.assertEqual(len(checksum), 64)
        url, checksum = build.source_for(family, 600)
        self.assertIn("google/fonts/", url)
        self.assertEqual(checksum, "a3041811a78c361b1de50f953c805e0244951c21c5bd412f7232ef0d899af0da")

    def test_inter_each_weight_selects_its_own_release_member(self):
        family = build.FAMILIES["Inter"]
        for weight in family["weights"]:
            member = family["members"][weight]
            self.assertTrue(member.startswith("extras/ttf/Inter-"))
            self.assertTrue(member.endswith(".ttf"))
            self.assertEqual(build.source_for(family, weight), (family["url"], family["sha256"]))


class BundledAssetsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.report = json.loads((build.OUT / "fonts.json").read_text())

    def test_asset_sha_and_size_match_the_manifest(self):
        for name, family in self.report["fonts"].items():
            for filename, facts in family["files"].items():
                with self.subTest(font=filename):
                    path = build.folder(name) / filename
                    data = path.read_bytes()
                    self.assertEqual(hashlib.sha256(data).hexdigest(), facts["sha256"])
                    self.assertEqual(len(data), facts["bytes"])
                    self.assertEqual(len(TTFont(path).getBestCmap()), facts["chars"])

    def test_noto_weight_format_coverage_and_vertical_metrics(self):
        family = self.report["fonts"]["NotoSansSC"]
        cmaps = []
        for weight in [400, 500, 600, 700]:
            with self.subTest(weight=weight):
                extension = "ttf" if weight == 600 else "otf"
                font = TTFont(build.OUT / f"NotoSansSC-{weight}.{extension}")
                self.assertEqual(font["OS/2"].usWeightClass, weight)
                self.assertEqual(build.vertical_metrics(font), {
                    "hhea": (1.16, -0.288, 0.0), "typo": (0.88, -0.12, 0.0),
                    "win": (1.16, 0.288), "useTypo": False,
                })
                cmaps.append(font.getBestCmap())
                self.assertGreater(len(cmaps[-1]), 9000)
                self.assertTrue(set(map(ord, "设置会话工作目录中英文")) <= set(cmaps[-1]))
                source = family["sources"][str(weight)]
                self.assertEqual(source["weight"], weight)
                self.assertEqual((source["url"], source["sha256"]), build.source_for(build.FAMILIES["NotoSansSC"], weight))
                if weight != 600:
                    charstring = font["CFF "].cff.topDictIndex[0].CharStrings[cmaps[-1][ord("中")]]
                    charstring.decompile()
                    self.assertTrue(any(op in charstring.program for op in ["hstem", "hstemhm", "hintmask", "vstem"]))
        # 混合來源可能對新加入的生僻字有不同覆蓋；靜態 CFF 至少必須覆蓋精確 600 的所有字。
        self.assertTrue(all(set(cmaps[2]) <= set(cmap) for index, cmap in enumerate(cmaps) if index != 2))

    def test_truetype_instructions_are_present(self):
        for name in ["Inter", "IBMPlexSans", "IBMPlexMono"]:
            with self.subTest(family=name):
                font = TTFont(build.folder(name) / f"{name}-400.ttf")
                self.assertTrue({"fpgm", "prep", "cvt "} <= set(font.keys()))
                glyphs = font["glyf"]
                self.assertTrue(any(hasattr(glyphs[glyph], "program") and len(glyphs[glyph].program.getBytecode()) for glyph in font.getGlyphOrder()))


if __name__ == "__main__":
    unittest.main()
