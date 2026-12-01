export const SPEEDS: number[] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

export interface TrackInfo {
  id: number;
  label: string;
}

export interface HistRecord {
  pos: number;
  dur: number;
  at: number;
  dir: string;
  name: string;
}

export interface MarkRecord {
  intro: number;
  outro: number;
}

export function fmtTime(sec: number): string {
  if (!Number.isFinite(sec) || sec < 0) {
    return '--:--';
  }
  const s: number = Math.floor(sec);
  const h: number = Math.floor(s / 3600);
  const m: number = Math.floor((s % 3600) / 60);
  const r: number = s % 60;
  const mm: string = (h > 0 && m < 10 ? '0' : '') + m;
  const ss: string = (r < 10 ? '0' : '') + r;
  return h > 0 ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
}

export function fmtClock(sec: number): string {
  if (!Number.isFinite(sec) || sec < 0) {
    return '--:--';
  }
  const t: number = Math.floor(sec);
  const h: number = Math.floor(t / 3600);
  const m: number = Math.floor((t % 3600) / 60);
  const ss: number = t % 60;
  const pad = (n: number): string => n < 10 ? `0${n}` : `${n}`;
  return h > 0 ? `${h}:${pad(m)}:${pad(ss)}` : `${m}:${pad(ss)}`;
}

export function fmtDelta(sec: number): string {
  const n: number = Math.round(sec);
  if (n === 0) {
    return '0:00';
  }
  const a: number = Math.abs(n);
  const h: number = Math.floor(a / 3600);
  const m: number = Math.floor((a % 3600) / 60);
  const s: number = a % 60;
  const mm: string = (h > 0 && m < 10 ? '0' : '') + m;
  const ss: string = (s < 10 ? '0' : '') + s;
  const body: string = h > 0 ? `${h}:${mm}:${ss}` : `${m}:${ss}`;
  return n > 0 ? `+${body}` : `-${body}`;
}

export function zoomLabel(fit: string): string {
  if (fit === 'crop') {
    return '裁剪';
  }
  if (fit === 'stretch') {
    return '拉伸';
  }
  if (fit === 'orig') {
    return '100%';
  }
  return '适应';
}

export function panelTitle(view: string): string {
  if (view === 'sub') {
    return '字幕';
  }
  if (view === 'audio') {
    return '音轨';
  }
  if (view === 'zoom') {
    return '缩放';
  }
  if (view === 'speed') {
    return '播放速度';
  }
  if (view === 'loop') {
    return '循环播放';
  }
  if (view === 'stats') {
    return '播放统计';
  }
  if (view === 'skip') {
    return '跳过片头片尾';
  }
  if (view === 'compat') {
    return '兼容模式';
  }
  return '播放设置';
}
