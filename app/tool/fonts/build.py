#!/usr/bin/env python3
"""產生 Flutter 用戶端字型（app/assets/fonts/）：清單與來源由本檔 FAMILIES 獨立維護。

為什麼打包：Flutter 網頁版畫在 canvas 上無法直接依賴系統字型，因此打包可重建的開源字型與清單內的西文字體，
讓網頁版、iOS、macOS 外觀一致。
選了哪一種畫面就照哪一種畫。換字型、補字、改粗細都只改這個檔，再重跑：

    python3 app/tool/fonts/build.py              # 全部（需安裝 fonttools，例如 apt install python3-fonttools）
    python3 app/tool/fonts/build.py Geist ...    # 只重做這幾套（其他的檔與 fonts.json 裡的紀錄照舊）

- 原始字型從 google/fonts、notofonts/noto-cjk 的固定提交下載（Maple Mono 從它自己的發佈下載），都是 OFL，照 SHA-256 核對，
  快取在 ~/.cache/tap-code-fonts。
- 可變字型先固定成各個粗細的靜態檔（Flutter 照 fontWeight 挑檔，不必每處設 FontVariation；子節點只改 fontWeight
  的樣式也對），再取子集。Inter 取官方 4.1 發佈包的 hinted 靜態 TTF；粗細照網頁端載入的，Inter、Geist、
  JetBrains Mono、Geist Mono、Fira Code 做 400–700；網頁端只載幾種粗細的（IBM Plex Sans 400–600、IBM Plex Mono 與 Maple Mono 400 與 600）
  照它，其他的粗細由 Flutter 照 CSS 的規則挑最接近的（跟瀏覽器一樣）。
- 西文的字：拉丁字母、標點與常用符號。中文的字：GB2312 全部、Big5 常用字（使用者常寫繁體）、App 介面裡出現的
  每一個字、常用的標點與符號。子集外的字（生僻字、表情符號）網頁版照舊經後端代下載的後備字型補上，App 交給系統。
- 內文用的西文字型（Inter、Geist、IBM Plex Sans）的上下高度照思源黑體設（見 match_metrics）；等寬字型照原樣，
  它們的上下高度與字寬寫進 lib/theme/font_data.dart（終端照它算一格多大）。
- 中文 400、500、700 使用 Noto CJK 2.004 的靜態 CFF OTF，保留原有的筆畫提示；上游沒有 600 的靜態檔，
  600 仍由原本的 Google 可變 TTF 固定成精確字重，不能改用 700 冒充。這份 TTF 原始來源沒有字形提示。
- 產出：<字族>-<粗細>.ttf 或 .otf、授權（<字族>-OFL.txt）、fonts.json（逐字重來源、字數、雜湊）與 lib/theme/font_data.dart。
  Inter 與思源黑體（預設的內文字）列在 pubspec.yaml 的 fonts 段，改了粗細要一起改；其他的放 extra/、標 lazy，
  用到時才由 App 載入（lib/theme/fonts.dart；Flutter 網頁版一開就下載 fonts 段的每一個檔）。舊的檔（不再產生的
  粗細）自己刪掉。
- Inconsolata（assets/fonts/Inconsolata.ttf）是原本就打包的可變字型，不由這裡產生，只讀它的上下高度與字寬。
"""

import hashlib
import io
import json
import sys
import urllib.request
import zipfile
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

HERE = Path(__file__).resolve().parent
APP = HERE.parent.parent
OUT = APP / "assets" / "fonts"
DART = APP / "lib" / "theme" / "font_data.dart"
CACHE = Path.home() / ".cache" / "tap-code-fonts"

GF = "https://raw.githubusercontent.com/google/fonts/{commit}/ofl/{path}"
# 額外西文字型來源提交。
GF_2611 = "3e5667764ccfea32ce0c3d58a3a4756de890adc1"
# Noto CJK 的 Sans2.004 標籤固定到提交；同一版靜態 CFF 保留 Google 可變 TTF 沒有的筆畫提示。
NOTO_CJK = "523d033d6cb47f4a80c58a35753646f5c3608a78"


def gf(commit, path):
    return GF.format(commit=commit, path=path)


# 每一套字型：來源（url、sha256；zip 的給 member）、授權、固定的軸、粗細、取哪些字、是不是等寬、上下高度要不要照
# 思源黑體。static 可為全部或部分字重指定獨立來源；沒有指定的仍取 url 的可變字型。
FAMILIES = {
    "Inter": {
        "url": "https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip",
        "sha256": "9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e",
        # 官方發佈包內的靜態 TTF 保留格線提示；Google 的可變 TTF 沒有字形提示，不能只改 subset 選項補回。
        "members": {400: "extras/ttf/Inter-Regular.ttf", 500: "extras/ttf/Inter-Medium.ttf",
                    600: "extras/ttf/Inter-SemiBold.ttf", 700: "extras/ttf/Inter-Bold.ttf"},
        "license_member": "LICENSE.txt",
        # 介面用到的粗細（lib/ 裡的 FontWeight.w400–w700；w900 由 Flutter 挑最接近的 700）。
        "weights": [400, 500, 600, 700],
        "chars": "latin",
        "match": True,
    },
    "NotoSansSC": {
        "url": gf("a85815a42757630ce188fdad368c2dfc444d4773", "notosanssc/NotoSansSC%5Bwght%5D.ttf"),
        "sha256": "a3041811a78c361b1de50f953c805e0244951c21c5bd412f7232ef0d899af0da",
        "static": {
            400: (f"https://raw.githubusercontent.com/notofonts/noto-cjk/{NOTO_CJK}/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Regular.otf",
                  "2c76254f6fc379fddfce0a7e84fb5385bb135d3e399294f6eeb6680d0365b74b"),
            500: (f"https://raw.githubusercontent.com/notofonts/noto-cjk/{NOTO_CJK}/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Medium.otf",
                  "ca094f6b0001fb048ca39ddd797a0cdb0179e1e55c6561e111c49c3e6a61d7b7"),
            700: (f"https://raw.githubusercontent.com/notofonts/noto-cjk/{NOTO_CJK}/Sans/OTF/SimplifiedChinese/NotoSansCJKsc-Bold.otf",
                  "b5f0d1a190a7f9b43c310a8850630af12553df32c4c050543f9059732d9b4c0a"),
        },
        "license": f"https://raw.githubusercontent.com/notofonts/noto-cjk/{NOTO_CJK}/LICENSE",
        # 混合來源的兩份 OFL 都保留：Google 可變字型另外列有 Adobe 的 Reserved Font Name。
        "additional_licenses": [gf("a85815a42757630ce188fdad368c2dfc444d4773", "notosanssc/OFL.txt")],
        # CFF 與 TTF 在同一個字族內照字重選擇，格式不影響字重對應。
        "weights": [400, 500, 600, 700],
        "chars": "cjk",
    },
    "Geist": {
        "url": gf(GF_2611, "geist/Geist%5Bwght%5D.ttf"),
        "sha256": "73894e0448cae90a92b6c2f8732b7bb9acb7b94c418bff559dad4a18e1de9659",
        "license": gf(GF_2611, "geist/OFL.txt"),
        "weights": [400, 500, 600, 700],
        "chars": "latin",
        "match": True,
        "lazy": True,
    },
    "IBMPlexSans": {
        "url": gf(GF_2611, "ibmplexsans/IBMPlexSans%5Bwdth%2Cwght%5D.ttf"),
        "sha256": "3b031aa4216174205bd8471f88a49b91f093169e9e87bd5262242bc5967fe2e3",
        "license": gf(GF_2611, "ibmplexsans/OFL.txt"),
        # 寬度固定在正常寬（網頁端 fontsource 的靜態檔也是）。
        "axes": {"wdth": 100},
        "weights": [400, 500, 600],
        "chars": "latin",
        "match": True,
        "lazy": True,
    },
    "JetBrainsMono": {
        "url": gf(GF_2611, "jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf"),
        "sha256": "48715a42ec242c21e9f02692891e147d022299a52e48d5e413e1a942193ffeda",
        "license": gf(GF_2611, "jetbrainsmono/OFL.txt"),
        "weights": [400, 500, 600, 700],
        "chars": "mono",
        "mono": True,
        "lazy": True,
    },
    "GeistMono": {
        "url": gf(GF_2611, "geistmono/GeistMono%5Bwght%5D.ttf"),
        "sha256": "d00e590b8eb3a59acc329b2d044fd143ae935090b7da33199ebee27cc7de8196",
        "license": gf(GF_2611, "geistmono/OFL.txt"),
        "weights": [400, 500, 600, 700],
        "chars": "mono",
        "mono": True,
        "lazy": True,
    },
    "FiraCode": {
        "url": gf(GF_2611, "firacode/FiraCode%5Bwght%5D.ttf"),
        "sha256": "9335b082b3c7850d98a64b584f3417f65355f3471278bb5eeb8c6c0e8657aeeb",
        "license": gf(GF_2611, "firacode/OFL.txt"),
        "weights": [400, 500, 600, 700],
        "chars": "mono",
        "mono": True,
        "lazy": True,
    },
    "IBMPlexMono": {
        "static": {
            400: (gf(GF_2611, "ibmplexmono/IBMPlexMono-Regular.ttf"),
                  "6a3412f058c7d8dfd9170c41e85ade48e5156ecb89356110ca57a0a27734af46"),
            600: (gf(GF_2611, "ibmplexmono/IBMPlexMono-SemiBold.ttf"),
                  "d3c38e55c78f5b0f28009fddba4834ec503278936a5986032424c9bd2d23aa46"),
        },
        "license": gf(GF_2611, "ibmplexmono/OFL.txt"),
        "weights": [400, 600],
        "chars": "mono",
        "mono": True,
        "lazy": True,
    },
    "MapleMono": {
        # 網頁端 @fontsource/maple-mono 5.3.0 是它的 v7.8（有連字的那一版，不是 NL、NF、CN）。
        "url": "https://github.com/subframe7536/maple-font/releases/download/v7.8/MapleMono-Variable.zip",
        "sha256": "1589bc7175ebdb5a9f0d1207423164a1f9bac58f09ffc9939376394f3f0e78a1",
        "member": "MapleMono[wght].ttf",
        "license_member": "LICENSE.txt",
        "weights": [400, 600],
        "chars": "mono",
        "mono": True,
        "lazy": True,
    },
    # 宋體（網頁端的 serif：Noto Serif SC、宋體…）：思源宋體的常用字子集，自己帶西文（Source Serif 的字形）。
    "NotoSerifSC": {
        "url": gf(GF_2611, "notoserifsc/NotoSerifSC%5Bwght%5D.ttf"),
        "sha256": "050080d9255a86808f2945bffac582b31ef32bc36411ce29563b4961670c66f9",
        "license": gf(GF_2611, "notoserifsc/OFL.txt"),
        # 每種粗細約 4.4 MB（壓縮後 2.6 MB）：只做內文的 400 與粗體的 700（標題的 600 由 Flutter 挑 700）。
        "weights": [400, 700],
        "chars": "cjk+latin",
        "lazy": True,
    },
}

# 不由這裡產生、只讀度量的等寬字型。
EXTRA_MONO = {"Inconsolata": OUT / "Inconsolata.ttf"}


def fetch(url, sha256=None):
    CACHE.mkdir(parents=True, exist_ok=True)
    path = CACHE / hashlib.sha256(url.encode()).hexdigest()[:16]
    if not path.exists():
        with urllib.request.urlopen(url, timeout=300) as response:
            path.write_bytes(response.read())
    data = path.read_bytes()
    if sha256 and hashlib.sha256(data).hexdigest() != sha256:
        path.unlink()
        sys.exit(f"{url}: SHA-256 does not match (the source changed; check it and update FAMILIES)")
    return path


def source_bytes(spec, weight=400):
    """原始字型的內容（zip 依指定字重取出對應檔案）。"""
    path = fetch(spec["url"], spec["sha256"])
    if spec["sha256"] is None:
        # 新加的來源：先給 None 跑一次，照印出來的值填上。
        print(f"{spec['url']}: sha256 {hashlib.sha256(path.read_bytes()).hexdigest()} (write it into FAMILIES)")
    member = spec.get("members", {}).get(weight) or spec.get("member")
    if member:
        return zipfile.ZipFile(path).read(member)
    return path.read_bytes()


def source_for(spec, weight):
    """逐字重的固定來源：部分字重可用靜態檔，其餘保留精確的可變字型實例。"""
    return spec.get("static", {}).get(weight) or (spec["url"], spec["sha256"])


def weight_bytes(spec, weight):
    if weight in spec.get("static", {}):
        url, sha256 = source_for(spec, weight)
        return fetch(url, sha256).read_bytes()
    return source_bytes(spec, weight)


def license_bytes(spec):
    if "license_member" in spec:
        return zipfile.ZipFile(fetch(spec["url"], spec["sha256"])).read(spec["license_member"])
    data = fetch(spec["license"]).read_bytes()
    for url in spec.get("additional_licenses", []):
        data += b"\n\n" + fetch(url).read_bytes()
    return data


def ranges(*pairs):
    return {c for start, end in pairs for c in range(start, end + 1)}


def table(codec, rows, cols):
    """照編碼表的位置列出字（GB2312、Big5）。"""
    found = set()
    for hi in rows:
        for lo in cols:
            try:
                found.add(ord(bytes([hi, lo]).decode(codec)))
            except UnicodeDecodeError:
                pass
    return found


def ui_text():
    """App 介面裡出現的每一個非 ASCII 的字（lib/ 的字串與註解都算，多一點無妨）。"""
    chars = set()
    for path in (APP / "lib").rglob("*.dart"):
        chars.update(ord(c) for c in path.read_text(encoding="utf-8") if ord(c) > 0x7F)
    return chars


# 西文：拉丁字母、標點、貨幣、箭頭與常用符號（字型有的才會留下）。
LATIN = ranges((0x20, 0x7E), (0xA0, 0x24F), (0x2000, 0x206F), (0x20A0, 0x20CF), (0x2100, 0x214F), (0x2190, 0x21FF),
               (0x2200, 0x22FF), (0x2300, 0x23FF), (0x25A0, 0x25FF), (0x2700, 0x27BF))

# 中文：GB2312（6763 字與符號）、Big5 常用字（A440–C67E）與符號、介面的字、全形與 CJK 標點、注音、框線。
CJK = (
    table("gb2312", range(0xA1, 0xF8), range(0xA1, 0xFF))
    | table("big5", range(0xA1, 0xC7), list(range(0x40, 0x7F)) + list(range(0xA1, 0xFF)))
    | ranges((0x3000, 0x303F), (0xFF00, 0xFFEF), (0x3100, 0x312F), (0x2500, 0x257F), (0x2010, 0x2027))
    | ui_text()
)
# Big5 的常用字到 C67E 為止，C6A1 起不是常用字。
CJK -= table("big5", [0xC6], range(0x7F, 0xFF))

# 等寬字另外要終端畫得到的：框線、方塊、點字（CLI 的轉圈）、powerline 的符號（字型有的才會留下）。
MONO = LATIN | ranges((0x2500, 0x259F), (0x2800, 0x28FF), (0xE0A0, 0xE0D7))

CHARS = {"latin": LATIN, "mono": MONO, "cjk": CJK, "cjk+latin": CJK | LATIN}


def vertical_metrics(font):
    """上下的高度（以 em 為單位）：hhea、OS/2 的 typo 與 win 三組。"""
    upm = font["head"].unitsPerEm
    hhea, os2 = font["hhea"], font["OS/2"]
    return {
        "hhea": (hhea.ascent / upm, hhea.descent / upm, hhea.lineGap / upm),
        "typo": (os2.sTypoAscender / upm, os2.sTypoDescender / upm, os2.sTypoLineGap / upm),
        "win": (os2.usWinAscent / upm, os2.usWinDescent / upm),
        "useTypo": bool(os2.fsSelection & (1 << 7)),
    }


def mono_metrics(font):
    """等寬字型一格的量法（em）：瀏覽器（Skia）量的上下高度（有 USE_TYPO_METRICS 時是 typo，否則是 hhea）與 'W' 的字寬
    （xterm.js 照 'W' 量字寬）。"""
    upm = font["head"].unitsPerEm
    hhea, os2 = font["hhea"], font["OS/2"]
    if os2.fsSelection & (1 << 7):
        ascent, descent = os2.sTypoAscender, -os2.sTypoDescender
    else:
        ascent, descent = hhea.ascent, -hhea.descent
    advance = font["hmtx"][font.getBestCmap()[ord("W")]][0]
    return {"ascent": ascent / upm, "descent": descent / upm, "advance": advance / upm}


def match_metrics(font, metrics):
    """把西文字型的上下高度設成跟中文字型一樣：一行裡混了兩套字時，Flutter 照各自的比例排，行高會被撐大
    （交付卡的標題 16.9 變 18）。網頁端量規格時整行都是思源黑體的比例，這樣排出來跟量到的一樣。"""
    upm = font["head"].unitsPerEm
    hhea, os2 = font["hhea"], font["OS/2"]
    hhea.ascent, hhea.descent, hhea.lineGap = (round(v * upm) for v in metrics["hhea"])
    os2.sTypoAscender, os2.sTypoDescender, os2.sTypoLineGap = (round(v * upm) for v in metrics["typo"])
    os2.usWinAscent, os2.usWinDescent = (round(v * upm) for v in metrics["win"])
    if metrics["useTypo"]:
        os2.fsSelection |= 1 << 7
    else:
        os2.fsSelection &= ~(1 << 7)


def instance(name, data, weight):
    """固定成一個粗細的靜態字型。"""
    spec = FAMILIES[name]
    original = TTFont(io.BytesIO(data))
    if "fvar" not in original:
        return original
    axes = dict(spec.get("axes", {}), wght=weight)
    try:
        font = instancer.instantiateVariableFont(original, axes, updateFontNames=True)
    except ValueError:
        # STAT 裡沒有這個粗細的名稱（JetBrains Mono 的 600）：名稱照原樣，Flutter 照 pubspec 的字族挑，不看它。
        font = instancer.instantiateVariableFont(TTFont(io.BytesIO(data)), axes)
    # 只固定一部分的軸時，取子集前先存一次再讀（不然 fontTools 延遲讀的表對不上，取子集時找不到字形）。
    buffer = io.BytesIO()
    font.save(buffer)
    buffer.seek(0)
    return TTFont(buffer)


def folder(name):
    """產出放哪裡：用到時才載入的放 extra/（不在 pubspec.yaml 的 fonts 裡；Flutter 網頁版一開就下載 fonts 裡的每一個檔）。"""
    return OUT / "extra" if FAMILIES[name].get("lazy") else OUT


def build(name, data, unicodes, weight, metrics=None):
    font = instance(name, data, weight)
    if metrics:
        match_metrics(font, metrics)
    options = subset.Options()
    options.layout_features = ["*"]
    options.name_IDs = ["*"]
    # 子集只刪除沒有用到的字，不移除上游的 TrueType 格線指令或 CFF 筆畫提示。
    options.hinting = True
    options.notdef_outline = True
    subsetter = subset.Subsetter(options)
    subsetter.populate(unicodes=unicodes)
    subsetter.subset(font)
    extension = "otf" if font.sfntVersion == "OTTO" else "ttf"
    path = folder(name) / f"{name}-{weight}.{extension}"
    # 不改字型裡記的修改時間（照原始字型的）：同樣的來源與設定每次產出一模一樣的檔，重跑不會無端改動倉庫裡的檔。
    font.recalcTimestamp = False
    font.save(path)
    covered = set(font.getBestCmap())
    return path, len(covered & unicodes)


def ligatures(font):
    """有預設開著的連字（calt、liga）嗎：終端裡要關掉，一格一個字。"""
    if "GSUB" not in font:
        return False
    tags = {record.FeatureTag for record in font["GSUB"].table.FeatureList.FeatureRecord}
    return bool(tags & {"calt", "liga"})


def write_dart(mono, joined):
    lines = [
        "// 打包的字型：用到時才載入的字族與檔案、等寬字型一格的量法。由 tool/fonts/build.py 產生，不要手改。",
        "",
        "/// 等寬字型一格的量法（em）：上伸、下伸（瀏覽器量到的：有 USE_TYPO_METRICS 時是 OS/2 的 typo，否則是 hhea）與",
        "/// 'W' 的字寬（xterm.js 照它量）。",
        "typedef MonoMetrics = ({double ascent, double descent, double advance});",
        "",
        "const monoMetrics = <String, MonoMetrics>{",
    ]
    for family, m in sorted(mono.items()):
        lines.append(f"  '{family}': (ascent: {m['ascent']:g}, descent: {m['descent']:g}, advance: {m['advance']:g}),")
    lines += [
        "};",
        "",
        "/// 有預設開著的連字（calt、liga）的等寬字型：終端裡關掉。",
        "const ligatureFonts = {" + ", ".join(f"'{family}'" for family, m in sorted(mono.items()) if m["ligatures"]) + "};",
        "",
        "/// 用到時才載入的字族（assets/fonts/extra/，不在 pubspec.yaml 的 fonts 裡）：字族 → 各粗細的檔。",
        "const lazyFonts = <String, List<String>>{",
    ]
    for family, files in joined.items():
        lines.append(f"  '{family}': [{', '.join(f"'{file}'" for file in files)}],")
    lines.append("};")
    DART.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "extra").mkdir(parents=True, exist_ok=True)
    wanted = sys.argv[1:] or list(FAMILIES)
    unknown = [name for name in wanted if name not in FAMILIES]
    if unknown:
        sys.exit(f"unknown families: {', '.join(unknown)} (have {', '.join(FAMILIES)})")
    report_path = OUT / "fonts.json"
    report = json.loads(report_path.read_text(encoding="utf-8")) if report_path.exists() else {}
    report.setdefault("fonts", {})
    report["weights"] = {name: spec["weights"] for name, spec in FAMILIES.items()}
    # 上下的高度照中文字型（見 match_metrics）。
    metrics = vertical_metrics(TTFont(io.BytesIO(weight_bytes(FAMILIES["NotoSansSC"], 400))))
    report["metrics"] = metrics
    for name in wanted:
        spec = FAMILIES[name]
        (folder(name) / f"{name}-OFL.txt").write_bytes(license_bytes(spec))
        unicodes = CHARS[spec["chars"]]
        files = {}
        for weight in spec["weights"]:
            data = weight_bytes(spec, weight)
            path, count = build(name, data, unicodes, weight, metrics if spec.get("match") else None)
            files[path.name] = {
                "chars": count,
                "bytes": path.stat().st_size,
                "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            }
            print(f"{path.name}: {count} chars, {path.stat().st_size // 1024} KB")
        sources = [source_for(spec, weight) for weight in spec["weights"]]
        entry = {
            "source": [url for url, _ in sources] if "static" in spec else spec["url"],
            "sha256": [sha for _, sha in sources] if "static" in spec else spec["sha256"],
            "sources": {
                str(weight): {
                    "weight": weight, "url": url, "sha256": sha,
                    **({"member": spec["members"][weight]} if weight in spec.get("members", {}) else {}),
                }
                for weight, (url, sha) in zip(spec["weights"], sources)
            },
            "files": files,
        }
        report["fonts"][name] = entry
    report["fonts"] = {name: report["fonts"][name] for name in FAMILIES if name in report["fonts"]}
    # 等寬字型的量法：從產出的 400 讀（取子集、固定粗細不改上下高度與字寬）。
    sources = dict(EXTRA_MONO)
    sources.update({name: folder(name) / f"{name}-400.ttf" for name, spec in FAMILIES.items() if spec.get("mono")})
    mono = {}
    for name, path in sources.items():
        if path.exists():
            font = TTFont(path)
            mono[name] = dict(mono_metrics(font), ligatures=ligatures(font))
    report["mono"] = mono
    report_path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    joined = {name: [f"{name}-{weight}.ttf" for weight in spec["weights"]] for name, spec in FAMILIES.items() if spec.get("lazy")}
    write_dart(mono, joined)


if __name__ == "__main__":
    main()
