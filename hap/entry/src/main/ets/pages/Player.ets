import { media } from '@kit.MediaKit';
import { audio } from '@kit.AudioKit';
import { window } from '@kit.ArkUI';
import { diagInfo, diagWarn, setDiagPlayState } from '../common/DiagLog';
import { SPRING_UI, SPRING_FAST, SHIFT_SM } from '../common/Motion';
import {
  SubCue,
  SubStyle,
  DEFAULT_STYLE,
  parseSubtitle,
  buildSubtitleIndex,
  findActiveCues
} from '../common/Subtitle';
import { fsList, fsListAll, fsGet, joinPath, fetchText, decodeText, isVideo } from '../common/OpenList';
import { fileIo, picker } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { preferences } from '@kit.ArkData';
import { http } from '@kit.NetworkKit';
import mpv from 'libmpvbridge.so';
import hego from 'libhego.so';
import { TrackInfo, HistRecord, MarkRecord, fmtClock, fmtDelta } from '../player/PlayerTypes';
import { SubtitleOverlay } from '../player/SubtitleOverlay';
import { PlayerTopBar, PlayerBottomBar, PlayerHud } from '../player/PlayerControls';
import { PlayerSettingsPanel } from '../player/PlayerSettingsPanel';

const MAX_SUBTITLE_BYTES: number = 10 * 1024 * 1024;
const PREFETCH_BASE: string = 'http://127.0.0.1:5247';
const SWIPE_SEEK_MAX_SEC: number = 60;
const SWIPE_SEEK_DUR_RATIO: number = 0.45;

@Component
export struct PlayerPane {
  @Prop @Watch('onSrcChanged') srcUrl: string;
  @Prop @Watch('onTitleChanged') srcTitle: string;
  @Prop @Watch('onDirChanged') srcDir: string = '';
  @Prop embedded: boolean = false;
  @Prop @Watch('onFullscreenChanged') fullscreen: boolean = false;
  @StorageProp('safeTop') @Watch('onSafeAreaChanged') safeTop: number = 0;
  @StorageProp('safeBottom') @Watch('onSafeAreaChanged') safeBottom: number = 0;
  @StorageProp('safeLeft') safeLeft: number = 0;
  @StorageProp('safeRight') safeRight: number = 0;
  @Link fsTick: number;
  onClose: () => void = () => {
  };
  onEpisode: (url: string, title: string) => void = () => {
  };

  private xc: XComponentController = new XComponentController();
  private player: media.AVPlayer | undefined = undefined;
  private win: window.Window | undefined = undefined;
  private keepScreenOn: boolean = false;
  private desiredKeepScreen: boolean = false;

  // 生命周期守卫
  private disposed: boolean = false;
  private loadGen: number = 0;
  private activeTimers: Set<number> = new Set<number>();
  private histLoadPromise: Promise<void> | undefined = undefined;
  private pfToken: string = '';

  // 播放状态
  @State url: string = '';
  @State title: string = '播放';
  @State status: string = '';
  @State pos: number = 0;
  @State dur: number = 0;
  @State paused: boolean = false;
  @State mode: string = 'av';
  @State videoW: number = 0;
  @State videoH: number = 0;

  // 非渲染运行态
  private ready: boolean = false;
  private decoder: string = 'auto';
  private resumeAt: number = 0;
  private hwdec: string = '';
  private aid: number = 0;
  private sid: number = 0;
  private buffered: number = 0;
  private vol: number = 1.0;
  private bright: number = 0.5;
  private scrubDelta: number = 0;
  private pendingSeekPlay: boolean = false;

  // UI 控制状态
  @State uiVisible: boolean = true;
  @State locked: boolean = false;
  @State unlockTipVisible: boolean = false;
  @State panel: boolean = false;
  @State panelView: string = 'main';
  @State loadStuck: boolean = false;
  @State switching: boolean = false;
  @State switchTip: string = '正在打开';
  @State switchFailed: boolean = false;
  @State speed: number = 1.0;
  @State fit: string = 'fit';
  @State loop: boolean = false;
  @State audioTracks: TrackInfo[] = [];
  @State subTracks: TrackInfo[] = [];
  @State audioCur: number = 0;
  @State subCur: number = -1;
  @State compat: boolean = false;
  @State boostLocked: boolean = false;

  // 手势 HUD
  @State hud: string = '';
  @State hudVisible: boolean = false;
  @State hudRatio: number = 0;
  @State hudKind: string = '';

  // 字幕态
  @State subText: string = '';
  @State subStyle: SubStyle = DEFAULT_STYLE;
  @State hasExternalSub: boolean = false;
  private subCues: SubCue[] = [];
  private subMaxEnd: number[] = [];
  private subTimer: number = -1;
  private subEndMs: number = 0;

  // 定时器句柄
  private unlockTipTimer: number = -1;
  private prepareTimer: number = -1;
  private overlayTimer: number = -1;
  private hudTimer: number = -1;
  private scrubHudTimer: number = -1;
  private outroCloseTimer: number = -1;
  private statsTimer: number = -1;
  private timer: number = -1;
  private uitimer: number = -1;
  private tapTimer: number = -1;
  private lpTimer: number = -1;
  private fsTimer: number = -1;

  private switchAt: number = 0;
  private deadTicks: number = 0;
  private stuckAt: number = 0;
  private everPlayed: boolean = false;
  private mpvResumeApplied: boolean = false;
  @State stCache: number = 0;
  @State stSpeed: number = 0;
  @State stW: number = 0;
  @State stH: number = 0;

  // 播放记录与片头片尾
  private prefs: preferences.Preferences | undefined = undefined;
  private hist: Map<string, number> = new Map<string, number>();
  private lastHistSave: number = 0;
  private static readonly COMPAT_KEY: string = 'cfg|compat';

  private epFiles: string[] = [];
  private epDir: string = '';
  private epBusy: boolean = false;

  private introMap: Map<string, number> = new Map<string, number>();
  private outroMap: Map<string, number> = new Map<string, number>();
  @State introEnd: number = 0;
  @State outroFromEnd: number = 0;
  private introSkipped: boolean = false;
  private outroDone: boolean = false;

  private subBroken: boolean = false;
  // 已对哪个文件尝试过“屏蔽字幕轨重开”。按文件记录而非布尔值：switchSource() 会经 loadMarks() 重置每集状态，
  // 布尔值会在重开时被清掉，导致字幕类错误无限重开。
  private subMuteTriedKey: string = '';
  private subBrokenKeys: Set<string> = new Set<string>();
  // 自动重连计数按片源统计，不能在 resetPlayState() 里清零（重连本身就走 switchSource），否则上限永远达不到。
  private avAutoRetryCount: number = 0;
  private avLastRetryAt: number = 0;
  private avRetryUrl: string = '';
  private statsBusy: boolean = false;
  private pausedByInterrupt: boolean = false;

  // 统计信息
  @State vCodec: string = '';
  @State vFps: number = 0;
  @State pfCachedMB: number = 0;
  @State pfSpeed: number = 0;
  @State pfReadMB: number = 0;
  @State pfTotalMB: number = 0;

  private wantSub: boolean = false;
  private subAuto: boolean = true;
  private boostActive: boolean = false;
  @State vw: number = 0;
  @State vh: number = 0;
  private pendingSurfaceId: string = '';

  // 手势状态
  private activeTouchId: number = -1;
  private lastTapAt: number = 0;
  private tDownX: number = 0;
  private tDownY: number = 0;
  private tMoved: boolean = false;
  private lpFired: boolean = false;
  private gStartX: number = 0;
  private gStartPos: number = 0;
  private gStartVol: number = 1.0;
  private gStartBright: number = 0.5;
  private gAxis: string = '';
  private gSeekTo: number = 0;
  private lastTouchIpcAt: number = 0;

  @State scrubDraft: number = -1;
  private scrubFrom: number = 0;
  private jumpSum: number = 0;
  private jumpAt: number = 0;

  private logWarn(msg: string): void {
    diagWarn('Player', msg);
  }

  private syncDiagState(): void {
    setDiagPlayState(this.mode, this.decoder, this.status, this.resLabel());
  }

  private schedule(fn: () => void, ms: number): number {
    if (this.disposed) {
      return -1;
    }
    const id: number = setTimeout(() => {
      this.activeTimers.delete(id);
      if (!this.disposed) {
        fn();
      }
    }, ms);
    this.activeTimers.add(id);
    return id;
  }

  private cancelTimer(id: number): number {
    if (id !== -1) {
      clearTimeout(id);
      this.activeTimers.delete(id);
    }
    return -1;
  }

  private clearAllPendingTimers(): void {
    this.activeTimers.forEach((id: number) => {
      clearTimeout(id);
    });
    this.activeTimers.clear();
    this.unlockTipTimer = -1;
    this.prepareTimer = -1;
    this.overlayTimer = -1;
    this.hudTimer = -1;
    this.scrubHudTimer = -1;
    this.outroCloseTimer = -1;
    this.uitimer = -1;
    this.tapTimer = -1;
    this.lpTimer = -1;
    this.fsTimer = -1;
    this.subTimer = -1;
  }

  private getPrefetchToken(): string {
    if (this.pfToken.length === 0) {
      try {
        this.pfToken = hego.olPrefetchToken();
      } catch (e) {
        this.logWarn(`olPrefetchToken failed: ${(e as Error).message}`);
      }
    }
    return this.pfToken;
  }

  private persistPref(op: (pf: preferences.Preferences) => Promise<void>): void {
    const pf: preferences.Preferences | undefined = this.prefs;
    if (pf === undefined) {
      return;
    }
    op(pf).then(() => pf.flush()).catch((e: BusinessError) => {
      this.logWarn(`prefs persist failed: ${e.message ?? ''}`);
    });
  }

  private closePanel(): void {
    this.stopStatsTimer();
    this.panel = false;
    this.panelView = 'main';
  }

  private clearExternalSubtitles(): void {
    this.subCues = [];
    this.subMaxEnd = [];
    this.hasExternalSub = false;
    this.subStyle = DEFAULT_STYLE;
    this.subText = '';
    this.subEndMs = 0;
    this.subTimer = this.cancelTimer(this.subTimer);
  }

  aboutToAppear() {
    this.disposed = false;
    this.histLoadPromise = this.loadHistAll();
    if (this.srcUrl.length > 0) {
      this.url = this.srcUrl;
      this.applyTitle(this.srcTitle);
      this.loadSidecarSubtitle();
    }
    const ctx = this.getUIContext().getHostContext();
    if (ctx !== undefined) {
      window.getLastWindow(ctx).then((w: window.Window) => {
        if (this.disposed) {
          return;
        }
        this.win = w;
        try {
          const br: number = w.getWindowProperties().brightness;
          this.bright = (Number.isFinite(br) && br >= 0) ? Math.max(0.05, Math.min(1, br)) : 0.5;
        } catch (e) {
          this.bright = 0.5;
        }
        if (this.desiredKeepScreen !== this.keepScreenOn) {
          this.applyKeepScreenOn(this.desiredKeepScreen);
        }
      }).catch((e: BusinessError) => {
        this.logWarn(`getLastWindow failed: ${e.message ?? ''}`);
      });
    }
    this.autoHide();
  }

  aboutToDisappear() {
    this.disposed = true;
    this.loadGen++;
    this.saveHist();
    this.stopTimers();
    this.setKeepScreen(false);
    try {
      mpv.destroy();
    } catch (e) {
      this.logWarn(`mpv.destroy on disappear failed: ${(e as Error).message}`);
    }
    this.releaseAsync();
    if (this.win !== undefined) {
      try {
        this.win.setWindowBrightness(-1);
      } catch (e) {
        this.logWarn(`restore brightness failed: ${(e as Error).message}`);
      }
    }
  }

  applyTitle(t: string) {
    let v: string = t;
    const q: number = v.indexOf('?');
    if (q > 0) {
      v = v.substring(0, q);
    }
    try {
      v = decodeURIComponent(v);
    } catch (e) {
      // 保留原始标题
    }
    this.title = v.length > 0 ? v : '播放';
    this.loadMarks();
    this.loadEpisodes();
  }

  onTitleChanged() {
    this.applyTitle(this.srcTitle);
  }

  onDirChanged() {
    this.loadMarks();
    this.loadEpisodes();
  }

  onSrcChanged() {
    if (this.srcUrl.length === 0) {
      this.loadGen++;
      this.saveHist();
      this.stopTimers();
      this.setKeepScreen(false);
      this.releaseAsync();
      try {
        mpv.destroy();
      } catch (e) {
        this.logWarn(`mpv.destroy on clear failed: ${(e as Error).message}`);
      }
      if (this.win !== undefined) {
        try {
          this.win.setWindowBrightness(-1);
        } catch (e) {
          // 忽略
        }
      }
      this.clearExternalSubtitles();
      this.url = '';
      this.mode = 'av';
      this.ready = false;
      this.paused = false;
      return;
    }
    if (this.url.length === 0) {
      this.url = this.srcUrl;
      this.applyTitle(this.srcTitle);
      this.loadSidecarSubtitle();
      return;
    }
    if (this.url === this.srcUrl) {
      return;
    }
    this.switchSource();
  }

  private streamUrl(u: string): string {
    if (u.indexOf('127.0.0.1:5244/') < 0 && u.indexOf('localhost:5244/') < 0) {
      return u;
    }
    const clean: string = (this.subBroken && !this.compat) ? '&clean=sub' : '';
    const tok: string = this.getPrefetchToken();
    const tokPart: string = tok.length > 0 ? `&tok=${encodeURIComponent(tok)}` : '';
    return `${PREFETCH_BASE}/play?u=${encodeURIComponent(u)}${clean}${tokPart}`;
  }

  async switchSource(): Promise<void> {
    const gen: number = ++this.loadGen;
    this.saveHist();
    this.applyTitle(this.srcTitle);
    this.resetPlayState();
    this.url = this.srcUrl;
    this.loadSidecarSubtitle();

    if (this.mode === 'mpv') {
      this.showSwitchOverlay('正在打开');
      try {
        mpv.load(this.srcUrl);
        if (this.speed !== 1) {
          mpv.command('set', 'speed', this.speed.toFixed(2));
        }
        mpv.command('set', 'loop-file', this.loop ? 'inf' : 'no');
        mpv.command('set', 'volume', Math.round(this.vol * 100).toFixed(0));
        this.setKeepScreen(true);
        this.startProgressTimer(gen);
        this.stuckAt = Date.now();
        this.watchStuck(gen);
        this.schedule(() => {
          if (gen === this.loadGen && this.mode === 'mpv') {
            this.pollTracks(20, gen);
          }
        }, 1200);
        this.waitMpvReady(25000, gen);
      } catch (e) {
        this.status = 'mpv 换片失败';
        this.switchTip = '播放失败，请返回重试';
        this.switchFailed = true;
      }
      return;
    }

    const p: media.AVPlayer | undefined = this.player;
    if (p === undefined) {
      this.showSwitchOverlay('正在打开');
      await this.setup(this.xc.getXComponentSurfaceId(), gen);
      return;
    }
    this.showSwitchOverlay('正在打开');
    try {
      await p.reset();
      if (this.disposed || gen !== this.loadGen || this.player !== p) {
        return;
      }
      p.url = this.streamUrl(this.srcUrl);
      this.armPrepareTimeout(gen);
    } catch (e) {
      if (this.disposed || gen !== this.loadGen) {
        return;
      }
      this.logWarn(`switchSource reset failed: ${(e as Error).message}`);
      this.status = '换片失败，重建播放器';
      await this.releaseAsync();
      if (!this.disposed && gen === this.loadGen) {
        await this.setup(this.xc.getXComponentSurfaceId(), gen);
      }
    }
  }

  resetPlayState() {
    const prevMode: string = this.mode;
    this.stopTimers();
    if (prevMode === 'mpv' && !this.compat) {
      try {
        mpv.destroy();
      } catch (e) {
        this.logWarn(`mpv.destroy on resetPlayState failed: ${(e as Error).message}`);
      }
    }
    this.mode = this.compat ? 'mpv' : 'av';
    this.decoder = this.compat ? 'hard' : 'auto';
    this.clearExternalSubtitles();
    this.wantSub = false;
    this.subAuto = true;
    this.boostActive = false;
    this.boostLocked = false;
    this.loadStuck = false;
    this.everPlayed = false;
    this.mpvResumeApplied = false;
    this.deadTicks = 0;
    this.pos = 0;
    this.dur = 0;
    this.vCodec = '';
    this.vFps = 0;
    this.pfCachedMB = 0;
    this.pfSpeed = 0;
    this.pfReadMB = 0;
    this.pfTotalMB = 0;
    this.stCache = 0;
    this.stSpeed = 0;
    this.stW = 0;
    this.stH = 0;
    this.buffered = 0;
    this.ready = false;
    this.paused = false;
    this.pendingSeekPlay = false;
    this.audioTracks = [];
    this.subTracks = [];
    this.audioCur = 0;
    this.subCur = -1;
    this.aid = 0;
    this.sid = 0;
    this.closePanel();
    this.locked = false;
    this.status = '';
  }

  private lockNow(): void {
    this.locked = true;
    this.uiVisible = false;
    this.closePanel();
    this.showUnlockTip();
  }

  private showUnlockTip(): void {
    this.unlockTipVisible = true;
    this.unlockTipTimer = this.cancelTimer(this.unlockTipTimer);
    this.unlockTipTimer = this.schedule(() => {
      this.unlockTipVisible = false;
      this.unlockTipTimer = -1;
    }, 3000);
  }

  private hideUnlockTip(): void {
    this.unlockTipTimer = this.cancelTimer(this.unlockTipTimer);
    this.unlockTipVisible = false;
  }

  autoHide() {
    this.uitimer = this.cancelTimer(this.uitimer);
    if (this.locked || !this.uiVisible || this.panel) {
      return;
    }
    this.uitimer = this.schedule(() => {
      this.uitimer = -1;
      this.uiVisible = false;
      this.closePanel();
    }, 3500);
  }

  showUi() {
    this.uiVisible = true;
    this.autoHide();
  }

  toggleUi() {
    if (this.locked) {
      this.showUnlockTip();
      return;
    }
    this.uiVisible = !this.uiVisible;
    if (this.uiVisible) {
      this.autoHide();
    } else {
      this.closePanel();
    }
  }

  // ---------- 手势识别 ----------

  private findTouch(e: TouchEvent): TouchObject | undefined {
    const pts: TouchObject[] = e.changedTouches.length > 0 ? e.changedTouches : e.touches;
    if (pts.length === 0) {
      return undefined;
    }
    if (this.activeTouchId >= 0) {
      for (let i = 0; i < pts.length; i++) {
        if (pts[i].id === this.activeTouchId) {
          return pts[i];
        }
      }
      return undefined;
    }
    return pts[0];
  }

  onLayerTouch(e: TouchEvent) {
    if (e.type === TouchType.Down) {
      const pts: TouchObject[] = e.changedTouches.length > 0 ? e.changedTouches : e.touches;
      if (pts.length === 0 || this.activeTouchId >= 0) {
        return;
      }
      const pt: TouchObject = pts[0];
      this.activeTouchId = pt.id;
      this.tDownX = pt.x;
      this.tDownY = pt.y;
      this.tMoved = false;
      this.lpFired = false;
      this.lpTimer = this.cancelTimer(this.lpTimer);
      this.lpTimer = this.schedule(() => {
        this.lpTimer = -1;
        this.lpFired = true;
        this.startBoost();
      }, 380);
      return;
    }

    const pt: TouchObject | undefined = this.findTouch(e);
    if (pt === undefined) {
      return;
    }
    const x: number = pt.x;
    const y: number = pt.y;

    if (e.type === TouchType.Move) {
      const dx: number = x - this.tDownX;
      const dy: number = y - this.tDownY;
      if (!this.tMoved && (Math.abs(dx) > 10 || Math.abs(dy) > 10)) {
        this.tMoved = true;
        if (!this.lpFired) {
          this.lpTimer = this.cancelTimer(this.lpTimer);
        }
        if (!this.locked) {
          this.gStartX = this.tDownX;
          if (this.boostActive) {
            this.gAxis = 'boost';
          } else {
            this.gAxis = '';
            this.gStartPos = this.pos;
            this.gStartVol = this.vol;
            this.gStartBright = this.bright;
            this.gSeekTo = this.pos;
          }
        }
      }
      if (!this.tMoved || this.locked) {
        return;
      }
      if (this.gAxis === 'boost') {
        if (dy > 44) {
          this.lockBoost();
        }
        return;
      }
      if (this.gAxis === '') {
        this.gAxis = Math.abs(dx) > Math.abs(dy) ? 'x' : 'y';
      }
      const w: number = this.vw;
      const h: number = this.vh;
      if (w <= 0 || h <= 0) {
        return;
      }
      if (this.gAxis === 'x') {
        const span: number = this.dur > 0 ? this.dur : 0;
        // 一屏宽度对应的秒数：短片按时长 45%，长片封顶 60s
        const perScreen: number = Math.min(span * SWIPE_SEEK_DUR_RATIO, SWIPE_SEEK_MAX_SEC);
        const delta: number = (dx / w) * perScreen;
        this.gSeekTo = Math.max(0, Math.min(span, this.gStartPos + delta));
        if (this.scrubDraft < 0) {
          this.scrubBegin();
          this.scrubFrom = this.gStartPos;
        }
        this.scrubUpdate(this.gSeekTo);
      } else {
        const now: number = Date.now();
        if (now - this.lastTouchIpcAt < 24) {
          return;
        }
        this.lastTouchIpcAt = now;
        const delta: number = -dy / h;
        if (this.gStartX < w / 2) {
          this.applyBright(this.gStartBright + delta);
          this.showHud('bright', `亮度 ${Math.round(this.bright * 100)}%`, this.bright);
        } else {
          this.applyVolume(this.gStartVol + delta);
          this.showHud('vol', `音量 ${Math.round(this.vol * 100)}%`, this.vol);
        }
      }
      return;
    }

    if (e.type === TouchType.Cancel) {
      this.activeTouchId = -1;
      this.lpTimer = this.cancelTimer(this.lpTimer);
      if (this.lpFired) {
        this.lpFired = false;
        this.endBoost();
      }
      if (this.gAxis !== '') {
        this.gAxis = '';
        this.scrubDraft = -1;
        this.hudVisible = false;
      }
      return;
    }

    if (e.type === TouchType.Up) {
      this.activeTouchId = -1;
      this.lpTimer = this.cancelTimer(this.lpTimer);
      if (this.lpFired) {
        this.lpFired = false;
        this.endBoost();
        return;
      }
      if (this.tMoved) {
        if (!this.locked && this.gAxis !== 'boost') {
          if (this.gAxis === 'x') {
            this.scrubEnd(this.gSeekTo);
          } else {
            this.scheduleHideHud(400);
          }
        }
        this.gAxis = '';
        return;
      }
      const now: number = Date.now();
      if (this.lastTapAt > 0 && now - this.lastTapAt < 420) {
        this.tapTimer = this.cancelTimer(this.tapTimer);
        this.lastTapAt = 0;
        this.handleDoubleTap(x);
        return;
      }
      this.lastTapAt = now;
      this.tapTimer = this.cancelTimer(this.tapTimer);
      this.tapTimer = this.schedule(() => {
        this.tapTimer = -1;
        this.lastTapAt = 0;
        this.toggleUi();
      }, 430);
    }
  }

  handleDoubleTap(x: number) {
    if (this.locked || this.vw <= 0) {
      return;
    }
    const w: number = this.vw;
    if (x < w * 0.3) {
      this.seekBy(-10);
    } else if (x > w * 0.7) {
      this.seekBy(10);
    } else {
      this.togglePlay();
      this.hudToast(this.paused ? '暂停' : '播放', 650);
    }
  }

  private toPlaybackSpeed(rate: number): media.PlaybackSpeed {
    if (rate <= 0.35) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_25_X;
    }
    if (rate <= 0.6) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
    }
    if (rate <= 0.87) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    }
    if (rate <= 1.1) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    }
    if (rate <= 1.35) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    }
    if (rate <= 1.6) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
    }
    if (rate <= 1.87) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    }
    if (rate <= 2.4) {
      return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
    }
    return media.PlaybackSpeed.SPEED_FORWARD_3_00_X;
  }

  applyPlaybackRate(rate: number) {
    if (!Number.isFinite(rate) || rate <= 0) {
      return;
    }
    if (this.mode === 'mpv') {
      try {
        mpv.command('set', 'speed', rate.toFixed(2));
      } catch (e) {
        this.logWarn(`mpv set speed failed: ${(e as Error).message}`);
      }
    } else {
      const p = this.player;
      if (p !== undefined && this.ready) {
        try {
          p.setSpeed(this.toPlaybackSpeed(rate));
        } catch (e) {
          this.logWarn(`av setSpeed failed: ${(e as Error).message}`);
        }
      }
    }
  }

  startBoost() {
    if (this.locked) {
      return;
    }
    if (this.boostLocked) {
      this.boostLocked = false;
      this.speed = 1;
      this.applyPlaybackRate(1);
      this.hudToast('已取消 2 倍速', 900);
      return;
    }
    this.boostActive = true;
    this.applyPlaybackRate(2);
    this.showHud('jump', '2.0x 倍速 · 下拉锁定', 0);
  }

  endBoost() {
    if (!this.boostActive) {
      return;
    }
    this.boostActive = false;
    if (this.boostLocked) {
      this.hudToast('2.0x 已锁定', 900);
    } else {
      this.applyPlaybackRate(this.speed);
      this.hudToast(`恢复 ${this.speed}x`, 900);
    }
  }

  lockBoost() {
    if (this.boostLocked) {
      return;
    }
    this.boostLocked = true;
    this.speed = 2;
    this.showHud('jump', '2.0x 已锁定 · 再长按取消', 0);
  }

  showHud(kind: string, text: string, ratio: number) {
    this.hudTimer = this.cancelTimer(this.hudTimer);
    this.hudKind = kind;
    this.hud = text;
    this.hudRatio = Number.isFinite(ratio) ? Math.max(0, Math.min(1, ratio)) : 0;
    this.hudVisible = true;
  }

  private scheduleHideHud(delayMs: number): void {
    this.hudTimer = this.cancelTimer(this.hudTimer);
    this.hudTimer = this.schedule(() => {
      this.hudTimer = -1;
      this.hudVisible = false;
    }, delayMs);
  }

  private hudToast(text: string, durationMs: number = 1400): void {
    this.showHud('jump', text, 0);
    this.scheduleHideHud(durationMs);
  }

  // ---------- 引擎 1：AVPlayer ----------

  private armPrepareTimeout(gen: number): void {
    this.prepareTimer = this.cancelTimer(this.prepareTimer);
    this.prepareTimer = this.schedule(() => {
      this.prepareTimer = -1;
      if (gen === this.loadGen && !this.ready && this.mode === 'av') {
        this.status = '加载超时，请返回重试';
        this.switchTip = '加载超时';
        this.switchFailed = true;
        this.logWarn(`AVPlayer prepare timeout (20s) gen=${gen}`);
        this.syncDiagState();
      }
    }, 20000);
  }

  private async onXComponentLoaded(): Promise<void> {
    if (this.histLoadPromise !== undefined) {
      try {
        await this.histLoadPromise;
      } catch (e) {
        // 忽略
      }
    }
    if (this.disposed || this.url.length === 0) {
      return;
    }
    const sid: string = this.xc.getXComponentSurfaceId();
    if (sid.length === 0) {
      return;
    }
    const gen: number = ++this.loadGen;
    if (this.compat) {
      this.mode = 'mpv';
      this.showSwitchOverlay('正在打开');
      await this.startMpv(false, gen);
      return;
    }
    if (this.player === undefined) {
      this.mode = 'av';
      await this.setup(sid, gen);
    }
  }

  async setup(surfaceId: string, passedGen?: number): Promise<void> {
    const gen: number = passedGen !== undefined ? passedGen : ++this.loadGen;
    if (this.disposed) {
      return;
    }
    if (this.compat) {
      this.pendingSurfaceId = surfaceId;
      await this.startMpv(this.decoder === 'soft', gen);
      return;
    }
    if (this.player !== undefined) {
      await this.releaseAsync();
      if (this.disposed || gen !== this.loadGen) {
        return;
      }
    }
    try {
      const p: media.AVPlayer = await media.createAVPlayer();
      if (this.disposed || gen !== this.loadGen) {
        p.release().catch(() => {
        });
        return;
      }
      this.player = p;
      this.pendingSurfaceId = surfaceId;

      // 注意：switchSource() 会自增 this.loadGen 并复用同一个 AVPlayer 实例 p（p.reset() → p.url=...），
      // 因此所有持久化在 p 上的事件监听只能校验 this.player === p && this.mode === 'av'，
      // 绝不能与 setup 时的旧闭包 gen 比较，否则切集/换片/重连后所有回调都会被误拦截！
      p.on('stateChange', (state: string) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        const activeGen: number = this.loadGen;
        if (state === 'initialized') {
          p.surfaceId = this.pendingSurfaceId;
          const prep = () => {
            if (this.disposed || this.player !== p || activeGen !== this.loadGen) {
              return;
            }
            p.prepare().catch((e: BusinessError) => {
              if (this.disposed || this.player !== p || activeGen !== this.loadGen) {
                return;
              }
              this.status = 'prepare 失败: ' + (e.message ?? '');
              this.logWarn(`av prepare failed: ${e.message ?? ''}`);
              this.showFailure('系统播放器无法打开，可试兼容模式');
              this.syncDiagState();
            });
          };
          try {
            const st: media.PlaybackStrategy = this.subBroken
              ? {
                  preferredBufferDuration: 6,
                  preferredHdr: true,
                  mutedMediaType: media.MediaType.MEDIA_TYPE_SUBTITLE
                }
              : { preferredBufferDuration: 6, preferredHdr: true };
            const r: ESObject = p.setPlaybackStrategy(st);
            if (r instanceof Promise) {
              (r as Promise<void>).then(prep).catch(prep);
            } else {
              prep();
            }
          } catch (e) {
            prep();
          }
        } else if (state === 'prepared') {
          if (this.subBroken) {
            this.muteSubTracks();
          }
          if (p.duration > 0) {
            this.dur = p.duration / 1000;
          }
          this.ready = true;
          this.prepareTimer = this.cancelTimer(this.prepareTimer);
          this.hideSwitchOverlay();
          diagInfo('Player', `AVPlayer prepared dur=${Math.round(this.dur)}s gen=${activeGen}`);
          this.syncDiagState();

          try {
            p.loop = this.loop;
            p.setVolume(this.vol);
            if (this.speed !== 1) {
              p.setSpeed(this.toPlaybackSpeed(this.speed));
            }
          } catch (e) {
            this.logWarn(`restore av playback opts failed: ${(e as Error).message}`);
          }

          if (this.resumeAt <= 1) {
            const hp: number = this.histPos();
            if (hp > 10 && (this.dur <= 0 || hp < this.dur - 30)) {
              this.resumeAt = hp;
              this.hudToast(`从 ${fmtClock(hp)} 继续`, 1600);
            }
          }
          if (this.introEnd > 0 && !this.introSkipped && this.resumeAt < this.introEnd - 2) {
            this.resumeAt = this.introEnd;
            this.introSkipped = true;
            this.hudToast(`已跳过片头 ${fmtClock(this.introEnd)}`, 1600);
          }

          if (this.resumeAt > 1) {
            const seekMs: number = Math.floor(this.resumeAt * 1000);
            this.resumeAt = 0;
            this.pendingSeekPlay = true;
            try {
              p.seek(seekMs);
            } catch (e) {
              this.pendingSeekPlay = false;
              p.play().catch((err: BusinessError) => {
                this.logWarn(`av play after seek err: ${err.message ?? ''}`);
              });
            }
            this.schedule(() => {
              if (this.pendingSeekPlay && this.player === p && activeGen === this.loadGen) {
                this.pendingSeekPlay = false;
                p.play().catch(() => {
                });
              }
            }, 800);
          } else {
            p.play().catch((err: BusinessError) => {
              this.logWarn(`av play failed: ${err.message ?? ''}`);
            });
          }
          this.loadTracksAv(activeGen);
        } else if (state === 'playing') {
          this.paused = false;
          this.setKeepScreen(true);
          this.autoHide();
          this.hideSwitchOverlay();
        } else if (state === 'paused') {
          this.paused = true;
          this.setKeepScreen(false);
          this.subTimer = this.cancelTimer(this.subTimer);
        } else if (state === 'completed') {
          this.paused = true;
          this.pos = this.dur;
          this.setKeepScreen(false);
          this.showUi();
        }
      });

      p.on('seekDone', () => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        if (this.pendingSeekPlay) {
          this.pendingSeekPlay = false;
          p.play().catch((err: BusinessError) => {
            this.logWarn(`av play on seekDone failed: ${err.message ?? ''}`);
          });
        }
      });

      p.on('audioInterrupt', (info: audio.InterruptEvent) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        if (info.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE ||
          info.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP) {
          if (!this.paused) {
            p.pause().catch(() => {
            });
            this.paused = true;
            // 只有暂停类打断可以在结束后自动恢复，STOP 表示焦点被永久拿走
            this.pausedByInterrupt = info.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE;
            this.setKeepScreen(false);
          }
        } else if (info.hintType === audio.InterruptHint.INTERRUPT_HINT_RESUME) {
          // 来电等打断结束：仅恢复由打断引起的暂停，不覆盖用户手动暂停
          if (this.pausedByInterrupt && this.paused && this.ready) {
            this.pausedByInterrupt = false;
            p.play().catch((err: BusinessError) => {
              this.logWarn(`av resume after interrupt failed: ${err.message ?? ''}`);
            });
          }
        }
      });

      p.on('timeUpdate', (t: number) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        const activeGen: number = this.loadGen;
        const nextPos: number = t / 1000;
        if (this.uiVisible || this.panel || Math.abs(nextPos - this.pos) >= 0.5) {
          this.pos = nextPos;
        }
        const now: number = Date.now();
        if (now - this.lastHistSave > 10000) {
          this.lastHistSave = now;
          this.saveHist(nextPos);
        }
        if (this.status.indexOf('播放错误') >= 0 && nextPos > 0) {
          this.status = '';
        }
        if (this.outroFromEnd > 0 && this.dur > 0 && !this.outroDone &&
          nextPos >= this.dur - this.outroFromEnd) {
          this.outroDone = true;
          this.onOutroReached(activeGen);
        }
        this.syncSubtitle(nextPos);
      });

      p.on('subtitleUpdate', (info: media.SubtitleInfo) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        if (this.subCues.length > 0) {
          return;
        }
        const t: string = info.text !== undefined ? info.text : '';
        this.subTimer = this.cancelTimer(this.subTimer);
        this.subText = t;
        if (t.length > 0) {
          const d: number = info.duration !== undefined && info.duration > 0 ? info.duration : 3000;
          const curMs: number = this.pos * 1000;
          let endMs: number = (info.startTime !== undefined ? info.startTime : curMs) + d;
          if (endMs < curMs + d * 0.5) {
            endMs = curMs + d;
          }
          this.subEndMs = endMs;
          const effectiveRate: number = this.boostActive ? 2.0 : (this.speed > 0 ? this.speed : 1.0);
          if (!this.paused) {
            this.subTimer = this.schedule(() => {
              this.subTimer = -1;
              if (!this.paused && this.subEndMs === endMs) {
                this.subEndMs = 0;
                this.subText = '';
              }
            }, Math.max(400, Math.round(d / effectiveRate) + 600));
          }
        } else {
          this.subEndMs = 0;
        }
      });

      p.on('durationUpdate', (d: number) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        if (d > 0) {
          this.dur = d / 1000;
        }
      });

      p.on('videoSizeChange', (w: number, h: number) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        this.videoW = w;
        this.videoH = h;
      });

      p.on('error', (e: BusinessError) => {
        if (this.disposed || this.player !== p || this.mode !== 'av') {
          return;
        }
        const activeGen: number = this.loadGen;
        this.prepareTimer = this.cancelTimer(this.prepareTimer);
        const msg: string = e.message !== undefined ? e.message : '';
        const subErr: boolean = msg.indexOf('subrip') >= 0 || msg.indexOf('subtitle') >= 0 ||
          msg.indexOf('DEM_FMT_ERR') >= 0;
        if (subErr) {
          const sk: string = this.subKey();
          if (this.subMuteTriedKey !== sk) {
            this.subMuteTriedKey = sk;
            this.subBroken = true;
            this.subBrokenKeys.add(sk);
            this.persistPref((pf) => pf.put(sk, '1'));
            this.status = '';
            this.switchFailed = false;
            this.resumeAt = this.pos > 1 ? this.pos : 0;
            this.schedule(() => {
              if (activeGen === this.loadGen) {
                this.switchSource();
              }
            }, 200);
            return;
          }
          this.switchTip = '音轨或容器系统解不了，可试兼容模式';
          this.switchFailed = true;
          this.switching = true;
          this.status = '';
          return;
        }
        if (e.code === 5400106 || msg.indexOf('unsupport') >= 0) {
          this.status = `读取数据出错 (${e.code})`;
          this.switchTip = '读取数据出错，可能是网络抖动';
          this.switchFailed = true;
          this.switching = true;
          this.logWarn(`AV read/unsupport error ${e.code}: ${msg}`);
          this.syncDiagState();
        } else if (!this.ready) {
          // 起播前失败：此前只隐藏遮罩、在角落显示 10px 小字，用户看到的是黑屏且没有重试入口
          this.status = `播放错误 ${e.code}: ${msg}`;
          this.showFailure(`系统播放器无法打开 (${e.code})，可试兼容模式`);
          this.logWarn(`AV fatal error ${e.code}: ${msg}`);
          this.syncDiagState();
        } else {
          // HarmonyOS AVPlayer 触发 error 后会进入不可逆的 error 终态，必须重建实例才能恢复 play/pause
          const now: number = Date.now();
          if (this.avRetryUrl !== this.srcUrl) {
            this.avRetryUrl = this.srcUrl;
            this.avAutoRetryCount = 0;
          }
          if (now - this.avLastRetryAt > 60000) {
            this.avAutoRetryCount = 0;
          }
          this.ready = false;
          if (this.avAutoRetryCount < 3) {
            this.avAutoRetryCount++;
            this.avLastRetryAt = now;
            this.resumeAt = this.pos > 1 ? this.pos : 0;
            this.logWarn(`AV error ${e.code}, auto-reconnecting (${this.avAutoRetryCount}/3) at ${Math.round(this.resumeAt)}s: ${msg}`);
            this.syncDiagState();
            this.hudToast('网络波动，正在重新连接...', 1800);
            this.schedule(() => {
              if (!this.disposed && activeGen === this.loadGen && this.mode === 'av') {
                this.switchSource();
              }
            }, 400);
          } else {
            this.logWarn(`AV error ${e.code}, retries exhausted: ${msg}`);
            this.status = `网络中断 (${e.code})`;
            this.switchTip = '网络连接中断，请点击重试';
            this.switchFailed = true;
            this.switching = true;
            this.syncDiagState();
          }
        }
      });

      if (this.url.length > 4) {
        p.url = this.streamUrl(this.url);
        this.armPrepareTimeout(gen);
      } else {
        this.status = '没有片源';
      }
    } catch (e) {
      this.status = '创建播放器失败: ' + ((e as BusinessError).message ?? '');
    }
  }

  private detachAvListeners(p: media.AVPlayer): void {
    try {
      p.off('stateChange');
      p.off('seekDone');
      p.off('audioInterrupt');
      p.off('timeUpdate');
      p.off('subtitleUpdate');
      p.off('durationUpdate');
      p.off('videoSizeChange');
      p.off('error');
    } catch (e) {
      // 忽略
    }
  }

  private async releaseAsync(): Promise<void> {
    this.hideUnlockTip();
    this.scrubHudTimer = this.cancelTimer(this.scrubHudTimer);
    this.scrubDraft = -1;
    this.subTimer = this.cancelTimer(this.subTimer);
    this.subEndMs = 0;
    this.pendingSeekPlay = false;
    if (this.player !== undefined) {
      const p: media.AVPlayer = this.player;
      this.player = undefined;
      this.detachAvListeners(p);
      try {
        await p.release();
      } catch (e) {
        this.logWarn(`AVPlayer release error: ${(e as Error).message}`);
      }
    }
  }

  // ---------- 引擎 2：mpv 兼容模式 ----------

  stopTimers() {
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    this.stopStatsTimer();
    this.clearAllPendingTimers();
  }

  showSwitchOverlay(tip: string) {
    this.overlayTimer = this.cancelTimer(this.overlayTimer);
    this.switchTip = tip;
    this.switching = true;
    this.switchFailed = false;
    this.switchAt = Date.now();
  }

  private showFailure(tip: string): void {
    this.overlayTimer = this.cancelTimer(this.overlayTimer);
    this.prepareTimer = this.cancelTimer(this.prepareTimer);
    this.switchTip = tip;
    this.switchFailed = true;
    this.switching = true;
  }

  hideSwitchOverlay() {
    this.overlayTimer = this.cancelTimer(this.overlayTimer);
    const spent: number = Date.now() - this.switchAt;
    if (spent < 400) {
      this.overlayTimer = this.schedule(() => {
        this.overlayTimer = -1;
        this.switching = false;
      }, 400 - spent);
    } else {
      this.switching = false;
    }
  }

  pollTracks(left: number, gen: number) {
    if (this.disposed || gen !== this.loadGen || this.mode !== 'mpv') {
      return;
    }
    this.loadTracks();
    const needSub: boolean = this.wantSub && this.subTracks.length === 0;
    if ((this.audioTracks.length === 0 || needSub) && left > 0) {
      this.schedule(() => {
        this.pollTracks(left - 1, gen);
      }, 400);
      return;
    }
    if (this.wantSub && this.subTracks.length > 0 && this.subCur < 0 && this.subCues.length === 0) {
      try {
        mpv.command('set', 'sid', `${this.subTracks[0].id}`);
        this.subCur = 0;
      } catch (e) {
        this.logWarn(`mpv auto sid failed: ${(e as Error).message}`);
      }
    }
    try {
      const cur: string = mpv.getString('hwdec-current');
      this.hwdec = cur;
      // 空串或 no 表示软解，写进诊断日志，卡顿时可以直接确认是否用上了硬解
      diagInfo('Player', `mpv hwdec-current=${cur.length > 0 ? cur : '(none)'}`);
      this.status = (cur.length > 0 && cur !== 'no') ? `解码器: ${cur}` : '解码器: 软解';
    } catch (e) {
      this.logWarn(`mpv hwdec-current failed: ${(e as Error).message}`);
    }
  }

  startProgressTimer(gen: number) {
    if (this.timer !== -1) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    this.timer = setInterval(() => {
      if (this.disposed || gen !== this.loadGen || this.mode !== 'mpv') {
        if (this.timer !== -1) {
          clearInterval(this.timer);
          this.timer = -1;
        }
        return;
      }
      try {
        const t: number = mpv.getNumber('time-pos');
        const d: number = mpv.getNumber('duration');
        if (t >= 0 || d > 0) {
          this.everPlayed = true;
          this.deadTicks = 0;
        } else if (this.everPlayed) {
          this.deadTicks++;
          if (this.deadTicks > 6) {
            this.stopTimers();
            this.setKeepScreen(false);
            this.status = '播放器已停止';
            return;
          }
        }
        if (d > 0) {
          this.dur = d;
          if (!this.mpvResumeApplied) {
            this.mpvResumeApplied = true;
            let target: number = this.resumeAt;
            this.resumeAt = 0;
            if (target <= 1) {
              const hp: number = this.histPos();
              if (hp > 10 && hp < d - 30) {
                target = hp;
                this.hudToast(`从 ${fmtClock(hp)} 继续`, 1600);
              }
            }
            if (this.introEnd > 0 && !this.introSkipped && target < this.introEnd - 2) {
              target = this.introEnd;
              this.introSkipped = true;
              this.hudToast(`已跳过片头 ${fmtClock(this.introEnd)}`, 1600);
            }
            if (target > 1) {
              mpv.seek(target);
            }
          }
        }
        if (t >= 0) {
          if (this.uiVisible || this.panel || Math.abs(t - this.pos) >= 0.5) {
            this.pos = t;
          }
          this.syncSubtitle(t);
          const now: number = Date.now();
          if (now - this.lastHistSave > 10000) {
            this.lastHistSave = now;
            this.saveHist(t);
          }
          if (this.outroFromEnd > 0 && this.dur > 0 && !this.outroDone &&
            t >= this.dur - this.outroFromEnd) {
            this.outroDone = true;
            this.onOutroReached(gen);
          }
          if (this.dur > 0 && t >= this.dur - 0.5 && !this.loop) {
            this.setKeepScreen(false);
          }
        }
        if (this.panel && this.panelView === 'stats') {
          const cacheDur: number = mpv.getNumber('demuxer-cache-duration');
          if (Number.isFinite(cacheDur) && cacheDur >= 0) {
            this.stCache = cacheDur;
            this.buffered = Math.min(this.dur, (t >= 0 ? t : this.pos) + cacheDur);
          }
          const spd: number = mpv.getNumber('cache-speed');
          if (Number.isFinite(spd) && spd >= 0) {
            this.stSpeed = spd / 1048576;
          }
          const vw2: number = mpv.getNumber('width');
          const vh2: number = mpv.getNumber('height');
          if (vw2 > 0 && vh2 > 0) {
            this.stW = vw2;
            this.stH = vh2;
          }
        }
      } catch (e) {
        this.logWarn(`mpv progress tick failed: ${(e as Error).message}`);
      }
    }, 500);
  }

  async startMpv(forceSoft: boolean = false, passedGen?: number): Promise<void> {
    if (this.disposed || this.url.length < 5) {
      return;
    }
    const gen: number = passedGen !== undefined ? passedGen : ++this.loadGen;
    const wasMode: string = this.mode;
    this.mode = 'mpv';
    this.mpvResumeApplied = false;
    this.stopTimers();
    await this.releaseAsync();
    if (this.disposed || gen !== this.loadGen) {
      return;
    }
    try {
      mpv.destroy();
    } catch (e) {
      this.logWarn(`mpv.destroy before start failed: ${(e as Error).message}`);
    }

    const delayMs: number = wasMode === 'mpv' ? 0 : 120;
    this.schedule(() => {
      if (this.disposed || gen !== this.loadGen || this.mode !== 'mpv') {
        return;
      }
      try {
        const r1: number = mpv.init();
        if (r1 !== 0) {
          throw new Error(`mpv.init=${r1}`);
        }
        // 前向缓存 128MB / 120 秒（原 512MB / 600 秒）：mpv 会一直下到上限，关掉或跳转时多下的都浪费流量
        mpv.command('set', 'demuxer-max-bytes', '134217728');
        mpv.command('set', 'demuxer-max-back-bytes', '67108864');
        mpv.command('set', 'cache-secs', '120');
        mpv.command('set', 'loop-file', this.loop ? 'inf' : 'no');
        mpv.command('set', 'volume', Math.round(this.vol * 100).toFixed(0));
        if (forceSoft) {
          mpv.command('set', 'hwdec', 'no');
        }
        const sid: string = this.xc.getXComponentSurfaceId();
        const ui: UIContext = this.getUIContext();
        const w: number = Math.round(ui.vp2px(this.vw > 0 ? this.vw : 640));
        const h: number = Math.round(ui.vp2px(this.vh > 0 ? this.vh : 360));
        const r2: number = mpv.attach(sid, w, h);
        if (r2 !== 0) {
          this.status = `视频表面挂载失败(${r2})`;
          this.switchTip = '视频表面初始化失败，请重试';
          this.switchFailed = true;
          this.switching = true;
          return;
        }
        mpv.load(this.url);
        if (this.speed !== 1) {
          mpv.command('set', 'speed', this.speed.toFixed(2));
        }
        this.decoder = forceSoft ? 'soft' : 'hard';
        this.ready = true;
        this.paused = false;
        this.setKeepScreen(true);
        diagInfo('Player', `mpv started forceSoft=${forceSoft} size=${w}x${h}`);
        this.syncDiagState();
      } catch (e) {
        this.status = 'mpv 启动失败: ' + (e as Error).message;
        this.logWarn(`startMpv failed: ${(e as Error).message}`);
        this.syncDiagState();
        this.switchTip = '播放失败，请返回重试';
        this.switchFailed = true;
        this.switching = true;
        return;
      }

      this.autoHide();
      this.pollTracks(24, gen);
      this.startProgressTimer(gen);
      this.stuckAt = Date.now();
      this.watchStuck(gen);
      this.waitMpvReady(30000, gen);
    }, delayMs);
  }

  togglePlay() {
    this.pausedByInterrupt = false;
    if (this.mode === 'mpv') {
      this.paused = !this.paused;
      try {
        mpv.pause(this.paused);
      } catch (e) {
        this.logWarn(`mpv.pause failed: ${(e as Error).message}`);
      }
    } else {
      const p = this.player;
      if (p === undefined) {
        return;
      }
      if (p.state === 'error') {
        this.logWarn('togglePlay detected AVPlayer in error state, triggering retryLoad');
        this.retryLoad();
        return;
      }
      if (!this.ready) {
        return;
      }
      if (this.paused) {
        p.play().catch((e: BusinessError) => {
          this.logWarn(`av play failed: ${e.message ?? ''}`);
          if (this.player === p && p.state === 'error') {
            this.retryLoad();
          }
        });
        this.paused = false;
      } else {
        p.pause().catch((e: BusinessError) => {
          this.logWarn(`av pause failed: ${e.message ?? ''}`);
          if (this.player === p && p.state === 'error') {
            this.retryLoad();
          }
        });
        this.paused = true;
      }
    }
    if (this.paused) {
      this.subTimer = this.cancelTimer(this.subTimer);
    }
    this.setKeepScreen(!this.paused);
    this.showUi();
  }

  private stripExt(n: string): string {
    const i: number = n.lastIndexOf('.');
    return i > 0 ? n.substring(0, i) : n;
  }

  private async loadSidecarSubtitle(): Promise<void> {
    const dir: string = this.srcDir;
    const title: string = this.srcTitle;
    const gen: number = this.loadGen;
    if (dir.length === 0 || title.length === 0) {
      return;
    }
    try {
      const items = await fsList(dir);
      if (this.disposed || gen !== this.loadGen || dir !== this.srcDir || title !== this.srcTitle) {
        return;
      }
      const base: string = this.stripExt(title).toLowerCase();
      let exact: string = '';
      let fuzzy: string = '';
      for (let i = 0; i < items.length; i++) {
        const it = items[i];
        if (it.is_dir) {
          continue;
        }
        const low: string = it.name.toLowerCase();
        if (!low.endsWith('.srt') && !low.endsWith('.ass') && !low.endsWith('.ssa') && !low.endsWith('.vtt')) {
          continue;
        }
        const nb: string = this.stripExt(low);
        if (nb === base) {
          exact = it.name;
          break;
        }
        if (fuzzy.length === 0 && (nb.indexOf(base) >= 0 || base.indexOf(nb) >= 0)) {
          fuzzy = it.name;
        }
      }
      const pick: string = exact.length > 0 ? exact : fuzzy;
      if (pick.length === 0) {
        return;
      }
      const link = await fsGet(joinPath(dir, pick));
      if (this.disposed || gen !== this.loadGen || link.raw_url.length === 0) {
        return;
      }
      const content: string = await fetchText(link.raw_url);
      if (this.disposed || gen !== this.loadGen) {
        return;
      }
      const cues: SubCue[] = parseSubtitle(content, pick);
      if (cues.length > 0) {
        this.loadSubtitleCues(cues);
      }
    } catch (e) {
      this.logWarn(`sidecar sub failed: ${(e as Error).message}`);
    }
  }

  private markKey(): string {
    const d: string = this.srcDir.length > 0 ? this.srcDir : '/';
    return `m|${d}`;
  }

  private subKey(): string {
    const d: string = this.srcDir.length > 0 ? this.srcDir : '/';
    return `s|${d}|${this.srcTitle}`;
  }

  private loadMarks(): void {
    const k: string = this.markKey();
    const a: number | undefined = this.introMap.get(k);
    const b: number | undefined = this.outroMap.get(k);
    this.introEnd = a !== undefined ? a : 0;
    let oe: number = b !== undefined ? b : 0;
    if (oe > 3600) {
      oe = 0;
    }
    this.outroFromEnd = oe;
    this.introSkipped = false;
    this.outroDone = false;
    this.subBroken = this.subBrokenKeys.has(this.subKey());
  }

  private saveMark(): void {
    if (this.prefs === undefined || this.srcTitle.length === 0) {
      return;
    }
    const k: string = this.markKey();
    if (this.introEnd <= 0 && this.outroFromEnd <= 0) {
      this.persistPref((pf) => pf.delete(k));
    } else {
      const rec: MarkRecord = { intro: this.introEnd, outro: this.outroFromEnd };
      this.persistPref((pf) => pf.put(k, JSON.stringify(rec)));
    }
  }

  private async loadEpisodes(): Promise<void> {
    const dir: string = this.srcDir;
    if (dir.length === 0) {
      return;
    }
    if (this.epDir === dir && this.epFiles.length > 0) {
      return;
    }
    try {
      const list = await fsListAll(dir);
      if (this.disposed || dir !== this.srcDir) {
        return;
      }
      const vids: string[] = [];
      for (let i = 0; i < list.length; i++) {
        const it = list[i];
        if (!it.is_dir && isVideo(it.name)) {
          vids.push(it.name);
        }
      }
      vids.sort((a: string, b: string): number => a.localeCompare(b, undefined, { numeric: true, sensitivity: 'base' }));
      this.epFiles = vids;
      this.epDir = dir;
    } catch (e) {
      this.logWarn(`loadEpisodes failed: ${(e as Error).message}`);
    }
  }

  private findCurrentEpisodeIndex(): number {
    for (let i = 0; i < this.epFiles.length; i++) {
      if (this.epFiles[i] === this.srcTitle || this.epFiles[i] === this.title) {
        return i;
      }
    }
    return -1;
  }

  private async playEpisode(delta: number): Promise<void> {
    if (this.epBusy) {
      return;
    }
    this.epBusy = true;
    try {
      if (this.epFiles.length === 0 || this.epDir !== this.srcDir) {
        await this.loadEpisodes();
      }
      if (this.disposed) {
        return;
      }
      if (this.epFiles.length === 0) {
        this.hudToast('这个目录没有其他视频');
        return;
      }
      const idx: number = this.findCurrentEpisodeIndex();
      if (idx < 0) {
        this.hudToast('找不到当前集');
        return;
      }
      const next: number = idx + delta;
      if (next < 0 || next >= this.epFiles.length) {
        this.hudToast(delta > 0 ? '已经是最后一集' : '已经是第一集');
        return;
      }
      const name: string = this.epFiles[next];
      const link = await fsGet(joinPath(this.srcDir, name));
      if (this.disposed) {
        return;
      }
      if (link.raw_url.length > 0) {
        this.onEpisode(link.raw_url, name);
      } else {
        this.hudToast('拿不到播放地址');
      }
    } catch (e) {
      this.hudToast('切集失败');
    } finally {
      this.schedule(() => {
        this.epBusy = false;
      }, 600);
    }
  }

  private async handleSkipOption(v: string): Promise<void> {
    if (this.prefs === undefined && this.histLoadPromise !== undefined) {
      await this.histLoadPromise;
    }
    if (v === 'clear') {
      this.introEnd = 0;
      this.outroFromEnd = 0;
      this.introMap.delete(this.markKey());
      this.outroMap.delete(this.markKey());
      this.saveMark();
      this.closePanel();
      this.autoHide();
      this.hudToast('已清除片头片尾');
      return;
    }
    if (!(this.pos > 1)) {
      this.closePanel();
      this.autoHide();
      this.hudToast('先播放到要标记的位置');
      return;
    }
    if (v === 'intro') {
      if (this.outroFromEnd > 0 && this.dur > 0 && this.pos >= this.dur - this.outroFromEnd - 5) {
        this.hudToast('片头不能晚于片尾');
        return;
      }
      this.introEnd = Math.floor(this.pos);
      this.introMap.set(this.markKey(), this.introEnd);
      this.introSkipped = true;
      this.hudToast(`本文件夹片头 ${fmtClock(this.introEnd)}`);
    } else {
      if (this.dur <= 0) {
        this.hudToast('还没拿到时长，稍后再设');
        return;
      }
      const fromEnd: number = Math.round(this.dur - this.pos);
      if (fromEnd < 5) {
        this.hudToast('离结尾太近了');
        return;
      }
      if (this.introEnd > 0 && this.dur - fromEnd <= this.introEnd + 5) {
        this.hudToast('片尾不能早于片头');
        return;
      }
      this.outroFromEnd = fromEnd;
      this.outroMap.set(this.markKey(), fromEnd);
      this.outroDone = false;
      this.hudToast(`本文件夹片尾 距结束 ${fmtClock(fromEnd)}`);
    }
    this.saveMark();
    this.closePanel();
    this.autoHide();
  }

  private onOutroReached(gen: number): void {
    this.saveHist();
    const idx: number = this.findCurrentEpisodeIndex();
    if (idx >= 0 && idx + 1 < this.epFiles.length) {
      this.hudToast('跳过片尾，下一集', 900);
      this.playEpisode(1);
      return;
    }
    if (this.mode === 'mpv') {
      try {
        mpv.pause(true);
      } catch (e) {
        this.logWarn(`mpv pause on outro failed: ${(e as Error).message}`);
      }
    } else {
      const p = this.player;
      if (p !== undefined) {
        p.pause().catch((e: BusinessError) => {
          this.logWarn(`av pause on outro failed: ${e.message ?? ''}`);
        });
      }
    }
    this.paused = true;
    this.setKeepScreen(false);
    this.hudToast('已跳过片尾', 900);
    this.outroCloseTimer = this.cancelTimer(this.outroCloseTimer);
    this.outroCloseTimer = this.schedule(() => {
      this.outroCloseTimer = -1;
      if (gen === this.loadGen && this.outroDone) {
        this.hudVisible = false;
        this.onClose();
      }
    }, 900);
  }

  private muteSubTracks(): void {
    const p = this.player;
    if (p === undefined) {
      return;
    }
    const kill = (idx: number): void => {
      try {
        const r: ESObject = p.deselectTrack(idx);
        if (r instanceof Promise) {
          (r as Promise<void>).catch(() => {
          });
        }
      } catch (e) {
        // 忽略
      }
    };
    for (let i = 0; i < this.subTracks.length; i++) {
      kill(this.subTracks[i].id);
    }
    p.getTrackDescription().then((arr: Array<media.MediaDescription>) => {
      if (this.disposed || this.player !== p) {
        return;
      }
      for (let i = 0; i < arr.length; i++) {
        const d: media.MediaDescription = arr[i];
        const type: string = d['track_type'] !== undefined ? `${d['track_type']}` : '';
        const idx: number = d['track_index'] !== undefined ? Number(d['track_index']) : i;
        if (type === '2') {
          kill(idx);
        }
      }
    }).catch(() => {
    });
    this.subTracks = [];
    this.wantSub = false;
  }

  private histKey(): string {
    const d: string = this.srcDir.length > 0 ? this.srcDir : '/';
    return `h|${d}|${this.srcTitle}`;
  }

  private histPos(): number {
    const v: number | undefined = this.hist.get(this.histKey());
    return v !== undefined ? v : 0;
  }

  private async loadHistAll(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext();
      if (ctx === undefined) {
        return;
      }
      this.prefs = await preferences.getPreferences(ctx, 'play_history');
      if (this.disposed) {
        return;
      }
      const all: ESObject = await this.prefs.getAll();
      const keys: string[] = Object.keys(all as object);
      this.hist.clear();
      this.introMap.clear();
      this.outroMap.clear();
      this.subBrokenKeys.clear();
      for (let i = 0; i < keys.length; i++) {
        const v: ESObject = (all as ESObject)[keys[i]];
        if (typeof v === 'string' && (v as string).length > 0) {
          if (keys[i] === PlayerPane.COMPAT_KEY) {
            this.compat = (v as string) === '1';
            continue;
          }
          if (keys[i].startsWith('s|')) {
            this.subBrokenKeys.add(keys[i]);
            continue;
          }
          try {
            const o: ESObject = JSON.parse(v as string);
            if (keys[i].startsWith('m|')) {
              const a: number = Number(o.intro);
              const b: number = Number(o.outro);
              if (Number.isFinite(a) && a > 0) {
                this.introMap.set(keys[i], a);
              }
              if (Number.isFinite(b) && b > 0) {
                this.outroMap.set(keys[i], b);
              }
            } else {
              const pVal: number = Number(o.pos);
              if (Number.isFinite(pVal) && pVal > 0) {
                this.hist.set(keys[i], pVal);
              }
            }
          } catch (e) {
            // 跳过损坏项
          }
        }
      }
      this.loadMarks();
    } catch (e) {
      this.logWarn(`loadHistAll failed: ${(e as Error).message}`);
    }
  }

  private saveHist(overridePos?: number): void {
    if (this.prefs === undefined || this.srcTitle.length === 0) {
      return;
    }
    const pos: number = overridePos !== undefined ? overridePos : this.pos;
    if (!Number.isFinite(pos) || pos < 10) {
      return;
    }
    const key: string = this.histKey();
    const dur: number = this.dur;
    if (dur > 0 && pos > dur - 30) {
      this.hist.delete(key);
      this.persistPref((pf) => pf.delete(key));
      return;
    }
    this.hist.set(key, Math.floor(pos));
    const rec: HistRecord = {
      pos: Math.floor(pos),
      dur: Math.floor(dur),
      at: Date.now(),
      dir: this.srcDir.length > 0 ? this.srcDir : '/',
      name: this.srcTitle
    };
    this.persistPref((pf) => pf.put(key, JSON.stringify(rec)));
  }

  syncSubtitle(posSec: number): void {
    if (this.subEndMs > 0 && posSec * 1000 >= this.subEndMs) {
      this.subEndMs = 0;
      this.subTimer = this.cancelTimer(this.subTimer);
      if (this.subText.length > 0) {
        this.subText = '';
      }
    }
    if (this.subCues.length === 0) {
      return;
    }
    const active: SubCue[] = findActiveCues(this.subCues, Math.round(posSec * 1000), this.subMaxEnd);
    if (active.length === 0) {
      if (this.subText.length > 0) {
        this.subText = '';
      }
      return;
    }
    const lines: string[] = [];
    for (let i = 0; i < active.length; i++) {
      lines.push(active[i].text);
    }
    const text: string = lines.join('\n');
    const primaryStyle: SubStyle = active[active.length - 1].style;
    if (text !== this.subText) {
      this.subText = text;
    }
    if (primaryStyle !== this.subStyle) {
      this.subStyle = primaryStyle;
    }
  }

  private async pickSubtitleFromFile(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const uris: string[] = await p.select({
        maxSelectNumber: 1,
        fileSuffixFilters: ['.srt', '.ass', '.ssa', '.vtt']
      });
      if (this.disposed || uris === undefined || uris.length === 0 || uris[0].length === 0) {
        return;
      }
      const uri: string = uris[0];
      const f: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      let text: string = '';
      try {
        const st: fileIo.Stat = await fileIo.stat(f.fd);
        if (st.size <= 0) {
          this.hudToast('字幕文件为空', 1400);
          return;
        }
        if (st.size > MAX_SUBTITLE_BYTES) {
          this.hudToast('字幕文件超过 10MB 上限', 1600);
          return;
        }
        const total: number = st.size;
        const full: Uint8Array = new Uint8Array(total);
        let offset: number = 0;
        const chunkSize: number = 65536;
        while (offset < total) {
          const toRead: number = Math.min(chunkSize, total - offset);
          const partBuf: ArrayBuffer = new ArrayBuffer(toRead);
          const got: number = await fileIo.read(f.fd, partBuf, { offset: offset, length: toRead });
          if (got <= 0) {
            break;
          }
          full.set(new Uint8Array(partBuf, 0, got), offset);
          offset += got;
        }
        text = decodeText(full.buffer.slice(0, offset));
      } finally {
        await fileIo.close(f).catch(() => {
        });
      }
      if (this.disposed) {
        return;
      }
      const cues: SubCue[] = parseSubtitle(text, uri);
      if (cues.length === 0) {
        this.hudToast('这个字幕文件没有解析出内容', 1400);
        return;
      }
      if (this.subCur >= 0 && this.subCur < this.subTracks.length) {
        this.trackDeselect(this.subTracks[this.subCur].id);
      }
      if (this.mode === 'mpv') {
        try {
          mpv.command('set', 'sid', 'no');
        } catch (e) {
          // 忽略
        }
      }
      this.subCur = -1;
      this.subText = '';
      this.loadSubtitleCues(cues);
      this.hudToast(`已加载 ${cues.length} 条字幕`, 1300);
    } catch (e) {
      this.logWarn(`pickSubtitleFromFile failed: ${(e as Error).message}`);
      this.hudToast(`字幕加载失败: ${(e as Error).message}`, 1600);
    }
  }

  loadSubtitleCues(cues: SubCue[]): void {
    this.subCues = cues;
    this.subMaxEnd = buildSubtitleIndex(cues);
    this.hasExternalSub = cues.length > 0;
    this.subEndMs = 0;
    this.subTimer = this.cancelTimer(this.subTimer);
    this.syncSubtitle(this.pos);
  }

  private scrubBegin(): void {
    this.scrubHudTimer = this.cancelTimer(this.scrubHudTimer);
    this.scrubFrom = this.pos;
    this.scrubDraft = this.pos;
    this.scrubDelta = 0;
    this.hudVisible = false;
    this.showUi();
  }

  private scrubUpdate(v: number): void {
    if (!Number.isFinite(v)) {
      return;
    }
    if (this.scrubDraft < 0) {
      this.scrubFrom = this.pos;
    }
    this.scrubDraft = v;
    this.scrubDelta = v - this.scrubFrom;
    this.showHud('scrub', fmtDelta(this.scrubDelta), 0);
  }

  private scrubEnd(v: number): void {
    this.seekTo(v);
    this.scrubDraft = -1;
    this.scrubHudTimer = this.cancelTimer(this.scrubHudTimer);
    this.scrubHudTimer = this.schedule(() => {
      this.scrubHudTimer = -1;
      if (this.hudKind === 'scrub') {
        this.hudVisible = false;
      }
    }, 900);
  }

  seekTo(sec: number) {
    if (!Number.isFinite(sec)) {
      return;
    }
    const t: number = Math.max(0, Math.min(this.dur > 0 ? this.dur : sec, sec));
    if (this.outroDone && this.dur > 0 && t < this.dur - this.outroFromEnd) {
      this.outroDone = false;
      this.outroCloseTimer = this.cancelTimer(this.outroCloseTimer);
    }
    this.pos = t;
    if (this.subCues.length === 0) {
      this.subEndMs = 0;
      this.subTimer = this.cancelTimer(this.subTimer);
      this.subText = '';
    }
    this.syncSubtitle(t);
    if (this.mode === 'mpv') {
      try {
        mpv.seek(t);
      } catch (e) {
        this.logWarn(`mpv.seek failed: ${(e as Error).message}`);
      }
    } else {
      const p = this.player;
      if (p !== undefined && this.ready) {
        try {
          p.seek(Math.floor(t * 1000));
        } catch (e) {
          this.logWarn(`av seek failed: ${(e as Error).message}`);
        }
      }
    }
    this.autoHide();
  }

  seekBy(delta: number) {
    const t: number = Math.max(0, Math.min(this.dur > 0 ? this.dur : this.pos + delta, this.pos + delta));
    this.seekTo(t);

    const now: number = Date.now();
    const sameDir: boolean = (delta > 0) === (this.jumpSum > 0);
    if (now - this.jumpAt < 1200 && sameDir) {
      this.jumpSum += delta;
    } else {
      this.jumpSum = delta;
    }
    this.jumpAt = now;

    const sec: number = Math.abs(this.jumpSum);
    const s: string = this.jumpSum < 0 ? `-${sec}s` : `+${sec}s`;
    this.hudToast(s, 600);
  }

  setSpeed(v: number) {
    if (!Number.isFinite(v) || v <= 0) {
      return;
    }
    this.boostLocked = false;
    this.speed = v;
    this.applyPlaybackRate(v);
  }

  applyVolume(v: number) {
    if (!Number.isFinite(v)) {
      return;
    }
    this.vol = Math.max(0, Math.min(1, v));
    if (this.mode === 'mpv') {
      try {
        mpv.command('set', 'volume', Math.round(this.vol * 100).toFixed(0));
      } catch (e) {
        this.logWarn(`mpv volume failed: ${(e as Error).message}`);
      }
    } else {
      const p = this.player;
      if (p !== undefined && this.ready) {
        try {
          p.setVolume(this.vol);
        } catch (e) {
          this.logWarn(`av volume failed: ${(e as Error).message}`);
        }
      }
    }
  }

  applyBright(v: number) {
    if (!Number.isFinite(v)) {
      return;
    }
    this.bright = Math.max(0.05, Math.min(1, v));
    if (this.win !== undefined) {
      try {
        this.win.setWindowBrightness(this.bright);
      } catch (e) {
        this.logWarn(`setWindowBrightness failed: ${(e as Error).message}`);
      }
    }
  }

  private applyKeepScreenOn(on: boolean): void {
    if (this.win === undefined) {
      return;
    }
    this.keepScreenOn = on;
    try {
      this.win.setWindowKeepScreenOn(on).catch((e: BusinessError) => {
        this.logWarn(`setWindowKeepScreenOn failed: ${e.message ?? ''}`);
      });
    } catch (e) {
      this.logWarn(`setWindowKeepScreenOn threw: ${(e as Error).message}`);
    }
  }

  private setKeepScreen(on: boolean): void {
    this.desiredKeepScreen = on;
    if (this.win === undefined || this.keepScreenOn === on) {
      return;
    }
    this.applyKeepScreenOn(on);
  }

  async loadTracksAv(gen: number): Promise<void> {
    const p = this.player;
    if (p === undefined) {
      return;
    }
    try {
      const arr: Array<media.MediaDescription> = await p.getTrackDescription();
      if (this.disposed || this.player !== p || gen !== this.loadGen) {
        return;
      }
      const a: TrackInfo[] = [];
      const b: TrackInfo[] = [];
      for (let i = 0; i < arr.length; i++) {
        const d: media.MediaDescription = arr[i];
        const type: string = d['track_type'] !== undefined ? `${d['track_type']}` : '';
        const idx: number = d['track_index'] !== undefined ? Number(d['track_index']) : i;
        const nm: string = d['track_name'] !== undefined ? `${d['track_name']}` : '';
        const lang: string = d['language'] !== undefined ? `${d['language']}` : '';
        const mime: string = d['codec_mime'] !== undefined ? `${d['codec_mime']}` : '';
        let codec: string = mime;
        const cut: number = mime.indexOf('/');
        if (cut >= 0) {
          codec = mime.substring(cut + 1);
        }
        let label: string = nm.length > 0 ? nm : `#${idx}`;
        if (lang.length > 0 && lang !== 'und') {
          label = `${label} ${lang}`;
        }
        if (codec.length > 0) {
          label = `${label} ${codec}`;
        }
        if (type === '0') {
          a.push({ id: idx, label: label });
        } else if (type === '2') {
          b.push({ id: idx, label: label });
        } else if (type === '1') {
          this.vCodec = codec.length > 0 ? codec.toUpperCase() : '';
          const fr: number = d['frame_rate'] !== undefined ? Number(d['frame_rate']) : 0;
          if (Number.isFinite(fr) && fr > 0) {
            this.vFps = fr > 10000 ? fr / 1000 : (fr > 1000 ? fr / 100 : fr);
          } else {
            this.vFps = 0;
          }
        }
      }
      this.audioTracks = a;
      this.subTracks = b;
      if (this.audioCur >= a.length) {
        this.audioCur = 0;
      }
      if (this.subCur >= b.length) {
        this.subCur = -1;
      }
    } catch (e) {
      this.logWarn(`loadTracksAv error: ${(e as Error).message}`);
    }
  }

  loadTracks() {
    try {
      const n: number = mpv.getNumber('track-list/count');
      if (!Number.isFinite(n) || !(n > 0)) {
        return;
      }
      const a: TrackInfo[] = [];
      const b: TrackInfo[] = [];
      for (let i = 0; i < n; i++) {
        const type: string = mpv.getString(`track-list/${i}/type`);
        const id: number = mpv.getNumber(`track-list/${i}/id`);
        if (!Number.isFinite(id)) {
          continue;
        }
        const lang: string = mpv.getString(`track-list/${i}/lang`);
        const title: string = mpv.getString(`track-list/${i}/title`);
        let label: string = lang.length > 0 ? lang : `#${id}`;
        if (title.length > 0) {
          label = title;
        }
        if (type === 'audio') {
          a.push({ id: id, label: label });
        } else if (type === 'sub') {
          b.push({ id: id, label: label });
        }
      }
      this.audioTracks = a;
      this.subTracks = b;
      const curAid: number = mpv.getNumber('aid');
      const curSid: number = mpv.getNumber('sid');
      this.aid = Number.isFinite(curAid) ? curAid : 0;
      this.sid = Number.isFinite(curSid) ? curSid : 0;

      let nextAudio: number = 0;
      for (let i = 0; i < a.length; i++) {
        if (a[i].id === this.aid) {
          nextAudio = i;
          break;
        }
      }
      this.audioCur = a.length > 0 ? nextAudio : 0;

      let nextSub: number = -1;
      if (this.subCues.length === 0) {
        for (let i = 0; i < b.length; i++) {
          if (b[i].id === this.sid) {
            nextSub = i;
            break;
          }
        }
      }
      this.subCur = nextSub;

      if (this.subAuto && this.subCues.length === 0 && this.subTracks.length > 0 && this.subCur < 0) {
        try {
          mpv.command('set', 'sid', `${this.subTracks[0].id}`);
          this.subCur = 0;
          this.subAuto = false;
        } catch (e) {
          this.logWarn(`mpv auto sub failed: ${(e as Error).message}`);
        }
      }
    } catch (e) {
      this.logWarn(`loadTracks failed: ${(e as Error).message}`);
    }
  }

  private fitScale(): number {
    if (this.vw <= 0 || this.vh <= 0 || this.videoW <= 0 || this.videoH <= 0) {
      return 1;
    }
    const sw: number = this.vw / this.videoW;
    const sh: number = this.vh / this.videoH;
    if (this.fit === 'crop') {
      return Math.max(sw, sh);
    }
    if (this.fit === 'orig') {
      return 1;
    }
    return Math.min(sw, sh);
  }

  videoDispW(): number {
    if (this.fit === 'stretch' || this.videoW <= 0) {
      return this.vw;
    }
    return this.videoW * this.fitScale();
  }

  videoDispH(): number {
    if (this.fit === 'stretch' || this.videoH <= 0) {
      return this.vh;
    }
    return this.videoH * this.fitScale();
  }

  trackSelect(id: number): void {
    const p = this.player;
    if (p === undefined || !this.ready) {
      return;
    }
    try {
      const r: ESObject = p.selectTrack(id);
      if (r instanceof Promise) {
        (r as Promise<void>).catch((e: BusinessError) => {
          this.logWarn(`selectTrack failed: ${e.message ?? ''}`);
        });
      }
    } catch (e) {
      this.logWarn(`selectTrack threw: ${(e as Error).message}`);
    }
  }

  trackDeselect(id: number): void {
    const p = this.player;
    if (p === undefined || !this.ready) {
      return;
    }
    try {
      const r: ESObject = p.deselectTrack(id);
      if (r instanceof Promise) {
        (r as Promise<void>).catch((e: BusinessError) => {
          this.logWarn(`deselectTrack failed: ${e.message ?? ''}`);
        });
      }
    } catch (e) {
      this.logWarn(`deselectTrack threw: ${(e as Error).message}`);
    }
  }

  pickOption(key: string) {
    const parts: string[] = key.split('|');
    const g: string = parts[0];
    const v: string = parts[1];
    if (g === 'sub') {
      if (v === 'file') {
        this.pickSubtitleFromFile();
        return;
      }
      if (v === 'off') {
        if (this.subCur >= 0 && this.subCur < this.subTracks.length) {
          this.trackDeselect(this.subTracks[this.subCur].id);
        }
        this.clearExternalSubtitles();
        this.subCur = -1;
        this.wantSub = false;
        this.subAuto = false;
        if (this.mode === 'mpv') {
          try {
            mpv.command('set', 'sid', 'no');
          } catch (e) {
            this.logWarn(`mpv sid no failed: ${(e as Error).message}`);
          }
        }
      } else {
        const i: number = parseInt(v, 10);
        if (i < 0 || i >= this.subTracks.length) {
          return;
        }
        this.clearExternalSubtitles();
        this.subCur = i;
        this.subAuto = false;
        if (this.mode === 'mpv') {
          try {
            mpv.command('set', 'sid', `${this.subTracks[i].id}`);
          } catch (e) {
            this.logWarn(`mpv set sid failed: ${(e as Error).message}`);
          }
        } else {
          this.wantSub = true;
          this.trackSelect(this.subTracks[i].id);
        }
      }
    } else if (g === 'audio') {
      const i: number = parseInt(v, 10);
      if (i >= 0 && i < this.audioTracks.length) {
        if (this.mode === 'mpv') {
          try {
            mpv.command('set', 'aid', `${this.audioTracks[i].id}`);
            this.audioCur = i;
          } catch (e) {
            this.logWarn(`mpv set aid failed: ${(e as Error).message}`);
          }
        } else if (this.player !== undefined) {
          this.trackSelect(this.audioTracks[i].id);
          this.audioCur = i;
        }
      }
    } else if (g === 'zoom') {
      this.fit = v;
    } else if (g === 'speed') {
      this.setSpeed(Number(v));
    } else if (g === 'skip') {
      this.handleSkipOption(v);
      return;
    } else if (g === 'compat') {
      this.closePanel();
      this.toggleCompat(v === 'on');
      return;
    } else if (g === 'loop') {
      this.loop = v === 'on';
      const p = this.player;
      if (p !== undefined) {
        try {
          p.loop = this.loop;
        } catch (e) {
          // 忽略
        }
      }
      if (this.mode === 'mpv') {
        try {
          mpv.command('set', 'loop-file', this.loop ? 'inf' : 'no');
        } catch (e) {
          // 忽略
        }
      }
    }
    this.setPanelView('main');
  }

  async toggleCompat(on: boolean): Promise<void> {
    const engineOk: boolean = on ? (this.mode === 'mpv') : (this.mode === 'av' && !this.compat);
    if (this.compat === on && engineOk) {
      this.closePanel();
      return;
    }
    const gen: number = ++this.loadGen;
    this.saveHist();
    this.compat = on;
    diagInfo('Player', `toggleCompat -> ${on}`);
    this.persistPref((pf) => pf.put(PlayerPane.COMPAT_KEY, on ? '1' : '0'));
    this.closePanel();
    this.resumeAt = this.pos > 1 ? this.pos : 0;

    if (on) {
      this.subBroken = false;
      const sk: string = this.subKey();
      this.subBrokenKeys.delete(sk);
      this.persistPref((pf) => pf.delete(sk));
      this.decoder = 'hard';
      this.showSwitchOverlay('切换兼容模式');
      await this.startMpv(false, gen);
      this.hudToast('兼容模式（mpv）', 1200);
    } else {
      this.decoder = 'auto';
      this.stopTimers();
      try {
        mpv.destroy();
      } catch (e) {
        this.logWarn(`mpv.destroy on compat off failed: ${(e as Error).message}`);
      }
      await this.releaseAsync();
      if (this.disposed || gen !== this.loadGen) {
        return;
      }
      this.mode = 'av';
      this.hwdec = '';
      this.paused = false;
      this.ready = false;
      this.pos = 0;
      this.dur = 0;
      this.subBroken = false;
      this.subMuteTriedKey = '';
      this.showSwitchOverlay('切换系统播放器');
      this.hudToast('系统播放器', 1200);
      this.schedule(() => {
        if (this.disposed || gen !== this.loadGen) {
          return;
        }
        const sid: string = this.xc.getXComponentSurfaceId();
        if (sid.length > 0) {
          this.setup(sid, gen);
        } else {
          this.hideSwitchOverlay();
        }
      }, 220);
    }
  }

  waitMpvReady(timeoutMs: number, gen: number) {
    const t0: number = Date.now();
    const tick = () => {
      if (this.disposed || gen !== this.loadGen || !this.switching || this.mode !== 'mpv') {
        return;
      }
      let ok: boolean = false;
      try {
        const d: number = mpv.getNumber('duration');
        const p: number = mpv.getNumber('time-pos');
        ok = d > 0 && p >= 0;
      } catch (e) {
        ok = true;
      }
      if (ok || Date.now() - t0 > timeoutMs) {
        this.hideSwitchOverlay();
        return;
      }
      this.schedule(tick, 200);
    };
    this.schedule(tick, 200);
  }

  scheduleReattach(delay: number) {
    if (this.mode !== 'mpv' || this.url.length === 0) {
      return;
    }
    this.fsTimer = this.cancelTimer(this.fsTimer);
    this.fsTimer = this.schedule(() => {
      this.fsTimer = -1;
      if (this.mode !== 'mpv' || this.url.length === 0) {
        return;
      }
      const sid: string = this.xc.getXComponentSurfaceId();
      if (sid.length === 0) {
        return;
      }
      const ui: UIContext = this.getUIContext();
      const w: number = Math.round(ui.vp2px(this.vw > 0 ? this.vw : 640));
      const h: number = Math.round(ui.vp2px(this.vh > 0 ? this.vh : 360));
      try {
        const r: number = mpv.reattach(sid, w, h);
        this.status = r === 0 ? '' : `适配失败 ${r}`;
      } catch (e) {
        this.status = '适配失败: ' + (e as Error).message;
      }
    }, delay);
  }

  onFullscreenChanged() {
    this.scheduleReattach(420);
  }

  onSafeAreaChanged() {
    this.scheduleReattach(320);
  }

  watchStuck(gen: number) {
    if (this.disposed || gen !== this.loadGen || this.loadStuck) {
      return;
    }
    if (this.dur > 0 || this.pos > 0 || this.url.length === 0) {
      return;
    }
    if (Date.now() - this.stuckAt > 25000) {
      this.loadStuck = true;
      this.hideSwitchOverlay();
      return;
    }
    this.schedule(() => {
      this.watchStuck(gen);
    }, 1000);
  }

  async retryLoad(): Promise<void> {
    const gen: number = ++this.loadGen;
    this.loadStuck = false;
    this.avAutoRetryCount = 0;
    this.stopTimers();
    await this.releaseAsync();
    try {
      mpv.destroy();
    } catch (e) {
      this.logWarn(`mpv.destroy on retry failed: ${(e as Error).message}`);
    }
    if (this.disposed || gen !== this.loadGen) {
      return;
    }
    this.mode = this.compat ? 'mpv' : 'av';
    this.ready = false;
    this.url = this.srcUrl;
    this.showSwitchOverlay('重新加载');
    this.schedule(() => {
      if (this.disposed || gen !== this.loadGen) {
        return;
      }
      const sid: string = this.xc.getXComponentSurfaceId();
      if (sid.length > 0) {
        this.setup(sid, gen);
      } else {
        this.hideSwitchOverlay();
      }
    }, 200);
  }

  private async refreshStats(): Promise<void> {
    // 1s 轮询而 readTimeout 为 2.2s，代理慢时请求会叠加
    if (this.disposed || this.mode === 'mpv' || this.statsBusy) {
      return;
    }
    this.statsBusy = true;
    const req = http.createHttp();
    try {
      const tok: string = this.getPrefetchToken();
      const qs: string = tok.length > 0 ? `?tok=${encodeURIComponent(tok)}` : '';
      const res = await req.request(`${PREFETCH_BASE}/stream${qs}`, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 1200,
        readTimeout: 2200
      });
      if (this.disposed || res.responseCode !== 200 || typeof res.result !== 'string') {
        return;
      }
      const txt: string = res.result as string;
      const i1: number = txt.indexOf('cachedMB=');
      if (i1 >= 0) {
        const j1: number = txt.indexOf(' ', i1);
        if (j1 > i1) {
          const n1: number = parseInt(txt.substring(i1 + 9, j1), 10);
          if (Number.isFinite(n1) && n1 >= 0) {
            this.pfCachedMB = n1;
          }
        }
      }
      const i2: number = txt.indexOf('总吞吐 ');
      if (i2 >= 0) {
        const j2: number = txt.indexOf(' MB/s', i2);
        if (j2 > i2) {
          const n2: number = parseFloat(txt.substring(i2 + 4, j2));
          if (Number.isFinite(n2) && n2 >= 0) {
            this.pfSpeed = n2;
          }
        }
      }
      const i3: number = txt.indexOf('readPos=');
      if (i3 >= 0) {
        const j3: number = txt.indexOf('MB', i3);
        if (j3 > i3) {
          const n3: number = parseInt(txt.substring(i3 + 8, j3), 10);
          if (Number.isFinite(n3) && n3 >= 0) {
            this.pfReadMB = n3;
          }
        }
      }
      const i4: number = txt.indexOf('total=');
      if (i4 >= 0) {
        const j4: number = txt.indexOf('MB', i4);
        if (j4 > i4) {
          const n4: number = parseInt(txt.substring(i4 + 6, j4), 10);
          if (Number.isFinite(n4) && n4 >= 0) {
            this.pfTotalMB = n4;
          }
        }
      }
    } catch (e) {
      // 预读代理未就绪时保持旧值
    } finally {
      req.destroy();
      this.statsBusy = false;
    }
  }

  private startStatsTimer(): void {
    this.stopStatsTimer();
    this.refreshStats();
    this.statsTimer = setInterval(() => {
      if (this.disposed || !this.panel || this.panelView !== 'stats') {
        this.stopStatsTimer();
        return;
      }
      this.refreshStats();
    }, 1000);
  }

  private stopStatsTimer(): void {
    if (this.statsTimer !== -1) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
  }

  setPanelView(v: string) {
    if (v === 'stats') {
      this.startStatsTimer();
    } else {
      this.stopStatsTimer();
    }
    this.getUIContext().animateTo({
      curve: SPRING_UI
    }, () => {
      this.panelView = v;
    });
  }

  private resLabel(): string {
    const dw: number = this.stW > 0 ? this.stW : this.videoW;
    const dh: number = this.stH > 0 ? this.stH : this.videoH;
    return dw > 0 ? `${dw} × ${dh}` : '未知';
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.url.length === 0) {
        Column() {
          Image($r('app.media.ic_video')).width(46).height(46).fillColor('#3A3A37')
          Text('从左侧选一个视频').fontSize(13).fontColor('#6E6C66').margin({ top: 14 })
        }
      }

      if (this.url.length > 0) {
        XComponent({ id: 'avplayer', type: XComponentType.SURFACE, controller: this.xc })
          .width(this.mode === 'mpv' ? '100%' : this.videoDispW())
          .height(this.mode === 'mpv' ? '100%' : this.videoDispH())
          .onLoad(() => {
            this.onXComponentLoaded();
          })
          .onDestroy(() => {
            try {
              mpv.destroy();
            } catch (e) {
              // 忽略
            }
          })
      }

      Column() {
        if (this.switching) {
          if (this.switchFailed) {
            Text('播放失败').fontSize(15).fontColor('#FFFFFF').fontWeight(FontWeight.Medium)
            Text(this.switchTip).fontSize(12).fontColor('#9AA0A6').margin({ top: 6 })
            Row({ space: 12 }) {
              if (!this.compat) {
                Text('兼容模式')
                  .fontSize(13).fontColor('#FFFFFF')
                  .padding({ left: 18, right: 18, top: 9, bottom: 9 })
                  .borderRadius(19).backgroundColor('#2A6BFF')
                  .onClick(() => {
                    this.switchFailed = false;
                    this.toggleCompat(true);
                  })
              }
              Text('重试')
                .fontSize(13).fontColor('#FFFFFF')
                .padding({ left: 22, right: 22, top: 9, bottom: 9 })
                .borderRadius(19)
                .backgroundColor(this.compat ? '#2A6BFF' : '#33FFFFFF')
                .onClick(() => {
                  // 走 retryLoad 完整重建引擎：switchSource 在 mpv 初始化失败后只会对空句柄 load，静默无效
                  this.resumeAt = this.pos > 1 ? this.pos : 0;
                  this.switchFailed = false;
                  this.retryLoad();
                })
              Text('返回')
                .fontSize(13).fontColor('#FFFFFF')
                .padding({ left: 18, right: 18, top: 9, bottom: 9 })
                .borderRadius(19).backgroundColor('#33FFFFFF')
                .onClick(() => {
                  this.hideSwitchOverlay();
                  this.onClose();
                })
            }
            .margin({ top: 16 })
          } else {
            LoadingProgress().width(34).height(34).color('#FFFFFF')
            Text(this.switchTip + '…').fontSize(13).fontColor('#FFFFFF').margin({ top: 12 })
          }
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor('#000000')
      .opacity(this.switching ? 1 : 0)
      .hitTestBehavior(this.switching ? HitTestMode.Default : HitTestMode.None)
      .animation({ curve: SPRING_FAST })

      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#00000001')
        .hitTestBehavior(this.switching ? HitTestMode.None : HitTestMode.Default)
        .onTouch((e: TouchEvent) => {
          this.onLayerTouch(e);
        })

      if (this.hudVisible) {
        PlayerHud({
          hudKind: this.hudKind,
          hud: this.hud,
          hudRatio: this.hudRatio
        })
      }

      SubtitleOverlay({
        text: this.subText,
        style: this.subStyle,
        vh: this.vh,
        safeTop: this.safeTop,
        safeBottom: this.safeBottom
      })

      if (this.uiVisible && !this.locked) {
        PlayerTopBar({
          title: this.title,
          embedded: this.embedded,
          safeTop: this.safeTop,
          safeLeft: this.safeLeft,
          safeRight: this.safeRight,
          onClose: () => {
            this.onClose();
          },
          onTogglePanel: () => {
            if (this.panel) {
              this.closePanel();
            } else {
              this.panel = true;
            }
            this.autoHide();
          }
        })

        PlayerBottomBar({
          pos: this.pos,
          dur: this.dur,
          scrubDraft: this.scrubDraft,
          paused: this.paused,
          fullscreen: this.fullscreen,
          safeBottom: this.safeBottom,
          safeLeft: this.safeLeft,
          safeRight: this.safeRight,
          onScrubBegin: () => {
            this.scrubBegin();
          },
          onScrubUpdate: (v: number) => {
            this.scrubUpdate(v);
          },
          onScrubEnd: (v: number) => {
            this.scrubEnd(v);
          },
          onLock: () => {
            this.lockNow();
          },
          onSeekBy: (delta: number) => {
            this.seekBy(delta);
          },
          onEpisode: (delta: number) => {
            this.playEpisode(delta);
          },
          onTogglePlay: () => {
            this.togglePlay();
          },
          onToggleFullscreen: () => {
            this.fsTick = this.fsTick + 1;
            this.showUi();
          }
        })
      }

      if (this.panel && this.uiVisible && !this.locked) {
        PlayerSettingsPanel({
          panelView: this.panelView,
          safeTop: this.safeTop,
          safeBottom: this.safeBottom,
          safeRight: this.safeRight,
          vh: this.vh,
          mode: this.mode,
          compat: this.compat,
          locked: this.locked,
          speed: this.speed,
          fit: this.fit,
          loop: this.loop,
          hasExternalSub: this.hasExternalSub,
          subTracks: this.subTracks,
          audioTracks: this.audioTracks,
          subCur: this.subCur,
          audioCur: this.audioCur,
          introEnd: this.introEnd,
          outroFromEnd: this.outroFromEnd,
          pos: this.pos,
          dur: this.dur,
          resText: this.resLabel(),
          vCodec: this.vCodec,
          vFps: this.vFps,
          pfCachedMB: this.pfCachedMB,
          pfSpeed: this.pfSpeed,
          pfReadMB: this.pfReadMB,
          pfTotalMB: this.pfTotalMB,
          mpvCacheSec: this.stCache,
          mpvSpeedMBps: this.stSpeed,
          onSetView: (view: string) => {
            this.setPanelView(view);
            this.autoHide();
          },
          onClose: () => {
            this.closePanel();
            this.autoHide();
          },
          onPickOption: (key: string) => {
            this.pickOption(key);
          },
          onLock: () => {
            this.lockNow();
          }
        })
      }

      if (this.loadStuck) {
        Column() {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill')).fontSize(40).fontColor(['#FFB37A'])
          Text('片源无响应').fontSize(17).fontWeight(FontWeight.Bold).fontColor('#FFFFFF').margin({ top: 14 })
          Text('25 秒仍未起播，可能是分享失效或网络中断')
            .fontSize(12.5).fontColor('#C9CED6').margin({ top: 8 })
          Row({ space: 12 }) {
            Button('重试')
              .fontSize(14).height(40).borderRadius(20).width(110)
              .backgroundColor('#FFFFFF').fontColor('#182431')
              .onClick(() => {
                this.retryLoad();
              })
            Button('返回')
              .fontSize(14).height(40).borderRadius(20).width(110)
              .backgroundColor('#33FFFFFF').fontColor('#FFFFFF')
              .onClick(() => {
                this.onClose();
              })
          }
          .margin({ top: 22 })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#CC000000')
        .transition(TransitionEffect.scale({ x: 0.96, y: 0.96 })
          .combine(TransitionEffect.OPACITY)
          .animation({ curve: SPRING_UI }))
      }

      if (this.locked && this.unlockTipVisible) {
        Row() {
          Image($r('app.media.ic_unlock'))
            .width(17).height(17).fillColor('#FFFFFF').draggable(false)
        }
        .width(34)
        .height(34)
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#66000000')
        .borderRadius(17)
        .position({ left: this.safeLeft + 16, top: this.safeTop + 12 })
        .onClick(() => {
          this.locked = false;
          this.hideUnlockTip();
          this.showUi();
        })
        .transition(TransitionEffect.translate({ y: -SHIFT_SM })
          .combine(TransitionEffect.OPACITY)
          .animation({ curve: SPRING_UI }))
      }

      if (this.boostLocked) {
        Text('2.0x').fontSize(11).fontColor('#FFFFFF')
          .backgroundColor('#B3000000').borderRadius(10)
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .position({ right: this.safeRight + 12, bottom: this.safeBottom + 6 })
          .transition(TransitionEffect.scale({ x: 0.8, y: 0.8 })
            .combine(TransitionEffect.OPACITY)
            .animation({ curve: SPRING_FAST }))
      }

      if (this.status.length > 0) {
        Text(this.status).fontSize(10).fontColor('#777')
          .position({ left: this.safeLeft + 12, bottom: this.safeBottom + 4 })
          .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_FAST }))
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000')
    .onAreaChange((_o: Area, n: Area) => {
      const w: number = Number(n.width);
      const h: number = Number(n.height);
      if (w > 1 && h > 1 && (Math.abs(w - this.vw) > 1 || Math.abs(h - this.vh) > 1)) {
        this.vw = w;
        this.vh = h;
      }
    })
  }
}
