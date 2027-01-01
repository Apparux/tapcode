#!/usr/bin/env python3
"""產生網頁固定字型：西文全量無損壓縮為 WOFF2，中文保留同源靜態 CFF1/TTF 逐字形提示並依介面與高頻字切出精簡子集。原生不變。"""
import base64
import hashlib
import io
import json
import re
import shutil
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont

APP = Path(__file__).resolve().parents[2]
ROOT = APP / 'assets/fonts'
LATIN = [
    *[f'Inter-{weight}.ttf' for weight in (400, 500, 600, 700)],
    'Inconsolata.ttf',
]
CJK = ['NotoSansSC-400.otf', 'NotoSansSC-500.otf', 'NotoSansSC-600.ttf', 'NotoSansSC-700.otf']
FILES = [*LATIN, *CJK]

# 現代漢語日常對話與程式開發高頻常用字（併入 NotoSansSC-400 正文字型，覆蓋首屏與絕大多數對話正文；
# 子集以外的罕見字或繁體字仍由 Flutter 網頁引擎透過本機 /fonts/ 代理按字元分片按需載入）。
COMMON_ZH = (
    '的一是在不了有和人这中大为上个国我以要他时来用们生到作地于出就分对成会可主发年动同工也能下过子说产种面而方后多定行学法所民得经十三之进着等部度家电力里如水化高自二理起小物现实加量都两体制机当使点从业本去把性好应开它合还因由其些然前外天政四日那社义事平形相全表间样与关各重新线内数正心反你明看原又么利比或但质气第向道命此变条只没结解问意建月公无系军很情者最立代想已通并提直题党程展五果料象员革位入常文总次品式活设及管特件长求老头基资边流路级少图山统接知较将组见计别她手角期根论运农指几九区强放决西被干做必战先回则任取据处队南给色光门即保治北造百规热领七海口东导器压志世金增争济阶油思术极交受联什认六共权收证改清己美再采转更单风切打白教速花带安场身车例真务具万每目至达走积示议声报斗完类八离华名确才科张信马节话米整空元况今集温传土许步群广石记需段研界拉林律叫且究观越织装影算低持音众书布复容儿须际商非验连断深难近矿千周委素技备半办青省列习响约支般史感劳便团往酸历市克何除消构府称太准精值号率族维划选标写存候毛亲快效斯院查江型眼王按格养易置派层片始却专状育厂京识适属圆包火住调满县局照参红细引听该铁价严龙飞'
    '首语读词句段篇页栏框键钮点击滑拖拉拽滚缩放切换展开收起折叠隐藏显示隐藏复制粘贴剪切删除清空移除撤销重做保存提交推送拉取合并冲突分支标签仓库镜像构建编译打包部署运行启动停止重启暂停恢复终止中断退出登录登出配对授权令牌密钥凭证证书加密解密验证校验签名哈希缓存刷新同步更新升级降级回退安装卸载启用禁用开启关闭默认自定义配置设置偏好选项参数变量环境路径目录文件夹图标样式主题配色浅深跟随系统透明模糊阴影边框圆角间距排版对齐居中左右上下前后顶底内外宽高度像素比例尺寸大小粗细斜体常规加粗等宽衬线无衬线休销归档筹'
    '对话会话消息回复提问思考推理工具调用命令终端窗口标签页侧边栏面板抽屉弹窗提示通知提醒警告错误失败成功完成等待进行中排队超时断开重连离线在线连接网络代理端口地址域名协议请求响应状态码头部正文负载流式延迟带宽耗时速度进度百分比统计用量花费估算预算额度剩余重置周期小时天周月年秒毫秒分钟日期时间今天昨天明天刚才稍后历史记录日志追踪诊断监控性能帧率内存占用核心线程进程服务守护后台前台任务定时计划周期触发器事件回调钩子插件扩展商店市场脚本模板预设规则权限审批允许拒绝跳过忽略确认取消确定继续重试排查定位修复优化重构清理整理分析总结摘要概览详情信息属性元数据版本构建号发布说明反馈帮助关于文档指南教程示例演示测试单元测试集成测试截屏截图预览编辑源码比较差异高亮搜索查找替换过滤排序分组筛选批量全选反选导出导入上传下载分享链接二维码扫描相机照片相册图片音频视频附件'
    '代码程序函数方法类接口类型结构体枚举模块包库依赖引用导入导出声明定义实现继承重写泛型异步并发锁队列栈树图哈希表数组列表集合字典映射字符串整数浮点布尔空值指针切片字节缓冲编码解码序列化解析渲染绘制布局动画过渡手势触摸鼠标键盘快捷键光标焦点滚动条选区剪贴板浏览器引擎内核沙盒安全隔离策略跨源静态资源压缩体积加载优化'
    '请您咱谁啥哪怎为什么多少怎样如何可以能够应该必须需要想要希望觉得认为知道了解明白理解发现找到看到听到遇到碰到出现发生存在包含属于涉及关于针对根据按照通过利用借助使用采用选择决定建议推荐提醒注意避免防止确保保证支持兼容适配满足符合达到实现完成解决处理应对克服提升提高降低减少增加扩大缩小加快改善完善增强简化统一规范清晰流畅稳定可靠高效简洁直观优雅和谐'
    '零一二三四五六七八九十百千万亿甲乙丙丁戊己庚辛壬癸东西南北左右前后上下高低长短宽窄厚薄轻重快慢早晚新旧好坏美丑真假对错是非正负增减乘除加等于大于小于约左右共合计总计平均最大最小'
    '复制全选中文永工作了繁體台灣編輯設置預覽儲存下載上傳切換開啟關閉確定取消搜尋過濾排序檢視詳細資訊狀態進度統計額度終端會話視窗標籤頁側邊欄對話回覆提問思考紀錄日誌錯誤警告成功失敗網路連線代理憑證金鑰權限主題外觀字體字型深色淺色跟隨系統'
)

# 剝除 Dart 的單行 // 與多行 /* */ 註解，只保留真正的程式碼與字串字面量。
_LINE_COMMENT = re.compile(r'//[^\n]*')
_BLOCK_COMMENT = re.compile(r'/\*.*?\*/', re.DOTALL)


# 繁簡轉換的對照字表：只用來比對輸入的文字，不會畫在介面上；算進去會讓每個字重多出上百個繁體字，首次載入多下載約 0.4 MB。
CONVERSION_TABLES = {APP / 'lib/logic/team_notice_markdown.dart'}


def ui_code_chars():
    """提取 app/lib 程式碼字串中出現的所有非 ASCII 字元（不含繁簡對照字表），加上常用中文標點。"""
    chars = set()
    for path in (APP / 'lib').rglob('*.dart'):
        if path in CONVERSION_TABLES:
            continue
        text = path.read_text(encoding='utf-8')
        text = _BLOCK_COMMENT.sub('', text)
        text = _LINE_COMMENT.sub('', text)
        chars.update(ord(ch) for ch in text if ord(ch) > 0x7F)
    # 完整中文標點、全形符號與破折號區段。
    for start, end in [(0x2010, 0x2027), (0x3000, 0x303F), (0xFF00, 0xFFEF)]:
        chars.update(range(start, end + 1))
    chars.update(ord(ch) for ch in '复制全选中文永工作了')
    return chars


def cjk_web_chars(weight):
    """正文（400）涵蓋全部介面字元與高頻常用漢字；其餘字重（500/600/700）聚焦介面全字元與標點，大幅縮減首屏下載。"""
    base = ui_code_chars()
    if weight == 400:
        return base | {ord(ch) for ch in COMMON_ZH if ord(ch) > 0x7F}
    return base


def _subset_options():
    options = subset.Options()
    options.hinting = True
    options.layout_features = ['*']
    options.name_IDs = ['*']
    options.name_legacy = True
    options.name_languages = ['*']
    options.recalc_timestamp = False
    return options


def generate():
    out = ROOT / 'web'
    out.mkdir(exist_ok=True)
    # 清除舊版無逐字形提示的 CFF2 可變單檔，避免殘留未使用的資產。
    old_variable = out / 'NotoSansSC-variable.woff2'
    if old_variable.exists():
        old_variable.unlink()
    records = []
    for filename in FILES:
        source = ROOT / filename
        target = out / f'{source.stem}.woff2'
        font = TTFont(source, recalcTimestamp=False)
        glyph_count = None
        if filename in CJK:
            weight = int(Path(filename).stem.split('-')[1])
            chars = cjk_web_chars(weight)
            sub = subset.Subsetter(options=_subset_options())
            sub.populate(unicodes=chars)
            sub.subset(font)
            glyph_count = len(font.getBestCmap())
        font.flavor = 'woff2'
        font.save(target)
        record = {
            'source': filename,
            'sourceSha256': hashlib.sha256(source.read_bytes()).hexdigest(),
            'file': target.name,
            'sha256': hashlib.sha256(target.read_bytes()).hexdigest(),
            'originalBytes': source.stat().st_size,
            'bytes': target.stat().st_size,
        }
        if glyph_count is not None:
            record['chars'] = glyph_count
        records.append(record)
        extra = f' ({glyph_count} chars)' if glyph_count is not None else ''
        print(f'{filename}: {source.stat().st_size} → {target.stat().st_size}{extra}', flush=True)
        font.close()
    for name in ['Inter', 'NotoSansSC', 'Inconsolata']:
        shutil.copy2(ROOT / f'{name}-OFL.txt', out / f'{name}-OFL.txt')
    references = []
    for filename in CJK:
        weight = int(Path(filename).stem.split('-')[1])
        ref = TTFont(ROOT / filename, recalcTimestamp=False)
        small = subset.Subsetter(options=_subset_options())
        small.populate(text='中文永')
        small.subset(ref)
        ref.flavor = 'woff2'
        buffer = io.BytesIO()
        ref.save(buffer)
        references.append(f"  {weight}: '{base64.b64encode(buffer.getvalue()).decode()}',")
        ref.close()
    (APP / 'tool/preview/web_font_weight_refs.dart').write_text(
        '// 由 tool/fonts/web_fonts.py 從同源靜態中文字重產生，只供預覽驗收，不在正式程式引用。\n'
        'const webFontWeightReferences = <int, String>{\n' + '\n'.join(references) + '\n};\n')
    (out / 'fonts.json').write_text(json.dumps(records, indent=2) + '\n')


if __name__ == '__main__':
    generate()
