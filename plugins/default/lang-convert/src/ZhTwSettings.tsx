// 語言轉換插件的設定頁：轉換方向（來源與目標）、Claude Code、Codex 各自「发送前自动转换」的
// 預設值、寫法、同步預覽與個人詞庫（寫法與個人詞庫只在簡體轉臺灣用語）。狀態都在
// ./zhtw/settings（這台裝置的 localStorage），不需要任何 props；用 tap.settings.registerPage
// 註冊（見 ./main.ts），插件市場在這個插件的頁面底下畫它。零件（Section、SwitchRow、Segmented）
// 與草稿（useDraftSetting）是核心的，透過 tap.ui 取得，外觀與搜尋定位跟其他設定一樣。
//
// 這個元件跟著插件的入口一起載入，所以只 import 設定，不碰引擎與字典（那是獨立的
// chunk，只在輸入卡需要時載入）。
import { useState } from 'react';
import { ArrowLeftRight, ArrowRight, Trash2 } from 'lucide-react';
import { tap } from './host';
import {
  pairSetting,
  personalSetting,
  previewSetting,
  sendDefaultsSetting,
  STYLE_OPTIONS,
  styleSetting,
  type SendAgent,
} from './zhtw/settings';
import { isTaiwanPair, VARIANTS, variant, type VariantId } from './zhtw/variants';

const AGENTS: readonly SendAgent[] = ['claude', 'codex'];
const STYLES = STYLE_OPTIONS.map((item) => [item.value, item.label] as const);

/** 一種寫法的下拉選單（另一邊選了的那種不能選）。 */
function VariantSelect({
  label,
  value,
  other,
  onChange,
}: {
  label: string;
  value: VariantId;
  other: VariantId;
  onChange: (value: VariantId) => void;
}) {
  return (
    <select
      className="zhtw-variant"
      aria-label={label}
      value={value}
      onChange={(event) => onChange(event.target.value as VariantId)}
    >
      {VARIANTS.map((item) => (
        <option key={item.id} value={item.id} disabled={item.id === other}>
          {item.label}
        </option>
      ))}
    </select>
  );
}

export function ZhTwSettings() {
  const { Section, Segmented, SwitchRow, useDraftSetting } = tap().ui;
  // 在設定頁裡改的先記在草稿，按「保存」才生效。
  const [pair, setPair] = useDraftSetting(pairSetting);
  const taiwan = isTaiwanPair(pair);
  const goal = variant(pair.to);
  const [defaults, setDefaults] = useDraftSetting(sendDefaultsSetting);
  const [style, setStyle] = useDraftSetting(styleSetting);
  const [preview, setPreview] = useDraftSetting(previewSetting);
  const [personal, setPersonal] = useDraftSetting(personalSetting);
  const [source, setSource] = useState('');
  const [target, setTarget] = useState('');
  const ready = source.trim() !== '' && target.trim() !== '';
  // 寫法列的說明舉目前寫法的例子，切換後跟著變。
  const hint = STYLE_OPTIONS.find((item) => item.value === style)?.hint ?? '';

  const add = () => {
    if (!ready) return;
    setPersonal(new Map(personal).set(source.trim(), target.trim()));
    setSource('');
    setTarget('');
  };

  return (
    <>
      <Section
        title="转换语言"
        setting="zhtw-pair"
        note={
          taiwan
            ? '简体转台湾用语时还能选写法、在预览里点选换写法，并维护个人词库'
            : '写法选择与个人词库只用于“简体中文 → 繁体中文（台湾用语）”'
        }
      >
        <div className="setting-row">
          <span>
            <strong>源语言</strong>
          </span>
          <VariantSelect
            label="源语言"
            value={pair.from}
            other={pair.to}
            onChange={(from) => setPair({ ...pair, from })}
          />
        </div>
        <div className="setting-row">
          <span>
            <strong>目标语言</strong>
          </span>
          <VariantSelect
            label="目标语言"
            value={pair.to}
            other={pair.from}
            onChange={(to) => setPair({ ...pair, to })}
          />
        </div>
        <button
          type="button"
          className="setting-row zhtw-swap"
          onClick={() => setPair({ from: pair.to, to: pair.from })}
        >
          <span>
            <strong>对调源语言与目标语言</strong>
          </span>
          <ArrowLeftRight size={16} strokeWidth={1.75} aria-hidden />
        </button>
      </Section>

      <Section
        title={`发送前自动转为${goal.short}`}
        setting="zhtw-auto"
        note="每个新会话的初始值；在输入卡的转换选项里可以只改当前会话。终端（shell）会话从不自动转换"
      >
        {AGENTS.map((agent) => (
          <SwitchRow
            key={agent}
            title={tap().agentName(agent)}
            checked={defaults[agent]}
            onChange={(on) => setDefaults({ ...defaults, [agent]: on })}
          />
        ))}
      </Section>

      <Section title={taiwan ? '写法与预览' : '预览'}>
        {taiwan && (
          <div className="setting-row" data-setting="zhtw-style">
            <span>
              <strong>繁体写法</strong>
              <small>例：{hint}</small>
            </span>
            <Segmented
              name="zhtw-style"
              label="繁体写法"
              value={style}
              options={STYLES}
              onChange={(value) => setStyle(value)}
            />
          </div>
        )}
        <SwitchRow
          setting="zhtw-preview"
          title="同步预览"
          note={`在输入框下方一直显示转成${goal.short}的样子${
            taiwan ? '；点有下划线的词可以换写法' : ''
          }`}
          checked={preview}
          onChange={(on) => setPreview(on)}
        />
      </Section>

      {taiwan && (
        <Section
          title="个人词库"
          setting="zhtw-dict"
          note="转为繁体时，这些词一律照你的写法，优先于内置的规则；保存在服务器上，手机和电脑共用"
        >
          <form
            className="zhtw-dict-form"
            onSubmit={(event) => {
              event.preventDefault();
              add();
            }}
          >
            <input
              aria-label="原文（简体）"
              placeholder="原文（简体）"
              value={source}
              onChange={(event) => setSource(event.target.value)}
            />
            <ArrowRight size={14} strokeWidth={1.75} className="zhtw-dict-arrow" aria-hidden />
            <input
              aria-label="写成"
              placeholder="写成"
              value={target}
              onChange={(event) => setTarget(event.target.value)}
            />
            <button type="submit" className="button is-small" disabled={!ready}>
              加入
            </button>
          </form>
          {personal.size === 0 ? (
            <p className="zhtw-dict-empty">
              还没有词。在输入框下方的繁体预览里点一个词，选“以后都这样转”，或在上面自己加。
            </p>
          ) : (
            <ul className="zhtw-dict" aria-label="个人词库">
              {[...personal].map(([from, to]) => (
                <li key={from}>
                  <span>
                    <span className="zhtw-dict-source">{from}</span>
                    <ArrowRight
                      size={13}
                      strokeWidth={1.75}
                      className="zhtw-dict-arrow"
                      aria-hidden
                    />
                    <span>{to}</span>
                  </span>
                  <button
                    type="button"
                    className="icon-button is-small"
                    aria-label={`删除“${from}”`}
                    onClick={() => {
                      const next = new Map(personal);
                      next.delete(from);
                      setPersonal(next);
                    }}
                  >
                    <Trash2 size={14} strokeWidth={1.75} aria-hidden />
                  </button>
                </li>
              ))}
            </ul>
          )}
        </Section>
      )}
    </>
  );
}
