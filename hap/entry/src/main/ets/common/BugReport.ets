import { bundleManager, common } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { systemShare } from '@kit.ShareKit';
import { util } from '@kit.ArkTS';
import hego from 'libhego.so';
import mpv from 'libmpvbridge.so';
import {
  diagInfo,
  diagWarn,
  flushDiagLogSync,
  getDiagDir,
  getDiagPlayState,
  getMemoryDiagText,
  sanitizeDiagText
} from './DiagLog';

export interface RuntimeSnapshot {
  running: boolean;
  version: string;
  bootErr: string;
  path: string;
  playTitle: string;
  rootW: number;
  rootH: number;
  safeTop: number;
  safeBottom: number;
  uiLogs: string[];
}

export interface ExportResult {
  ok: boolean;
  cancelled: boolean;
  fileName: string;
  bytes: number;
  message: string;
}

const PREFETCH_BASE: string = 'http://127.0.0.1:5247';

// 进程 stderr 同时被系统 ArkWeb/Chromium 写入大量 VSync/GPU 噪声日志，导出前过滤以突出 Go/OpenList 日志
const STDERR_NOISE_PATTERNS: string[] = [
  'gpu_finch_features_ext.cc',
  'external_begin_frame_source_ohos.cc',
  'd_vsync_controller.cc',
  'res_reporter.cc',
  'cookie_manager_impl_ext.cc',
  'cookie_helper.cc',
  'skia_output_device_gl_utils.cc',
  'battery_status_manager_ohos.cc',
  'dynamic_frame_rate_decision.cc',
  'nweb_inputmethod_handler.cc',
  'nweb_handler_delegate.cc',
  'nweb_delegate.cc',
  'nweb_screen_lock_tracker.cc',
  'nweb_autolayout.',
  'nweb_impl.cc',
  'nweb_safe_browsing_',
  'nweb_extension_tabs_dispatcher.cc',
  'nweb_native_window_tracker.cc',
  'arkweb_',
  'alloy_',
  'render_frame_host_impl',
  'render_widget_host_',
  'render_process_',
  'navigation_request',
  'navigation_url_loader',
  'page_res_parallel_preload',
  'page_load_tracker.cc',
  'largest_contentful_paint_handler.cc',
  'oh_autofill_manager.cc',
  'oh_gin_javascript_bridge',
  'form_data_parser.cc',
  'content_password_manager',
  'password_manager.cc',
  'background_task_policy.cc',
  'browser_contents_delegate.cc',
  'media_web_contents_observer',
  'declarative_content_',
  'url_loader_ext.cc',
  'gl_features.cc',
  'gl_surface_egl_ohos.cc',
  'gpu_host_impl_utils.cc',
  'gpu_service_impl_utils.cc',
  'gpu_channel_ext.cc',
  'ohos_sb_client.cc',
  'ohos_safe_browsing_',
  'profile_interaction_manager',
  'activation_state_computing_',
  'content_subresource_filter_',
  'chrome_content_browser_client_',
  'web_contents_impl',
  'adblock_delegate_',
  'network_quality_estimator_',
  'crashpad_dfx.cc',
  'native_web_contents_observer.cc'
];

function isArkWebNoiseLine(line: string): boolean {
  for (let i = 0; i < STDERR_NOISE_PATTERNS.length; i++) {
    if (line.indexOf(STDERR_NOISE_PATTERNS[i]) >= 0) {
      return true;
    }
  }
  return false;
}

function readFilteredStderr(path: string, rawTailBytes: number, maxKeepLines: number): string {
  const raw: string = readTailFile(path, rawTailBytes);
  if (raw.length === 0) {
    return '';
  }
  const lines: string[] = raw.split('\n');
  const kept: string[] = [];
  let dropped: number = 0;
  for (let i = 0; i < lines.length; i++) {
    const l: string = lines[i];
    if (l.length === 0) {
      continue;
    }
    if (isArkWebNoiseLine(l)) {
      dropped++;
      continue;
    }
    kept.push(l);
  }
  const slice: string[] = kept.length > maxKeepLines ? kept.slice(kept.length - maxKeepLines) : kept;
  const header: string = dropped > 0 ? `[已过滤 ${dropped} 行系统 ArkWeb/GPU 刷屏日志，保留 ${slice.length} 行有效日志]\n` : '';
  return slice.length > 0 ? header + slice.join('\n') : (dropped > 0 ? `[尾部 ${rawTailBytes} 字节全为系统 ArkWeb/GPU 日志，共过滤 ${dropped} 行]` : '');
}

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

export function makeReportFileName(): string {
  const d: Date = new Date();
  const ts: string = `${d.getFullYear()}${pad2(d.getMonth() + 1)}${pad2(d.getDate())}-` +
    `${pad2(d.getHours())}${pad2(d.getMinutes())}${pad2(d.getSeconds())}`;
  return `oplayer-bugreport-${ts}.txt`;
}

function readTailFile(path: string, maxBytes: number): string {
  let f: fileIo.File | undefined = undefined;
  try {
    if (!fileIo.accessSync(path)) {
      return '';
    }
    const st: fileIo.Stat = fileIo.statSync(path);
    if (st.size <= 0) {
      return '';
    }
    const truncated: boolean = st.size > maxBytes;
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
    const text: string = util.TextDecoder.create('utf-8').decodeToString(view);
    return truncated
      ? `...[已截断，仅显示尾部 ${readLen} / ${st.size} 字节]\n${text}`
      : text;
  } catch (e) {
    return `[读取失败: ${(e as Error).message}]`;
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

function listDirInventory(dir: string): string {
  try {
    if (!fileIo.accessSync(dir)) {
      return '(目录不存在)';
    }
    const names: string[] = fileIo.listFileSync(dir);
    if (names.length === 0) {
      return '(空目录)';
    }
    names.sort();
    const lines: string[] = [];
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      const full: string = `${dir}/${name}`;
      try {
        const st: fileIo.Stat = fileIo.statSync(full);
        const kind: string = st.isDirectory() ? 'dir ' : 'file';
        lines.push(`  ${kind}  ${st.size} B  ${name}`);
      } catch (e) {
        lines.push(`  ????  ${name}`);
      }
    }
    return lines.join('\n');
  } catch (e) {
    return `(列目录失败: ${(e as Error).message})`;
  }
}

async function fetchPrefetchEndpoint(endpoint: string, token: string): Promise<string> {
  const req = http.createHttp();
  try {
    const qs: string = token.length > 0 ? `?tok=${encodeURIComponent(token)}` : '';
    const res = await req.request(`${PREFETCH_BASE}${endpoint}${qs}`, {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 800,
      readTimeout: 1500
    });
    if (res.responseCode === 200 && typeof res.result === 'string') {
      return (res.result as string).trim();
    }
    return `(HTTP ${res.responseCode})`;
  } catch (e) {
    return `(不可达: ${(e as BusinessError).message ?? ''})`;
  } finally {
    req.destroy();
  }
}

async function getAppVersionLine(): Promise<string> {
  try {
    const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT
    );
    return `${info.name} v${info.versionName} (${info.versionCode})`;
  } catch (e) {
    return `获取失败 (${(e as BusinessError).message ?? ''})`;
  }
}

export async function buildBugReport(
  context: common.UIAbilityContext,
  snap: RuntimeSnapshot
): Promise<string> {
  // 先将内存中待落盘的诊断日志刷入磁盘
  flushDiagLogSync();

  const sections: string[] = [];
  const now: Date = new Date();
  const appVer: string = await getAppVersionLine();
  const openlistDir: string = `${context.filesDir}/openlist`;
  const diagDir: string = getDiagDir().length > 0 ? getDiagDir() : `${context.filesDir}/diag`;

  sections.push(
    '============================================================\n' +
    'Oplayer 诊断报告（已自动脱敏，不含账号密码、网盘 Cookie 与数据库）\n' +
    '============================================================\n' +
    `导出时间: ${now.toString()} (${now.toISOString()})\n` +
    `应用信息: ${appVer}\n` +
    `设备型号: ${deviceInfo.marketName} (${deviceInfo.productModel}, ${deviceInfo.deviceType})\n` +
    `系统版本: ${deviceInfo.osFullName} | API ${deviceInfo.sdkApiVersion} | ABI ${deviceInfo.abiList}\n` +
    `窗口状态: ${Math.round(snap.rootW)}x${Math.round(snap.rootH)} vp (safeTop=${Math.round(snap.safeTop)}, safeBottom=${Math.round(snap.safeBottom)})\n` +
    `内核状态: running=${snap.running}, version=${snap.version}, bootErr=${snap.bootErr || '-'}\n` +
    `当前浏览: path=${snap.path}\n` +
    `当前播放: title=${snap.playTitle || '-'} | ${getDiagPlayState()}`
  );

  // 2. HiAppEvent 崩溃与卡死记录
  const faultCur: string = readTailFile(`${diagDir}/fault_events.log`, 96 * 1024);
  const faultPrev: string = readTailFile(`${diagDir}/fault_events.prev.log`, 32 * 1024);
  sections.push(
    '\n=== 2. 系统崩溃与卡死记录 (HiAppEvent APP_CRASH / APP_FREEZE) ===\n' +
    (faultCur.length > 0 ? faultCur : '(暂无已捕获的崩溃或卡死事件)') +
    (faultPrev.length > 0 ? `\n--- 历史归档 (fault_events.prev.log) ---\n${faultPrev}` : '')
  );

  // 3. 应用运行日志（UI 展示 + DiagLog 内存环 + 落盘日志）
  const memDiag: string = getMemoryDiagText();
  const diskDiag: string = readTailFile(`${diagDir}/app_diag.log`, 64 * 1024);
  const prevDiag: string = readTailFile(`${diagDir}/app_diag.prev.log`, 32 * 1024);
  sections.push(
    '\n=== 3. 应用运行日志 ===\n' +
    '--- UI 面板日志 ---\n' +
    (snap.uiLogs.length > 0 ? snap.uiLogs.join('\n') : '(空)') +
    '\n\n--- 内存诊断环 (DiagLog) ---\n' +
    (memDiag.length > 0 ? memDiag : '(空)') +
    '\n\n--- 落盘诊断日志 (app_diag.log) ---\n' +
    (diskDiag.length > 0 ? diskDiag : '(空)') +
    (prevDiag.length > 0 ? `\n\n--- 上次轮转诊断日志 (app_diag.prev.log) ---\n${prevDiag}` : '')
  );

  // 4. mpv 原生桥状态与环形日志
  let mpvSt: string = '(不可用)';
  let mpvLog: string = '';
  try {
    mpvSt = mpv.status();
  } catch (e) {
    mpvSt = `(调用异常: ${(e as Error).message})`;
  }
  try {
    mpvLog = mpv.diagLog();
  } catch (e) {
    mpvLog = `(调用异常: ${(e as Error).message})`;
  }
  sections.push(
    '\n=== 4. 播放器与 mpv 原生桥诊断 ===\n' +
    `mpv.status: ${mpvSt}\n` +
    '--- mpv_bridge 最近日志 ---\n' +
    (mpvLog.length > 0 ? mpvLog.trim() : '(空)')
  );

  // 5. 预读代理实时状态
  let pfSection: string = '(内核未运行，跳过探测)';
  if (snap.running) {
    let tok: string = '';
    try {
      tok = hego.olPrefetchToken();
    } catch (e) {
      tok = '';
    }
    const streamTxt: string = await fetchPrefetchEndpoint('/stream', tok);
    const statsTxt: string = await fetchPrefetchEndpoint('/stats', tok);
    pfSection = `--- /stream ---\n${streamTxt}\n--- /stats ---\n${statsTxt}`;
  }
  sections.push(`\n=== 5. 预读代理状态 (127.0.0.1:5247) ===\n${pfSection}`);

  // 6. OpenList Go 后端日志与目录清单（严禁读取 data.db / config.json 内容）
  const bootStderr: string = readTailFile(`${openlistDir}/go_stderr_boot.log`, 16 * 1024);
  const curStderr: string = readFilteredStderr(`${openlistDir}/go_stderr.log`, 512 * 1024, 400);
  const prevStderr: string = readFilteredStderr(`${openlistDir}/go_stderr.prev.log`, 256 * 1024, 300);
  const olLog: string = readTailFile(`${openlistDir}/log/log.log`, 48 * 1024);
  const inventory: string = listDirInventory(openlistDir);
  sections.push(
    '\n=== 6. OpenList Go 后端日志 ===\n' +
    '--- openlist 目录清单（仅文件名与大小，已跳过 data.db / config.json 内容） ---\n' +
    inventory +
    '\n\n--- go_stderr_boot.log (dlopen 阶段) ---\n' +
    (bootStderr.length > 0 ? bootStderr : '(空)') +
    '\n\n--- go_stderr.log (本次运行) ---\n' +
    (curStderr.length > 0 ? curStderr : '(空)') +
    (prevStderr.length > 0 ? `\n\n--- go_stderr.prev.log (上次运行/崩溃现场) ---\n${prevStderr}` : '') +
    (olLog.length > 0 ? `\n\n--- openlist/log/log.log ---\n${olLog}` : '')
  );

  return sanitizeDiagText(sections.join('\n')) + '\n';
}

function encodeUtf8(text: string): ArrayBuffer {
  const enc: util.TextEncoder = new util.TextEncoder();
  const bytes: Uint8Array = enc.encodeInto(text);
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
}

/**
 * 弹出系统文件保存框，免权限写入用户选定目录（文件管理 / Download 等）。
 */
export async function saveBugReportToFile(
  context: common.UIAbilityContext,
  report: string,
  fileName: string
): Promise<ExportResult> {
  const saveOpts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  saveOpts.newFileNames = [fileName];
  saveOpts.fileSuffixChoices = ['诊断日志|.txt'];

  const docPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
  const uris: Array<string> = await docPicker.save(saveOpts);
  if (uris.length === 0 || uris[0].length === 0) {
    return {
      ok: false,
      cancelled: true,
      fileName: fileName,
      bytes: 0,
      message: '已取消导出'
    };
  }

  const targetUri: string = uris[0];
  const payload: ArrayBuffer = encodeUtf8(report);
  let f: fileIo.File | undefined = undefined;
  try {
    f = fileIo.openSync(targetUri, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    fileIo.writeSync(f.fd, payload);
    diagInfo('BugReport', `已导出诊断报告 ${fileName} (${payload.byteLength} B)`);
    return {
      ok: true,
      cancelled: false,
      fileName: fileName,
      bytes: payload.byteLength,
      message: `已保存 ${fileName}（${Math.max(1, Math.round(payload.byteLength / 1024))} KB）`
    };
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

function cleanupOldCachedReports(cacheDir: string): void {
  try {
    const names: string[] = fileIo.listFileSync(cacheDir);
    for (let i = 0; i < names.length; i++) {
      if (names[i].startsWith('oplayer-bugreport-') && names[i].endsWith('.txt')) {
        try {
          fileIo.unlinkSync(`${cacheDir}/${names[i]}`);
        } catch (e) {
          // 忽略清理失败
        }
      }
    }
  } catch (e) {
    // 忽略
  }
}

/**
 * 写入应用缓存临时文件并通过系统分享面板直接发送到微信/QQ/隔空投送等。
 */
export async function shareBugReport(
  context: common.UIAbilityContext,
  report: string,
  fileName: string
): Promise<ExportResult> {
  cleanupOldCachedReports(context.cacheDir);
  const tmpPath: string = `${context.cacheDir}/${fileName}`;
  const payload: ArrayBuffer = encodeUtf8(report);
  let f: fileIo.File | undefined = undefined;
  try {
    f = fileIo.openSync(tmpPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    fileIo.writeSync(f.fd, payload);
  } finally {
    if (f !== undefined) {
      try {
        fileIo.closeSync(f);
      } catch (e) {
        // 忽略关闭异常
      }
    }
  }

  const uri: string = fileUri.getUriFromPath(tmpPath);
  const shareData: systemShare.SharedData = new systemShare.SharedData({
    utd: uniformTypeDescriptor.UniformDataType.PLAIN_TEXT,
    uri: uri,
    title: fileName,
    label: 'FILE'
  });
  const controller: systemShare.ShareController = new systemShare.ShareController(shareData);
  try {
    await controller.show(context, {
      selectionMode: systemShare.SelectionMode.SINGLE
    });
    diagInfo('BugReport', `已拉起系统分享 ${fileName} (${payload.byteLength} B)`);
    return {
      ok: true,
      cancelled: false,
      fileName: fileName,
      bytes: payload.byteLength,
      message: `已生成 ${fileName}（${Math.max(1, Math.round(payload.byteLength / 1024))} KB）`
    };
  } catch (e) {
    diagWarn('BugReport', `systemShare 失败: ${(e as BusinessError).message ?? ''}`);
    throw e as Error;
  }
}
