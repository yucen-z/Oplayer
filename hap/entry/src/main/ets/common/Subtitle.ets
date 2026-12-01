/**
 * 字幕解析与时间轴检索
 *
 * 统一将 SRT / WebVTT / ASS / SSA 解析为按 start 排序的 SubCue[]，
 * 配合前缀最大 end 索引（buildSubtitleIndex）实现 O(log n + k) 的精确重叠字幕检索。
 */

export interface SubStyle {
  fontSize: number;      // 百分比，4.5 表示画面高度的 4.5%
  color: string;         // '#RRGGBB'
  outlineColor: string;  // '#RRGGBB'
  outlineWidth: number;  // 相对字号的百分比
  bold: boolean;
  italic: boolean;
  align: number;         // ASS numpad 布局：1 左下 2 中下 3 右下 4 左中 5 正中 6 右中 7 左上 8 中上 9 右上
  marginV: number;       // 百分比，距底/顶的边距
}

export interface SubCue {
  start: number;   // ms
  end: number;     // ms
  text: string;    // 已去掉标签、换行已转成 '\n'
  style: SubStyle;
}

export const DEFAULT_STYLE: SubStyle = {
  fontSize: 5.2,
  color: '#FFFFFF',
  outlineColor: '#000000',
  outlineWidth: 10,
  bold: false,
  italic: false,
  align: 2,
  marginV: 4.5
};

function stripBom(content: string): string {
  return content.length > 0 && content.charCodeAt(0) === 0xFEFF ? content.substring(1) : content;
}

/** ASS 的 &HAABBGGRR → '#RRGGBB' */
function assColor(raw: string, fallback: string): string {
  let s: string = raw.trim();
  if (s.startsWith('&H') || s.startsWith('&h')) {
    s = s.substring(2);
  }
  if (s.endsWith('&')) {
    s = s.substring(0, s.length - 1);
  }
  if (!/^[0-9a-fA-F]{1,8}$/.test(s)) {
    return fallback;
  }
  while (s.length < 8) {
    s = '0' + s;
  }
  const bb: string = s.substring(2, 4);
  const gg: string = s.substring(4, 6);
  const rr: string = s.substring(6, 8);
  return ('#' + rr + gg + bb).toUpperCase();
}

/**
 * 统一解析时间戳为毫秒：
 *   - HH:MM:SS.mmm / HH:MM:SS,mmm / H:MM:SS.cc（SRT / ASS / VTT）
 *   - MM:SS.mmm / MM:SS,mmm（WebVTT 1 小时内标准写法）
 */
function parseTimeMs(raw: string): number {
  const s: string = raw.trim();
  const full = s.match(/^(\d+):(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?/);
  if (full !== null) {
    const frac: string = full[4] !== undefined ? (full[4] + '00').substring(0, 3) : '000';
    return Number(full[1]) * 3600000 + Number(full[2]) * 60000 + Number(full[3]) * 1000 + Number(frac);
  }
  const short = s.match(/^(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?/);
  if (short !== null) {
    const frac: string = short[3] !== undefined ? (short[3] + '00').substring(0, 3) : '000';
    return Number(short[1]) * 60000 + Number(short[2]) * 1000 + Number(frac);
  }
  return -1;
}

/**
 * 清洗 ASS 文本：
 * - 丢弃 {\p1}...{\p0} 矢量绘图命令段（避免屏幕上打印原始路径坐标 "m 0 0 l ..."）
 * - 剥除所有 {...} 覆盖标签，替换 \N / \n / \h
 */
function cleanAssText(raw: string): string {
  let out: string = '';
  let drawing: boolean = false;
  let i: number = 0;
  while (i < raw.length) {
    if (raw.charAt(i) === '{') {
      const end: number = raw.indexOf('}', i + 1);
      if (end < 0) {
        break;
      }
      const tag: string = raw.substring(i + 1, end);
      // 检查是否切换矢量绘图模式：\p1..\p9 开启，\p0 关闭
      const pMatches = tag.match(/\\p(\d+)/g);
      if (pMatches !== null && pMatches.length > 0) {
        const last: string = pMatches[pMatches.length - 1];
        const level: number = Number(last.substring(2));
        drawing = level > 0;
      }
      i = end + 1;
      continue;
    }
    const nextBrace: number = raw.indexOf('{', i);
    const seg: string = nextBrace < 0 ? raw.substring(i) : raw.substring(i, nextBrace);
    if (!drawing) {
      out += seg;
    }
    if (nextBrace < 0) {
      break;
    }
    i = nextBrace;
  }
  out = out.replace(/\\N/g, '\n');
  out = out.replace(/\\n/g, '\n');
  out = out.replace(/\\h/g, ' ');
  return out.trim();
}

/** 仅在 {...} 覆盖标签内查找 \an1..\an9 对齐覆盖，避免误匹配正文 */
function cueAlignOverride(raw: string): number {
  let i: number = 0;
  let align: number = -1;
  while (i < raw.length) {
    const open: number = raw.indexOf('{', i);
    if (open < 0) {
      break;
    }
    const close: number = raw.indexOf('}', open + 1);
    if (close < 0) {
      break;
    }
    const tag: string = raw.substring(open + 1, close);
    const m = tag.match(/\\an([1-9])/);
    if (m !== null) {
      align = Number(m[1]);
    }
    i = close + 1;
  }
  return align;
}

/** SSA v4 对齐码（1-3底、5-7顶、9-11中）映射为 ASS numpad（1-9） */
function mapSsaV4Align(raw: number): number {
  if (raw >= 1 && raw <= 3) {
    return raw;
  }
  if (raw >= 5 && raw <= 7) {
    return raw + 2; // 5→7, 6→8, 7→9
  }
  if (raw >= 9 && raw <= 11) {
    return raw - 5; // 9→4, 10→5, 11→6
  }
  return DEFAULT_STYLE.align;
}

function decodeHtmlEntities(text: string): string {
  return text
    .replace(/&nbsp;/gi, ' ')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/&quot;/gi, '"')
    .replace(/&#39;/gi, '\'')
    .replace(/&amp;/gi, '&');
}

/**
 * 解析 ASS / SSA
 */
export function parseAss(content: string): SubCue[] {
  const lines: string[] = stripBom(content).replace(/\r/g, '').split('\n');
  let inStyles: boolean = false;
  let inEvents: boolean = false;
  let isSsaV4: boolean = false;
  let playResY: number = 1080;

  const styleMap: Map<string, SubStyle> = new Map<string, SubStyle>();
  let styleFields: string[] = [];
  let eventFields: string[] = [];
  const out: SubCue[] = [];

  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i].trim();
    if (line.length === 0 || line.startsWith(';')) {
      continue;
    }
    if (line.startsWith('[')) {
      const low: string = line.toLowerCase();
      inStyles = low.indexOf('styles') >= 0;
      inEvents = low.indexOf('events') >= 0;
      if (inStyles) {
        isSsaV4 = low.indexOf('v4 styles') >= 0 && low.indexOf('v4+') < 0;
      }
      continue;
    }
    const lowLine: string = line.toLowerCase();
    if (lowLine.startsWith('playresy:')) {
      const v: number = Number(line.substring(9).trim());
      if (Number.isFinite(v) && v > 0) {
        playResY = v;
      }
      continue;
    }
    if (inStyles) {
      if (lowLine.startsWith('format:')) {
        styleFields = line.substring(7).split(',').map((x: string) => x.trim().toLowerCase());
      } else if (lowLine.startsWith('style:') && styleFields.length > 0) {
        const vals: string[] = line.substring(6).split(',');
        const get = (field: string): string => {
          const idx: number = styleFields.indexOf(field);
          return (idx >= 0 && idx < vals.length) ? vals[idx].trim() : '';
        };
        const rawName: string = get('name');
        const nameKey: string = (rawName.startsWith('*') ? rawName.substring(1) : rawName).toLowerCase();
        const fontsize: number = Number(get('fontsize'));
        const outlineRaw: number = Number(get('outline'));
        const alignRaw: number = Number(get('alignment'));
        const marginVRaw: number = Number(get('marginv'));
        const fontSizePct: number = Number.isFinite(fontsize) && fontsize > 0
          ? (fontsize / playResY) * 100 : DEFAULT_STYLE.fontSize;
        const outlinePct: number = Number.isFinite(outlineRaw) && outlineRaw > 0
          ? Math.max(4, Math.min(20, (outlineRaw / Math.max(12, fontsize > 0 ? fontsize : 48)) * 150))
          : 0;
        let alignVal: number = DEFAULT_STYLE.align;
        if (Number.isFinite(alignRaw)) {
          alignVal = isSsaV4
            ? mapSsaV4Align(alignRaw)
            : (alignRaw >= 1 && alignRaw <= 9 ? alignRaw : DEFAULT_STYLE.align);
        }
        const st: SubStyle = {
          fontSize: fontSizePct,
          color: assColor(get('primarycolour'), DEFAULT_STYLE.color),
          outlineColor: assColor(get('outlinecolour'), DEFAULT_STYLE.outlineColor),
          outlineWidth: outlinePct,
          bold: get('bold') === '-1' || get('bold') === '1',
          italic: get('italic') === '-1' || get('italic') === '1',
          align: alignVal,
          marginV: Number.isFinite(marginVRaw) && marginVRaw > 0 ? (marginVRaw / playResY) * 100 : DEFAULT_STYLE.marginV
        };
        styleMap.set(nameKey, st);
      }
      continue;
    }
    if (inEvents) {
      if (lowLine.startsWith('format:')) {
        eventFields = line.substring(7).split(',').map((x: string) => x.trim().toLowerCase());
      } else if (lowLine.startsWith('dialogue:') && eventFields.length > 0) {
        const body: string = line.substring(9);
        const limit: number = eventFields.length - 1;
        const parts: string[] = [];
        let rest: string = body;
        for (let k = 0; k < limit; k++) {
          const comma: number = rest.indexOf(',');
          if (comma < 0) {
            break;
          }
          parts.push(rest.substring(0, comma));
          rest = rest.substring(comma + 1);
        }
        parts.push(rest);

        const idxStart: number = eventFields.indexOf('start');
        const idxEnd: number = eventFields.indexOf('end');
        const idxStyle: number = eventFields.indexOf('style');
        const idxText: number = eventFields.indexOf('text');
        if (idxStart < 0 || idxEnd < 0 || idxText < 0 || parts.length <= idxText) {
          continue;
        }
        const start: number = parseTimeMs(parts[idxStart]);
        const end: number = parseTimeMs(parts[idxEnd]);
        if (start < 0 || end <= start) {
          continue;
        }
        const rawText: string = parts[idxText];
        const text: string = cleanAssText(rawText);
        if (text.length === 0) {
          continue;
        }
        let styleName: string = idxStyle >= 0 ? parts[idxStyle].trim() : '';
        if (styleName.startsWith('*')) {
          styleName = styleName.substring(1);
        }
        let st: SubStyle = styleMap.get(styleName.toLowerCase()) ?? DEFAULT_STYLE;
        const an: number = cueAlignOverride(rawText);
        if (an > 0) {
          st = {
            fontSize: st.fontSize,
            color: st.color,
            outlineColor: st.outlineColor,
            outlineWidth: st.outlineWidth,
            bold: st.bold,
            italic: st.italic,
            align: an,
            marginV: st.marginV
          };
        }
        out.push({ start: start, end: end, text: text, style: st });
      }
    }
  }
  out.sort((a: SubCue, b: SubCue) => a.start - b.start);
  return out;
}

/** 解析 SRT 与 WebVTT */
export function parseSrt(content: string): SubCue[] {
  const out: SubCue[] = [];
  const normalized: string = stripBom(content).replace(/\r/g, '');
  // 支持含空白字符的空行分隔块（\n   \n）
  const blocks: string[] = normalized.split(/\n[ \t]*\n+/);
  for (let i = 0; i < blocks.length; i++) {
    const rawBlock: string = blocks[i].trim();
    if (rawBlock.length === 0) {
      continue;
    }
    const upperHead: string = rawBlock.toUpperCase();
    if (upperHead.startsWith('WEBVTT') || upperHead.startsWith('NOTE') ||
      upperHead.startsWith('STYLE') || upperHead.startsWith('REGION')) {
      continue;
    }
    const lines: string[] = rawBlock.split('\n');
    let timeLine: number = -1;
    for (let j = 0; j < lines.length; j++) {
      if (lines[j].indexOf('-->') >= 0) {
        timeLine = j;
        break;
      }
    }
    if (timeLine < 0) {
      continue;
    }
    const arrow: number = lines[timeLine].indexOf('-->');
    const start: number = parseTimeMs(lines[timeLine].substring(0, arrow));
    const end: number = parseTimeMs(lines[timeLine].substring(arrow + 3));
    if (start < 0 || end <= start) {
      continue;
    }
    const rawText: string = lines.slice(timeLine + 1).join('\n');
    const cleaned: string = decodeHtmlEntities(
      rawText
        .replace(/<\/?(?:i|b|u|c|v|ruby|rt|lang|font|span|div|br)\b[^>]*>/gi, '')
        .replace(/<\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3}>/g, '')
        .replace(/\{\\[^}]*\}/g, '')
    ).trim();
    if (cleaned.length === 0) {
      continue;
    }
    out.push({ start: start, end: end, text: cleaned, style: DEFAULT_STYLE });
  }
  out.sort((a: SubCue, b: SubCue) => a.start - b.start);
  return out;
}

/** 按扩展名（去除查询参数）+ 内容嗅探分发 */
export function parseSubtitle(content: string, fileName: string): SubCue[] {
  const qIdx: number = fileName.indexOf('?');
  const cleanName: string = (qIdx >= 0 ? fileName.substring(0, qIdx) : fileName).toLowerCase();
  if (cleanName.endsWith('.srt') || cleanName.endsWith('.vtt')) {
    return parseSrt(content);
  }
  if (cleanName.endsWith('.ass') || cleanName.endsWith('.ssa')) {
    return parseAss(content);
  }
  // 不透明文件选择器 URI 或无扩展名时按内容嗅探
  const head: string = stripBom(content).trimStart().substring(0, 512);
  if (/^WEBVTT\b/i.test(head) || head.indexOf('-->') >= 0) {
    return parseSrt(content);
  }
  if (/\[script info\]/i.test(head) || /\[events\]/i.test(head)) {
    return parseAss(content);
  }
  return parseSrt(content);
}

/** 为按 start 排序的 cues 构建前缀最大 end 数组，支持 O(log n + k) 精确重叠检索 */
export function buildSubtitleIndex(cues: SubCue[]): number[] {
  const maxEnd: number[] = new Array<number>(cues.length);
  let curMax: number = 0;
  for (let i = 0; i < cues.length; i++) {
    if (cues[i].end > curMax) {
      curMax = cues[i].end;
    }
    maxEnd[i] = curMax;
  }
  return maxEnd;
}

/** 检索 tMs 时刻所有生效的字幕（按开始顺序返回，不丢双语/长时标牌字幕） */
export function findActiveCues(cues: SubCue[], tMs: number, maxEnd?: number[]): SubCue[] {
  if (cues.length === 0) {
    return [];
  }
  let lo: number = 0;
  let hi: number = cues.length - 1;
  let idx: number = -1;
  while (lo <= hi) {
    const mid: number = (lo + hi) >> 1;
    if (cues[mid].start <= tMs) {
      idx = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  if (idx < 0) {
    return [];
  }
  const active: SubCue[] = [];
  for (let k = idx; k >= 0; k--) {
    if (maxEnd !== undefined && maxEnd[k] <= tMs) {
      break;
    }
    if (tMs >= cues[k].start && tMs < cues[k].end) {
      active.push(cues[k]);
    }
  }
  active.reverse();
  return active;
}

export function findCuesAt(cues: SubCue[], tMs: number, maxEnd?: number[]): string {
  const active: SubCue[] = findActiveCues(cues, tMs, maxEnd);
  if (active.length === 0) {
    return '';
  }
  const lines: string[] = [];
  for (let i = 0; i < active.length; i++) {
    lines.push(active[i].text);
  }
  return lines.join('\n');
}

export function findCueAt(cues: SubCue[], tMs: number, maxEnd?: number[]): SubCue | undefined {
  const active: SubCue[] = findActiveCues(cues, tMs, maxEnd);
  return active.length > 0 ? active[active.length - 1] : undefined;
}
