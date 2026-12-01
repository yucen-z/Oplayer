import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { diagWarn } from './DiagLog';

// OpenList 本地 HTTP 客户端（仅访问 127.0.0.1:5244 REST 接口）。

const BASE: string = 'http://127.0.0.1:5244';
const MAX_TEXT_BYTES: number = 10 * 1024 * 1024;

export class OpenListError extends Error {
  readonly code: number;

  constructor(code: number, message: string) {
    super(message);
    this.code = code;
  }
}

export interface FsItem {
  name: string;
  size: number;
  is_dir: boolean;
  modified: string;
}

export interface FileLink {
  name: string;
  size: number;
  raw_url: string;
  provider: string;
}

export interface FsListResult {
  items: FsItem[];
  total: number;
}

interface ListData {
  content: FsItem[] | null;
  total: number;
}

interface Envelope {
  code: number;
  message: string;
  data: Object | null;
}

async function postJson(api: string, body: string, allowNullData: boolean = false): Promise<Object | null> {
  const req = http.createHttp();
  try {
    const res = await req.request(BASE + api, {
      method: http.RequestMethod.POST,
      header: { 'Content-Type': 'application/json' },
      extraData: body,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 5000,
      readTimeout: 15000
    });
    if (res.responseCode < 200 || res.responseCode >= 300) {
      diagWarn('OpenList', `${api} HTTP ${res.responseCode}`);
      throw new OpenListError(res.responseCode, `HTTP ${res.responseCode}`);
    }
    if (typeof res.result !== 'string') {
      diagWarn('OpenList', `${api} 非文本响应`);
      throw new OpenListError(-1, '响应格式异常');
    }
    const parsed: Object | null = JSON.parse(res.result as string) as Object | null;
    if (parsed === null || typeof parsed !== 'object') {
      diagWarn('OpenList', `${api} JSON 响应为空`);
      throw new OpenListError(-1, 'JSON 响应为空');
    }
    const env: Envelope = parsed as Envelope;
    if (typeof env.code !== 'number') {
      diagWarn('OpenList', `${api} 缺少状态码`);
      throw new OpenListError(-1, '缺少状态码');
    }
    if (env.code !== 200) {
      const msg: string = (typeof env.message === 'string' && env.message.length > 0)
        ? env.message : `code ${env.code}`;
      diagWarn('OpenList', `${api} code=${env.code} msg=${msg}`);
      throw new OpenListError(env.code, msg);
    }
    if (!allowNullData && (env.data === null || env.data === undefined)) {
      throw new OpenListError(200, '响应数据为空');
    }
    return env.data;
  } finally {
    req.destroy();
  }
}

// 探测服务是否已真正就绪（校验 HTTP 200 且业务 code === 200）。
export async function ping(): Promise<boolean> {
  const req = http.createHttp();
  try {
    const res = await req.request(BASE + '/api/public/settings', {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 1200,
      readTimeout: 2500
    });
    if (res.responseCode !== 200 || typeof res.result !== 'string') {
      return false;
    }
    const parsed: Object | null = JSON.parse(res.result as string) as Object | null;
    if (parsed === null || typeof parsed !== 'object') {
      return false;
    }
    const env: Envelope = parsed as Envelope;
    return env.code === 200;
  } catch (e) {
    return false;
  } finally {
    req.destroy();
  }
}

export async function fsListPage(
  path: string,
  page: number = 1,
  perPage: number = 200,
  refresh: boolean = false
): Promise<FsListResult> {
  const safePage: number = page > 0 ? page : 1;
  const safePer: number = perPage > 0 ? perPage : 200;
  const body: string = `{"path":${JSON.stringify(path)},"password":"","page":${safePage},"per_page":${safePer},"refresh":${refresh ? 'true' : 'false'}}`;
  const raw = await postJson('/api/fs/list', body);
  const d: ListData = raw as ListData;
  const rawItems: FsItem[] = (d !== null && Array.isArray(d.content)) ? d.content : [];
  const items: FsItem[] = [];
  for (let i = 0; i < rawItems.length; i++) {
    const it: FsItem = rawItems[i];
    if (it !== null && it !== undefined && typeof it.name === 'string') {
      items.push({
        name: it.name,
        size: typeof it.size === 'number' && Number.isFinite(it.size) ? it.size : 0,
        is_dir: it.is_dir === true,
        modified: typeof it.modified === 'string' ? it.modified : ''
      });
    }
  }
  const total: number = (d !== null && typeof d.total === 'number' && Number.isFinite(d.total))
    ? d.total : items.length;
  return { items: items, total: total };
}

export async function fsList(path: string, refresh: boolean = false): Promise<FsItem[]> {
  const res: FsListResult = await fsListPage(path, 1, 500, refresh);
  return res.items;
}

// 逐页拉取完整目录（选集用）。maxPages 防止服务端 total 异常时无限翻页。
export async function fsListAll(path: string, maxPages: number = 20): Promise<FsItem[]> {
  const perPage: number = 500;
  const all: FsItem[] = [];
  for (let page = 1; page <= maxPages; page++) {
    const res: FsListResult = await fsListPage(path, page, perPage, false);
    for (let i = 0; i < res.items.length; i++) {
      all.push(res.items[i]);
    }
    if (res.items.length < perPage || all.length >= res.total) {
      break;
    }
  }
  return all;
}

export async function fsGet(path: string): Promise<FileLink> {
  const body: string = `{"path":${JSON.stringify(path)},"password":""}`;
  const raw = await postJson('/api/fs/get', body);
  const d: FileLink = raw as FileLink;
  return {
    name: typeof d.name === 'string' ? d.name : '',
    size: typeof d.size === 'number' && Number.isFinite(d.size) ? d.size : 0,
    raw_url: typeof d.raw_url === 'string' ? d.raw_url : '',
    provider: typeof d.provider === 'string' ? d.provider : ''
  };
}

export async function fsRemove(dir: string, name: string): Promise<void> {
  const body: string = `{"dir":${JSON.stringify(dir)},"names":[${JSON.stringify(name)}]}`;
  await postJson('/api/fs/remove', body, true);
}

export async function fsRename(path: string, newName: string): Promise<void> {
  const body: string = `{"path":${JSON.stringify(path)},"name":${JSON.stringify(newName)}}`;
  await postJson('/api/fs/rename', body, true);
}

/**
 * 文本解码（字幕）：支持 UTF-8 BOM、UTF-16 LE/BE BOM、纯 UTF-8 及 GB18030 自动回退。
 */
export function decodeText(buf: ArrayBuffer): string {
  const u8: Uint8Array = new Uint8Array(buf);
  if (u8.length >= 3 && u8[0] === 0xEF && u8[1] === 0xBB && u8[2] === 0xBF) {
    return util.TextDecoder.create('utf-8').decodeToString(u8.subarray(3));
  }
  if (u8.length >= 2 && u8[0] === 0xFF && u8[1] === 0xFE) {
    try {
      return util.TextDecoder.create('utf-16le').decodeToString(u8.subarray(2));
    } catch (e) {
      // 回退到 UTF-8
    }
  }
  if (u8.length >= 2 && u8[0] === 0xFE && u8[1] === 0xFF) {
    try {
      return util.TextDecoder.create('utf-16be').decodeToString(u8.subarray(2));
    } catch (e) {
      // 回退到 UTF-8
    }
  }
  const utf8: string = util.TextDecoder.create('utf-8').decodeToString(u8);
  let bad: number = 0;
  for (let i = 0; i < utf8.length; i++) {
    if (utf8.charCodeAt(i) === 0xFFFD) {
      bad++;
    }
  }
  if (bad >= 1 && (bad > 3 || bad * 100 >= Math.max(1, utf8.length))) {
    try {
      return util.TextDecoder.create('gb18030').decodeToString(u8);
    } catch (e) {
      return utf8;
    }
  }
  return utf8;
}

export async function fetchText(url: string): Promise<string> {
  const low: string = url.trim().toLowerCase();
  if (!low.startsWith('http://') && !low.startsWith('https://')) {
    throw new Error('不支持的字幕地址协议');
  }
  const req = http.createHttp();
  try {
    const res = await req.request(url, {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      maxLimit: MAX_TEXT_BYTES,
      connectTimeout: 10000,
      readTimeout: 30000
    });
    if (res.responseCode < 200 || res.responseCode >= 300) {
      throw new Error(`HTTP ${res.responseCode}`);
    }
    if (!(res.result instanceof ArrayBuffer)) {
      throw new Error('响应不是二进制文本流');
    }
    return decodeText(res.result as ArrayBuffer);
  } finally {
    req.destroy();
  }
}

// 规范化路径拼接，消除双斜杠并忽略非法相对段
export function joinPath(dir: string, name: string): string {
  const segs: string[] = [];
  const pushParts = (raw: string): void => {
    const parts: string[] = raw.split('/');
    for (let i = 0; i < parts.length; i++) {
      const p: string = parts[i];
      if (p.length === 0 || p === '.') {
        continue;
      }
      if (p === '..') {
        if (segs.length > 0) {
          segs.pop();
        }
        continue;
      }
      segs.push(p);
    }
  };
  pushParts(dir);
  pushParts(name);
  return segs.length === 0 ? '/' : '/' + segs.join('/');
}

export function crumbs(path: string): string[] {
  if (path === '/' || path.length === 0) {
    return [];
  }
  const out: string[] = [];
  const parts: string[] = path.split('/');
  for (let i = 0; i < parts.length; i++) {
    if (parts[i].length > 0) {
      out.push(parts[i]);
    }
  }
  return out;
}

export function parentOf(path: string, drop: number): string {
  const arr: string[] = crumbs(path);
  if (arr.length <= drop) {
    return '/';
  }
  let s: string = '';
  for (let i = 0; i < arr.length - drop; i++) {
    s += '/' + arr[i];
  }
  return s;
}

export function fmtSize(n: number): string {
  if (!Number.isFinite(n) || n <= 0) {
    return '';
  }
  const g: number = n / 1073741824;
  if (g >= 1) {
    return g.toFixed(1) + 'G';
  }
  const m: number = n / 1048576;
  if (m >= 1) {
    return Math.round(m) + 'M';
  }
  return Math.max(1, Math.round(n / 1024)) + 'K';
}

const VIDEO_EXT: string[] = [
  'mp4', 'mkv', 'avi', 'mov', 'ts', 'm2ts', 'webm', 'flv', 'wmv', 'rmvb', 'm4v', 'mpg', 'mpeg'
];

export function isVideo(name: string): boolean {
  const i: number = name.lastIndexOf('.');
  if (i < 0) {
    return false;
  }
  const ext: string = name.substring(i + 1).toLowerCase();
  return VIDEO_EXT.indexOf(ext) >= 0;
}
