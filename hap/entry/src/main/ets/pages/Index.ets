import hego from 'libhego.so';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import { window } from '@kit.ArkUI';
import { SPRING_PAGE, SPRING_FAST, SHIFT_MD, SHIFT_LG } from '../common/Motion';
import { FileBrowser } from '../components/FileBrowser';
import { ping } from '../common/OpenList';
import { diagInfo, diagWarn } from '../common/DiagLog';
import {
  ExportResult,
  RuntimeSnapshot,
  buildBugReport,
  makeReportFileName,
  saveBugReportToFile,
  shareBugReport
} from '../common/BugReport';
import { PlayerPane } from './Player';

interface LogLine {
  id: number;
  text: string;
  ok: boolean;
}

const BG: string = '#F1F3F5';
const CARD: string = '#FFFFFF';
const TEXT: string = '#182431';
const TEXT2: string = '#99000000';
const TEXT3: string = '#66000000';
const BLUE: string = '#0A59F7';
const WIDE_MIN_VP: number = 600;

function isAllowedWebUrl(raw: string): boolean {
  const u: string = raw.trim().toLowerCase();
  return u === 'about:blank' ||
    u.startsWith('http://127.0.0.1:5244') ||
    u.startsWith('http://localhost:5244');
}

@Entry
@Component
struct Index {
  @State rootW: number = 0;
  @State rootH: number = 1200;

  @State running: boolean = false;
  @State version: string = '待启动';

  @State booting: boolean = true;
  @State bootMsg: string = '正在启动内核';
  @State bootErr: string = '';
  @State pulse: number = 1;
  @State busy: boolean = false;
  @State exporting: boolean = false;
  @State logs: LogLine[] = [];

  // 文件浏览目录与当前播放文件目录严格分离，避免宽屏分栏浏览其它目录污染播放记录与选集
  @State path: string = '/';
  @State playUrl: string = '';
  @State playTitle: string = '';
  @State playDir: string = '/';
  @State showPlayer: boolean = false;
  @State fs: boolean = false;
  // 是否为了全屏把竖屏手机转成了横屏，退出全屏时据此恢复方向
  private rotatedForFs: boolean = false;
  @State renameOpen: boolean = false;

  @StorageProp('safeTop') safeTop: number = 0;
  @StorageProp('safeBottom') safeBottom: number = 0;
  @State @Watch('onFsTick') fsTick: number = 0;

  @State drawer: boolean = false;
  @State webOpen: boolean = false;
  @State backDown: boolean = false;
  @State webBackDown: boolean = false;

  private disposed: boolean = false;
  private bootInFlight: boolean = false;
  private versionLoaded: boolean = false;
  private logSeq: number = 0;
  private timer: number = -1;
  private pTimer: number = -1;
  private pendingTimers: Set<number> = new Set<number>();
  private wc: webview.WebviewController = new webview.WebviewController();
  private lastBackAt: number = 0;

  private schedule(fn: () => void, ms: number): number {
    if (this.disposed) {
      return -1;
    }
    const id: number = setTimeout(() => {
      this.pendingTimers.delete(id);
      if (!this.disposed) {
        fn();
      }
    }, ms);
    this.pendingTimers.add(id);
    return id;
  }

  private sleepCancellable(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      if (this.disposed) {
        resolve();
        return;
      }
      const id: number = setTimeout(() => {
        this.pendingTimers.delete(id);
        resolve();
      }, ms);
      this.pendingTimers.add(id);
    });
  }

  private stopPulseTimer(): void {
    if (this.pTimer !== -1) {
      clearInterval(this.pTimer);
      this.pTimer = -1;
    }
  }

  private startPulseTimer(): void {
    this.stopPulseTimer();
    this.pTimer = setInterval(() => {
      if (this.disposed || !this.booting) {
        this.stopPulseTimer();
        return;
      }
      this.getUIContext().animateTo({
        duration: 750,
        curve: Curve.EaseInOut
      }, () => {
        this.pulse = this.pulse > 1 ? 1 : 1.08;
      });
    }, 750);
  }

  private errMsg(e: Object): string {
    const be: BusinessError = e as BusinessError;
    if (be !== null && be !== undefined && typeof be.message === 'string' && be.message.length > 0) {
      return be.message;
    }
    return `${e}`;
  }

  async applySafeArea(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      if (this.disposed) {
        return;
      }
      const uiCtx = this.getUIContext();
      const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const nav: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const cut: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      AppStorage.setOrCreate('safeTop', uiCtx.px2vp(sys.topRect.height));
      AppStorage.setOrCreate('safeBottom', uiCtx.px2vp(nav.bottomRect.height));
      AppStorage.setOrCreate('safeLeft', uiCtx.px2vp(Math.max(sys.leftRect.width, cut.leftRect.width)));
      AppStorage.setOrCreate('safeRight', uiCtx.px2vp(Math.max(sys.rightRect.width, cut.rightRect.width)));
    } catch (e) {
      // 忽略窗口查询失败
    }
  }

  async applyImmersive(hideBars: boolean): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      if (this.disposed) {
        return;
      }
      await win.setWindowLayoutFullScreen(true);
      await win.setWindowSystemBarEnable(hideBars ? [] : ['status', 'navigation']);
      this.schedule(() => {
        this.applySafeArea();
      }, 180);
    } catch (e) {
      // 忽略窗口设置失败
    }
  }

  async setBarColor(dark: boolean): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      if (this.disposed) {
        return;
      }
      await win.setWindowSystemBarProperties({
        statusBarContentColor: dark ? '#FFFFFF' : '#182431',
        navigationBarContentColor: dark ? '#FFFFFF' : '#182431'
      });
    } catch (e) {
      // 忽略
    }
  }

  // 统一根据当前界面栈计算系统栏显隐与图标颜色，杜绝宽窄屏/全屏/抽屉间状态打架
  private syncBars(): void {
    const overlayOpen: boolean = this.drawer || this.webOpen || this.booting;
    const playerFullScreen: boolean = !overlayOpen && (this.fs || (!this.isWide() && this.showPlayer));
    this.setBarColor(playerFullScreen);
    this.applyImmersive(playerFullScreen);
  }

  onFsTick() {
    this.setFullscreen(!this.fs);
  }

  // 进入/退出全屏。窄屏（竖持手机）进入全屏时把屏幕转到横屏：
  // AUTO_ROTATION_LANDSCAPE 在横屏与反向横屏间随传感器切换，不受控制中心旋转锁影响，锁了竖屏也能横过来看。
  // 退出时恢复为跟随系统。大屏本来就是横向布局，只切换是否隐藏文件列表，不旋转。
  private setFullscreen(on: boolean): void {
    if (on === this.fs) {
      return;
    }
    if (on && !this.isWide()) {
      this.rotatedForFs = true;
      this.setOrientation(window.Orientation.AUTO_ROTATION_LANDSCAPE);
    } else if (!on && this.rotatedForFs) {
      this.rotatedForFs = false;
      this.setOrientation(window.Orientation.UNSPECIFIED);
    }
    this.getUIContext().animateTo({
      curve: SPRING_PAGE
    }, () => {
      this.fs = on;
    });
    this.syncBars();
  }

  private async setOrientation(o: window.Orientation): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      if (this.disposed) {
        return;
      }
      await win.setPreferredOrientation(o);
    } catch (e) {
      diagWarn('Index', `setPreferredOrientation(${o}) failed: ${this.errMsg(e as Object)}`);
    }
  }

  aboutToAppear() {
    this.disposed = false;
    this.syncBars();
    this.applySafeArea();
    this.startPulseTimer();

    // 延后一拍启动异步加载，保证 Splash 首帧立即绘制，绝不在主线程同步 dlopen 150MB .so
    this.schedule(() => {
      this.boot();
    }, 30);

    this.timer = setInterval(() => {
      if (this.disposed) {
        return;
      }
      const fg: boolean | undefined = AppStorage.get<boolean>('appForeground');
      if (fg === false) {
        return;
      }
      this.refreshState();
    }, 3000);
  }

  aboutToDisappear() {
    this.disposed = true;
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    this.stopPulseTimer();
    this.pendingTimers.forEach((id: number) => {
      clearTimeout(id);
    });
    this.pendingTimers.clear();
  }

  async boot(): Promise<void> {
    if (this.bootInFlight || this.disposed) {
      return;
    }
    this.bootInFlight = true;
    this.booting = true;
    this.bootErr = '';
    this.bootMsg = '正在启动内核';
    this.startPulseTimer();
    const t0: number = Date.now();
    try {
      const runningCode: number = await hego.olRunningAsync();
      if (this.disposed) {
        return;
      }
      if (runningCode !== 1) {
        const dir: string = this.dataDir();
        // 先读取上次崩溃日志再启动（启动会轮转并重置 stderr 文件），仅在出现真实 panic/fatal 时告警
        const prevCrash: string = hego.olCrashLog(dir);
        if (prevCrash.length > 0 && /panic:|fatal error:|SIGSEGV|SIGABRT|runtime error:/i.test(prevCrash)) {
          const clean: string = prevCrash.replace(/\x1b\[[0-9;]*m/g, '').trim();
          this.push('上次内核异常：' + clean.substring(0, 180), false);
        }
        const r: number = await hego.olStartAsync(dir);
        if (this.disposed) {
          return;
        }
        this.push(`自动启动内核 → ${r}（0 成功）`, r === 0);
        if (r !== 0) {
          // 保持 booting = true，让 Splash 展示错误与「重试」按钮
          this.bootErr = `内核启动失败（code ${r}）`;
          this.stopPulseTimer();
          return;
        }
      } else {
        this.push('内核已在运行', true);
      }
      this.bootMsg = '正在加载存储';
      for (let i = 0; i < 30; i++) {
        if (this.disposed) {
          return;
        }
        if (await ping()) {
          const spent: number = Date.now() - t0;
          if (spent < 900) {
            await this.sleepCancellable(900 - spent);
          }
          if (this.disposed) {
            return;
          }
          this.running = true;
          const ver: string = await hego.olVersionAsync();
          if (this.disposed) {
            return;
          }
          if (ver.length > 0) {
            this.version = ver;
            this.versionLoaded = true;
          }
          this.bootMsg = '就绪';
          this.booting = false;
          this.stopPulseTimer();
          this.syncBars();
          return;
        }
        if (i === 8) {
          this.bootMsg = '正在等待服务响应';
        }
        await this.sleepCancellable(400);
      }
      this.bootErr = '服务启动超时，点重试再来一次';
      this.stopPulseTimer();
    } catch (e) {
      this.bootErr = '启动异常：' + this.errMsg(e as Object);
      this.stopPulseTimer();
    } finally {
      this.bootInFlight = false;
    }
  }

  // 双栏布局按窗口宽度判断，阈值 600vp 对应系统 WidthBreakpoint.WIDTH_MD。
  // 原先按“宽大于高”判断，折叠屏展开（近正方形）和竖放平板会被当成手机用单栏。
  // 横屏手机宽度通常也超过 600vp，仍走双栏，与原行为一致。
  isWide(): boolean {
    return this.rootW >= WIDE_MIN_VP;
  }

  // 双栏且未全屏时，播放器只占文件列表右侧
  private playerSplit(): boolean {
    return this.isWide() && !this.fs;
  }

  // 文件列表宽度随窗口变宽，大屏上不至于只占一小条
  private browserWidth(): number {
    return this.rootW >= 1200 ? 400 : 340;
  }

  async refreshState(): Promise<void> {
    if (this.disposed || this.bootInFlight) {
      return;
    }
    try {
      const up: boolean = (await hego.olRunningAsync()) === 1;
      if (this.disposed) {
        return;
      }
      if (up !== this.running) {
        this.running = up;
        this.push(up ? '服务已就绪：http://127.0.0.1:5244' : '服务已停止', up);
      }
      if (up && !this.versionLoaded) {
        const v: string = await hego.olVersionAsync();
        if (!this.disposed && v.length > 0) {
          this.version = v;
          this.versionLoaded = true;
        }
      }
    } catch (e) {
      // 忽略探活失败
    }
  }

  dataDir(): string {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return '';
    }
    return ctx.filesDir + '/openlist';
  }

  push(text: string, ok: boolean = true) {
    if (ok) {
      diagInfo('Index', text);
    } else {
      diagWarn('Index', text);
    }
    const d: Date = new Date();
    const hh: string = d.getHours() < 10 ? '0' + d.getHours() : '' + d.getHours();
    const mm: string = d.getMinutes() < 10 ? '0' + d.getMinutes() : '' + d.getMinutes();
    const ss: string = d.getSeconds() < 10 ? '0' + d.getSeconds() : '' + d.getSeconds();
    const line: LogLine = { id: ++this.logSeq, text: `${hh}:${mm}:${ss}  ${text}`, ok: ok };
    const next: LogLine[] = [line];
    this.logs = next.concat(this.logs).slice(0, 40);
  }

  private showToast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: msg, duration: 2400 });
    } catch (e) {
      // 忽略 Toast 异常
    }
  }

  async exportDiagnostics(mode: 'save' | 'share'): Promise<void> {
    if (this.exporting || this.disposed) {
      return;
    }
    const hostCtx: common.UIAbilityContext | undefined =
      this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (hostCtx === undefined) {
      this.showToast('无法获取应用上下文');
      return;
    }
    this.exporting = true;
    try {
      const snap: RuntimeSnapshot = {
        running: this.running,
        version: this.version,
        bootErr: this.bootErr,
        path: this.path,
        playTitle: this.playTitle,
        rootW: this.rootW,
        rootH: this.rootH,
        safeTop: this.safeTop,
        safeBottom: this.safeBottom,
        uiLogs: this.logs.map((l: LogLine) => l.text)
      };
      const fileName: string = makeReportFileName();
      const report: string = await buildBugReport(hostCtx, snap);
      if (this.disposed) {
        return;
      }
      let res: ExportResult;
      if (mode === 'share') {
        try {
          res = await shareBugReport(hostCtx, report, fileName);
        } catch (shareErr) {
          if (this.disposed) {
            return;
          }
          this.showToast('系统分享暂不可用，已切换为保存文件');
          res = await saveBugReportToFile(hostCtx, report, fileName);
        }
      } else {
        res = await saveBugReportToFile(hostCtx, report, fileName);
      }
      if (this.disposed) {
        return;
      }
      this.showToast(res.message);
      if (res.ok) {
        this.push(res.message, true);
      }
    } catch (e) {
      const msg: string = '导出诊断文件失败：' + this.errMsg(e as Object);
      this.push(msg, false);
      this.showToast(msg);
    } finally {
      if (!this.disposed) {
        this.exporting = false;
      }
    }
  }

  async startService(): Promise<void> {
    if (this.busy || this.disposed) {
      return;
    }
    this.busy = true;
    try {
      const r: number = await hego.olStartAsync(this.dataDir());
      if (this.disposed) {
        return;
      }
      this.push(`启动服务 → ${r}（0 成功）`, r === 0);
      if (r === 0) {
        const ver: string = await hego.olVersionAsync();
        if (!this.disposed && ver.length > 0) {
          this.version = ver;
          this.versionLoaded = true;
        }
      }
    } catch (e) {
      this.push('启动异常: ' + this.errMsg(e as Object), false);
    }
    this.schedule(() => {
      this.busy = false;
      this.refreshState();
    }, 800);
  }

  async stopService(): Promise<void> {
    if (this.busy || this.disposed) {
      return;
    }
    this.busy = true;
    try {
      const r: number = await hego.olStopAsync();
      if (this.disposed) {
        return;
      }
      this.push(`停止服务 → ${r}`, r === 0);
    } catch (e) {
      this.push('停止异常: ' + this.errMsg(e as Object), false);
    }
    this.schedule(() => {
      this.busy = false;
      this.refreshState();
    }, 600);
  }

  onPickFile(url: string, title: string, dir?: string) {
    this.playUrl = url;
    this.playTitle = title;
    this.playDir = dir !== undefined ? dir : this.path;
    if (!this.isWide()) {
      this.showPlayer = true;
    }
    this.syncBars();
  }

  private closePlayer(): void {
    this.showPlayer = false;
    this.playUrl = '';
    this.playTitle = '';
    if (this.rotatedForFs) {
      this.rotatedForFs = false;
      this.setOrientation(window.Orientation.UNSPECIFIED);
    }
    this.fs = false;
    this.syncBars();
  }

  // ---------- 启动页与设置抽屉 ----------

  @Builder
  Splash() {
    Column() {
      Stack() {
        Circle({ width: 104, height: 104 }).fill('#140A59F7')
        SymbolGlyph($r('sys.symbol.play_round_triangle_fill')).fontSize(46).fontColor([BLUE])
      }
      .width(104)
      .height(104)
      .scale({ x: this.pulse, y: this.pulse })

      Text('Oplayer').fontSize(24).fontWeight(FontWeight.Bold).fontColor(TEXT).margin({ top: 22 })
      Text('本地 OpenList 媒体服务').fontSize(13).fontColor(TEXT3).margin({ top: 4 })

      if (this.bootErr.length === 0) {
        LoadingProgress().width(32).height(32).color(BLUE).margin({ top: 44 })
        Text(this.bootMsg).fontSize(13).fontColor(TEXT3).margin({ top: 10 })
      } else {
        Row() {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle')).fontSize(16).fontColor(['#E84026'])
          Text(this.bootErr).fontSize(13).fontColor('#E84026').margin({ left: 6 })
        }
        .margin({ top: 40 })
        .padding({ left: 24, right: 24 })
        Button('重试')
          .fontSize(15)
          .height(42)
          .width(160)
          .borderRadius(21)
          .backgroundColor(BLUE)
          .fontColor('#FFFFFF')
          .margin({ top: 20 })
          .onClick(() => {
            this.boot();
          })
        Button(this.exporting ? '正在打包日志...' : '导出诊断文件')
          .fontSize(14)
          .height(40)
          .width(160)
          .borderRadius(20)
          .backgroundColor('#0D000000')
          .fontColor(TEXT)
          .enabled(!this.exporting)
          .margin({ top: 12 })
          .onClick(() => {
            this.exportDiagnostics('save');
          })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  SettingRow(title: string, value: string) {
    Row() {
      Text(title).fontSize(15).fontColor(TEXT).layoutWeight(1)
      Text(value).fontSize(14).fontColor(TEXT3)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: 260 })
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
  }

  @Builder
  SectionTitle(title: string) {
    Text(title)
      .fontSize(13)
      .fontColor(TEXT2)
      .width('100%')
      .padding({ left: 4 })
  }

  @Builder
  Drawer() {
    Column() {
      Row() {
        Column() {
          SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(24).fontColor([TEXT])
        }
        .width(40)
        .height(40)
        .borderRadius(20)
        .backgroundColor(this.backDown ? '#E6E8EA' : Color.Transparent)
        .animation({ curve: SPRING_FAST })
        .justifyContent(FlexAlign.Center)
        .onTouch((e: TouchEvent) => {
          this.backDown = e.type === TouchType.Down;
        })
        .onClick(() => {
          this.drawer = false;
          this.syncBars();
        })
        Text('设置')
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor(TEXT)
          .margin({ left: 12 })
        Blank()
      }
      .width('100%')
      .height(56)
      .padding({ left: 4, right: 16 })

      Scroll() {
        Row() {
          Column({ space: 20 }) {
            Column({ space: 8 }) {
              this.SectionTitle('服务')
              Column() {
                Row() {
                  Column() {
                    Row() {
                      Circle({ width: 8, height: 8 }).fill(this.running ? BLUE : '#C5CBD1')
                      Text('内核服务')
                        .fontSize(15)
                        .fontColor(TEXT)
                        .margin({ left: 8 })
                    }
                    Text(this.running ? `运行中 · ${this.version}` : '已停止')
                      .fontSize(12)
                      .fontColor(TEXT3)
                      .margin({ top: 4, left: 16 })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  .margin({ right: 12 })

                  Button(this.running ? '停止' : '启动')
                    .fontSize(15)
                    .fontColor(this.running ? TEXT : '#FFFFFF')
                    .height(40)
                    .borderRadius(20)
                    .padding({ left: 24, right: 24 })
                    .backgroundColor(this.running ? '#0D000000' : BLUE)
                    .enabled(!this.busy)
                    .onClick(() => {
                      if (this.running) {
                        this.stopService();
                      } else {
                        this.startService();
                      }
                    })
                }
                .width('100%')
                .height(72)
                .padding({ left: 16, right: 16 })
              }
              .width('100%')
              .backgroundColor(CARD)
              .borderRadius(16)
            }
            .width('100%')

            Column({ space: 8 }) {
              this.SectionTitle('连接')
              Column() {
                this.SettingRow('服务地址', '127.0.0.1:5244')
                Divider().color('#0D000000').strokeWidth(0.5).margin({ left: 16, right: 16 })
                Row() {
                  Text('网页版').fontSize(15).fontColor(TEXT).layoutWeight(1)
                  Text('打开').fontSize(14).fontColor(TEXT3)
                  SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor(['#C5CBD1']).margin({ left: 2 })
                }
                .width('100%')
                .height(56)
                .padding({ left: 16, right: 16 })
                .onClick(() => {
                  this.wc = new webview.WebviewController();
                  this.webOpen = true;
                  this.drawer = false;
                  this.syncBars();
                })
              }
              .width('100%')
              .backgroundColor(CARD)
              .borderRadius(16)
            }
            .width('100%')

            Column({ space: 8 }) {
              this.SectionTitle('诊断')
              Column() {
                Row() {
                  Column({ space: 2 }) {
                    Text('分享诊断文件').fontSize(15).fontColor(TEXT)
                    Text('一键发微信 / QQ / 隔空投送').fontSize(12).fontColor(TEXT3)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  Text(this.exporting ? '打包中...' : '分享').fontSize(14).fontColor(this.exporting ? TEXT3 : BLUE)
                  SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor(['#C5CBD1']).margin({ left: 2 })
                }
                .width('100%')
                .height(60)
                .padding({ left: 16, right: 16 })
                .enabled(!this.exporting)
                .onClick(() => {
                  this.exportDiagnostics('share');
                })

                Divider().color('#0D000000').strokeWidth(0.5).margin({ left: 16, right: 16 })

                Row() {
                  Column({ space: 2 }) {
                    Text('导出诊断文件').fontSize(15).fontColor(TEXT)
                    Text('保存 .txt 到本机文件管理').fontSize(12).fontColor(TEXT3)
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  Text(this.exporting ? '打包中...' : '保存').fontSize(14).fontColor(TEXT3)
                  SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor(['#C5CBD1']).margin({ left: 2 })
                }
                .width('100%')
                .height(60)
                .padding({ left: 16, right: 16 })
                .enabled(!this.exporting)
                .onClick(() => {
                  this.exportDiagnostics('save');
                })

                Divider().color('#0D000000').strokeWidth(0.5).margin({ left: 16, right: 16 })

                Row() {
                  Text('运行日志').fontSize(15).fontColor(TEXT).layoutWeight(1)
                  Text('清空')
                    .fontSize(14)
                    .fontColor(this.logs.length > 0 ? BLUE : TEXT3)
                    .padding({ left: 12, top: 6, bottom: 6 })
                    .onClick(() => {
                      this.logs = [];
                    })
                }
                .width('100%')
                .height(56)
                .padding({ left: 16, right: 16 })

                Divider().color('#0D000000').strokeWidth(0.5).margin({ left: 16, right: 16 })

                if (this.logs.length === 0) {
                  Text('暂无日志').fontSize(12).fontColor(TEXT3)
                    .width('100%')
                    .padding({ left: 16, top: 14, bottom: 18 })
                } else {
                  Column({ space: 6 }) {
                    ForEach(this.logs, (l: LogLine) => {
                      Text(l.text)
                        .fontSize(12)
                        .lineHeight(18)
                        .fontColor(l.ok ? TEXT3 : '#E84026')
                        .width('100%')
                    }, (l: LogLine) => `${l.id}`)
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 12, bottom: 16 })
                }
              }
              .width('100%')
              .backgroundColor(CARD)
              .borderRadius(16)

              Text('诊断包包含设备信息、崩溃堆栈、Go/mpv 与应用日志，已自动脱敏不含密码与网盘 Cookie。')
                .fontSize(12)
                .lineHeight(17)
                .fontColor(TEXT3)
                .width('100%')
                .padding({ left: 4, right: 4 })
            }
            .width('100%')
          }
          .width('100%')
          .constraintSize({ maxWidth: 620 })
          .padding({ left: 16, right: 16 })
          .margin({ top: 8, bottom: 24 })
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG)
    .padding({ top: this.safeTop, bottom: this.safeBottom })
  }

  // 返回键按可视 Z 轴顺序严格逐层关闭：设置抽屉 → 网页版 → 重命名弹窗 → 全屏 → 播放器 → 上级目录 → 双击退出
  onBackPress(): boolean {
    if (this.drawer) {
      this.drawer = false;
      this.syncBars();
      return true;
    }
    if (this.webOpen) {
      try {
        if (this.wc.accessBackward()) {
          this.wc.backward();
          return true;
        }
      } catch (e) {
        // 退回关闭 WebView
      }
      this.webOpen = false;
      this.syncBars();
      return true;
    }
    if (this.renameOpen) {
      this.renameOpen = false;
      return true;
    }
    if (this.fs) {
      this.setFullscreen(false);
      return true;
    }
    if (this.showPlayer || this.playUrl.length > 0) {
      this.closePlayer();
      return true;
    }
    if (this.path.length > 1) {
      const cut: number = this.path.lastIndexOf('/');
      this.path = cut > 0 ? this.path.substring(0, cut) : '/';
      return true;
    }
    const now: number = Date.now();
    if (now - this.lastBackAt < 2000) {
      return false;
    }
    this.lastBackAt = now;
    try {
      this.getUIContext().getPromptAction().showToast({ message: '再按一次退出' });
    } catch (e) {
      // 忽略
    }
    return true;
  }

  build() {
    Stack() {
      if (this.booting) {
        Column() {
          this.Splash()
        }
        .width('100%')
        .height('100%')
        .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_PAGE }))
      } else if (this.isWide()) {
        Row() {
          if (!this.fs) {
            Row() {
              FileBrowser({
                path: $path,
                renameOpen: $renameOpen,
                onPlay: (u: string, t: string, d: string) => {
                  this.onPickFile(u, t, d);
                },
                onSettings: () => {
                  this.drawer = true;
                  this.syncBars();
                }
              })
                .width(this.browserWidth())
              Divider().vertical(true).color('#E3E1D9').strokeWidth(0.5)
            }
            .height('100%')
            .transition(TransitionEffect.translate({ x: -(this.browserWidth() + 20) })
              .combine(TransitionEffect.OPACITY)
              .animation({ curve: SPRING_PAGE }))
          }
          if (this.playUrl.length === 0) {
            Column() {
              SymbolGlyph($r('sys.symbol.play_round_rectangle')).fontSize(72).fontColor(['#C5CBD1'])
              Text('选一个视频开始播放').fontSize(16).fontColor(TEXT2).margin({ top: 20 })
              Text('左侧点文件夹进入，点视频直接播放').fontSize(12.5).fontColor(TEXT3).margin({ top: 6 })
            }
            .layoutWeight(1)
            .height('100%')
            .justifyContent(FlexAlign.Center)
            .backgroundColor(BG)
          }
        }
        .width('100%')
        .height('100%')
        .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_PAGE }))
      } else {
        FileBrowser({
          path: $path,
          renameOpen: $renameOpen,
          onPlay: (u: string, t: string, d: string) => {
            this.onPickFile(u, t, d);
          },
          onSettings: () => {
            this.drawer = true;
            this.syncBars();
          }
        })
          .width('100%')
          .height('100%')
          .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_PAGE }))
      }

      // 播放器只有一个实例，放在宽/窄布局分支之外。原先两种布局各建一个 PlayerPane，
      // 旋转屏幕或点全屏导致布局切换时会销毁重建播放器，视频从头重新加载。
      if (!this.booting && this.playUrl.length > 0 && (this.isWide() || this.showPlayer)) {
        PlayerPane({
          srcUrl: this.playUrl,
          srcTitle: this.playTitle,
          srcDir: this.playDir,
          embedded: this.isWide(),
          fullscreen: this.fs,
          fsTick: $fsTick,
          onEpisode: (url: string, title: string) => {
            this.onPickFile(url, title, this.playDir);
          },
          onClose: () => {
            this.closePlayer();
          }
        })
          .width(this.playerSplit() ? this.rootW - this.browserWidth() - 0.5 : '100%')
          .height('100%')
          .position({ left: this.playerSplit() ? this.browserWidth() + 0.5 : 0, top: 0 })
          .transition(TransitionEffect.translate({ y: SHIFT_LG })
            .combine(TransitionEffect.OPACITY)
            .animation({ curve: SPRING_PAGE }))
      }

      if (this.webOpen) {
        Column() {
          Stack({ alignContent: Alignment.Center }) {
            Text('网页版')
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor(TEXT)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '56%' })

            Row() {
              Column() {
                SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(24).fontColor([TEXT])
              }
              .width(40)
              .height(40)
              .borderRadius(20)
              .backgroundColor(this.webBackDown ? '#E6E8EA' : Color.Transparent)
              .animation({ curve: SPRING_FAST })
              .justifyContent(FlexAlign.Center)
              .onTouch((e: TouchEvent) => {
                this.webBackDown = e.type === TouchType.Down;
              })
              .onClick(() => {
                this.webOpen = false;
                this.syncBars();
              })

              Blank()

              Column() {
                SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(22).fontColor([TEXT])
              }
              .width(40)
              .height(40)
              .borderRadius(20)
              .justifyContent(FlexAlign.Center)
              .onClick(() => {
                try {
                  this.wc.refresh();
                } catch (e) {
                  // 忽略
                }
              })
            }
            .width('100%')
          }
          .width('100%')
          .height(56)
          .padding({ left: 4, right: 12 })
          .backgroundColor(CARD)

          Divider().color('#0D000000').strokeWidth(0.5)

          Web({ src: 'http://127.0.0.1:5244', controller: this.wc })
            .javaScriptAccess(true)
            .domStorageAccess(true)
            .onLoadIntercept((event) => {
              const reqUrl: string = event.data.getRequestUrl();
              return !isAllowedWebUrl(reqUrl);
            })
            .layoutWeight(1)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#FFFFFF')
        .padding({ top: this.safeTop, bottom: this.safeBottom })
        .transition(TransitionEffect.translate({ y: SHIFT_MD })
          .combine(TransitionEffect.OPACITY)
          .animation({ curve: SPRING_PAGE }))
      }

      if (this.drawer) {
        Column() {
          this.Drawer()
        }
        .width('100%')
        .height('100%')
        .transition(TransitionEffect.translate({ x: -SHIFT_MD })
          .combine(TransitionEffect.OPACITY)
          .animation({ curve: SPRING_PAGE }))
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(BG)
    .onAreaChange((_o: Area, n: Area) => {
      const w: number = Number(n.width);
      const h: number = Number(n.height);
      const wasWide: boolean = this.isWide();
      this.rootW = w;
      this.rootH = h;
      const nowWide: boolean = this.isWide();
      if (wasWide && !nowWide && this.playUrl.length > 0) {
        this.showPlayer = true;
      } else if (!wasWide && nowWide) {
        this.showPlayer = false;
      }
      this.applySafeArea();
      this.syncBars();
    })
  }
}
