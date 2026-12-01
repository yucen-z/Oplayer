import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'Oplayer';

const MAX_MEMORY_LINES: number = 600;
const MAX_DIAG_FILE_BYTES: number = 256 * 1024;
const MAX_FAULT_FILE_BYTES: number = 256 * 1024;
const FLUSH_DELAY_MS: number = 800;

let diagDir: string = '';
let initialized: boolean = false;
let watcherInstalled: boolean = false;
let flushTimer: number = -1;
const memoryRing: string[] = [];
let pendingDiskLines: string[] = [];

// 当前播放状态轻量快照，供诊断导出随时读取
let playMode: string = 'idle';
let playDecoder: string = '-';
let playStatus: string = '';
let playRes: string = '';

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

function pad3(n: number): string {
  if (n < 10) {
    return `00${n}`;
  }
  return n < 100 ? `0${n}` : `${n}`;
}

function formatNow(): string {
  const d: Date = new Date();
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ` +
    `${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}.${pad3(d.getMilliseconds())}`;
}

/**
 * 对所有待落盘/待导出的诊断文本执行统一脱敏：
 * - 抹除 URL query 中的签名、临时 token、Cookie、密码等敏感参数值
 * - 抹除 HTTP Authorization / Cookie / Set-Cookie 头
 * - 抹除 JSON 键值中的密码/token/jwt_secret/cookie
 */
export function sanitizeDiagText(raw: string): string {
  if (raw.length === 0) {
    return '';
  }
  let out: string = raw;
  out = out.replace(
    /([?&](?:sign|tok|token|auth|cookie|password|passwd|pass|secret|key|access_token|refresh_token|signature|x-oss-signature|x-amz-signature|x-amz-credential|x-amz-security-token|ossaccesskeyid)=)([^&\s'"<>]+)/gi,
    '$1***'
  );
  out = out.replace(
    /((?:authorization|proxy-authorization|cookie|set-cookie)\s*:\s*)([^\r\n]+)/gi,
    '$1***'
  );
  out = out.replace(
    /("(?:password|passwd|cookie|token|jwt_secret|secret|access_token|refresh_token|authorization)"\s*:\s*")([^"]*)"/gi,
    '$1***"'
  );
  return out;
}

function ensureDir(path: string): void {
  if (path.length === 0) {
    return;
  }
  try {
    if (!fileIo.accessSync(path)) {
      fileIo.mkdirSync(path, true);
    }
  } catch (e) {
    // 目录已存在或无法创建时忽略
  }
}

function rotateIfOversize(filePath: string, prevPath: string, maxBytes: number): void {
  try {
    if (!fileIo.accessSync(filePath)) {
      return;
    }
    const st: fileIo.Stat = fileIo.statSync(filePath);
    if (st.size >= maxBytes) {
      try {
        if (fileIo.accessSync(prevPath)) {
          fileIo.unlinkSync(prevPath);
        }
      } catch (e) {
        // 忽略删除旧轮转文件失败
      }
      fileIo.renameSync(filePath, prevPath);
    }
  } catch (e) {
    // 忽略轮转失败
  }
}

function appendUtf8File(filePath: string, prevPath: string, maxBytes: number, text: string): void {
  if (diagDir.length === 0 || text.length === 0) {
    return;
  }
  ensureDir(diagDir);
  rotateIfOversize(filePath, prevPath, maxBytes);
  let f: fileIo.File | undefined = undefined;
  try {
    f = fileIo.openSync(filePath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.APPEND);
    const enc: util.TextEncoder = new util.TextEncoder();
    const bytes: Uint8Array = enc.encodeInto(text);
    fileIo.writeSync(f.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
  } catch (e) {
    // 诊断日志写入失败不影响主流程
  } finally {
    if (f !== undefined) {
      try {
        fileIo.closeSync(f);
      } catch (e) {
        // 忽略关闭异常
      }
    }
  }
}

export function flushDiagLogSync(): void {
  if (flushTimer !== -1) {
    clearTimeout(flushTimer);
    flushTimer = -1;
  }
  if (diagDir.length === 0 || pendingDiskLines.length === 0) {
    return;
  }
  const chunk: string = pendingDiskLines.join('\n') + '\n';
  pendingDiskLines = [];
  appendUtf8File(
    `${diagDir}/app_diag.log`,
    `${diagDir}/app_diag.prev.log`,
    MAX_DIAG_FILE_BYTES,
    chunk
  );
}

function scheduleFlush(immediate: boolean): void {
  if (diagDir.length === 0 || pendingDiskLines.length === 0) {
    return;
  }
  if (immediate || pendingDiskLines.length >= 20) {
    flushDiagLogSync();
    return;
  }
  if (flushTimer === -1) {
    flushTimer = setTimeout(() => {
      flushTimer = -1;
      flushDiagLogSync();
    }, FLUSH_DELAY_MS);
  }
}

function readTailSafe(path: string, maxBytes: number): string {
  let f: fileIo.File | undefined = undefined;
  try {
    if (!fileIo.accessSync(path)) {
      return '';
    }
    const st: fileIo.Stat = fileIo.statSync(path);
    if (st.size <= 0) {
      return '';
    }
    const readLen: number = Math.min(st.size, maxBytes);
    const offset: number = Math.max(0, st.size - readLen);
    f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    const buf: ArrayBuffer = new ArrayBuffer(readLen);
    const n: number = fileIo.readSync(f.fd, buf, { offset: offset, length: readLen });
    if (n <= 0) {
      return '';
    }
    let view: Uint8Array = new Uint8Array(buf, 0, n);
    if (offset > 0) {
      let skip: number = 0;
      while (skip < view.length && (view[skip] & 0xC0) === 0x80) {
        skip++;
      }
      if (skip > 0) {
        view = view.subarray(skip);
      }
    }
    return util.TextDecoder.create('utf-8').decodeToString(view);
  } catch (e) {
    return '';
  } finally {
    if (f !== undefined) {
      try {
        fileIo.closeSync(f);
      } catch (e) {
        // 忽略关闭异常
      }
    }
  }
}

function installFaultWatcher(): void {
  if (watcherInstalled) {
    return;
  }
  watcherInstalled = true;
  try {
    hiAppEvent.addWatcher({
      name: 'oplayer_fault_watcher',
      appEventFilters: [
        {
          domain: hiAppEvent.domain.OS,
          names: [hiAppEvent.event.APP_CRASH, hiAppEvent.event.APP_FREEZE]
        }
      ],
      onReceive: (domain: string, appEventGroups: Array<hiAppEvent.AppEventGroup>) => {
        try {
          const parts: string[] = [];
          for (let i = 0; i < appEventGroups.length; i++) {
            const grp: hiAppEvent.AppEventGroup = appEventGroups[i];
            const infos: Array<hiAppEvent.AppEventInfo> = grp.appEventInfos;
            for (let j = 0; j < infos.length; j++) {
              const info: hiAppEvent.AppEventInfo = infos[j];
              const paramsObj: ESObject = info.params as ESObject;
              let summary: string = '';
              try {
                summary = JSON.stringify(info.params);
              } catch (e) {
                summary = '[params serialize failed]';
              }
              parts.push(`--- [${formatNow()}] ${domain}/${grp.name} ---`);
              parts.push(sanitizeDiagText(summary));
              // 若系统附带了 external_log 文件路径，读取关键尾部堆栈一并落盘
              const extLogs: ESObject = paramsObj['external_log'];
              if (Array.isArray(extLogs)) {
                const arr: Object[] = extLogs as Object[];
                for (let k = 0; k < Math.min(arr.length, 2); k++) {
                  const lp: Object = arr[k];
                  if (typeof lp === 'string' && lp.length > 0) {
                    const tail: string = readTailSafe(lp, 32 * 1024);
                    if (tail.length > 0) {
                      parts.push(`[external_log: ${lp}]`);
                      parts.push(sanitizeDiagText(tail));
                    }
                  }
                }
              }
            }
          }
          if (parts.length > 0) {
            appendUtf8File(
              `${diagDir}/fault_events.log`,
              `${diagDir}/fault_events.prev.log`,
              MAX_FAULT_FILE_BYTES,
              parts.join('\n') + '\n\n'
            );
          }
        } catch (e) {
          hilog.warn(LOG_DOMAIN, LOG_TAG, 'fault watcher write failed: %{public}s', (e as Error).message ?? '');
        }
      }
    });
  } catch (e) {
    hilog.warn(LOG_DOMAIN, LOG_TAG, 'hiAppEvent.addWatcher failed: %{public}s', (e as Error).message ?? '');
  }
}

export function initDiagLog(filesDir: string): void {
  if (filesDir.length === 0) {
    return;
  }
  diagDir = `${filesDir}/diag`;
  ensureDir(diagDir);
  if (!initialized) {
    initialized = true;
    rotateIfOversize(`${diagDir}/app_diag.log`, `${diagDir}/app_diag.prev.log`, MAX_DIAG_FILE_BYTES);
    installFaultWatcher();
    diagInfo('App', '=== 会话启动 ===');
  }
}

export function getDiagDir(): string {
  return diagDir;
}

function record(level: 'I' | 'W' | 'E', tag: string, msg: string): void {
  const safeMsg: string = sanitizeDiagText(msg);
  if (level === 'E') {
    hilog.error(LOG_DOMAIN, LOG_TAG, '[%{public}s] %{public}s', tag, safeMsg);
  } else if (level === 'W') {
    hilog.warn(LOG_DOMAIN, LOG_TAG, '[%{public}s] %{public}s', tag, safeMsg);
  } else {
    hilog.info(LOG_DOMAIN, LOG_TAG, '[%{public}s] %{public}s', tag, safeMsg);
  }
  const line: string = `[${formatNow()}] [${level}] [${tag}] ${safeMsg}`;
  memoryRing.push(line);
  if (memoryRing.length > MAX_MEMORY_LINES) {
    memoryRing.splice(0, memoryRing.length - MAX_MEMORY_LINES);
  }
  pendingDiskLines.push(line);
  if (pendingDiskLines.length > MAX_MEMORY_LINES) {
    pendingDiskLines.splice(0, pendingDiskLines.length - MAX_MEMORY_LINES);
  }
  scheduleFlush(level === 'E');
}

export function diagInfo(tag: string, msg: string): void {
  record('I', tag, msg);
}

export function diagWarn(tag: string, msg: string): void {
  record('W', tag, msg);
}

export function diagError(tag: string, msg: string): void {
  record('E', tag, msg);
}

export function setDiagPlayState(mode: string, decoder: string, status: string, res: string): void {
  playMode = mode;
  playDecoder = decoder;
  playStatus = status;
  playRes = res;
}

export function getDiagPlayState(): string {
  return `mode=${playMode}, decoder=${playDecoder}, res=${playRes || '-'}, status=${sanitizeDiagText(playStatus) || '-'}`;
}

export function getMemoryDiagText(): string {
  return memoryRing.join('\n');
}
