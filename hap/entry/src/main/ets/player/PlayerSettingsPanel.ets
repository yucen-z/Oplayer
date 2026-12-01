import { SPRING_UI } from '../common/Motion';
import { SPEEDS, TrackInfo, fmtClock, zoomLabel, panelTitle } from './PlayerTypes';

/**
 * 独立设置抽屉组件：避免打开/刷新统计面板时重绘主播放器与视频表面。
 */
@Component
export struct PlayerSettingsPanel {
  @Prop panelView: string = 'main';
  @Prop safeTop: number = 0;
  @Prop safeBottom: number = 0;
  @Prop safeRight: number = 0;
  @Prop vh: number = 640;

  @Prop mode: string = 'av';
  @Prop compat: boolean = false;
  @Prop locked: boolean = false;
  @Prop speed: number = 1.0;
  @Prop fit: string = 'fit';
  @Prop loop: boolean = false;
  @Prop hasExternalSub: boolean = false;
  @Prop subTracks: TrackInfo[] = [];
  @Prop audioTracks: TrackInfo[] = [];
  @Prop subCur: number = -1;
  @Prop audioCur: number = 0;
  @Prop introEnd: number = 0;
  @Prop outroFromEnd: number = 0;

  @Prop pos: number = 0;
  @Prop dur: number = 0;
  @Prop resText: string = '未知';
  @Prop vCodec: string = '';
  @Prop vFps: number = 0;
  @Prop pfCachedMB: number = 0;
  @Prop pfSpeed: number = 0;
  @Prop pfReadMB: number = 0;
  @Prop pfTotalMB: number = 0;
  @Prop mpvCacheSec: number = 0;
  @Prop mpvSpeedMBps: number = 0;

  onSetView: (view: string) => void = () => {
  };
  onClose: () => void = () => {
  };
  onPickOption: (key: string) => void = () => {
  };
  onLock: () => void = () => {
  };

  private maxH(): number {
    const h: number = this.vh > 0 ? this.vh : 640;
    const avail: number = h - (this.safeTop + 52) - (this.safeBottom + 16) - 58;
    return avail > 160 ? avail : 160;
  }

  private subMenuValue(): string {
    if (this.hasExternalSub) {
      return '外挂字幕';
    }
    if (this.subTracks.length === 0) {
      return '无';
    }
    if (this.subCur < 0 || this.subCur >= this.subTracks.length) {
      return '关闭';
    }
    return this.subTracks[this.subCur].label;
  }

  private audioMenuValue(): string {
    if (this.audioTracks.length === 0 || this.audioCur < 0 || this.audioCur >= this.audioTracks.length) {
      return '默认';
    }
    return this.audioTracks[this.audioCur].label;
  }

  private skipLabel(): string {
    if (this.introEnd <= 0 && this.outroFromEnd <= 0) {
      return '未设置';
    }
    const a: string = this.introEnd > 0 ? fmtClock(this.introEnd) : '--';
    const b: string = this.outroFromEnd > 0 ? `-${fmtClock(this.outroFromEnd)}` : '--';
    return `${a} / ${b}`;
  }

  private bitrateLabel(): string {
    if (this.pfTotalMB <= 0 || this.dur <= 0) {
      return '--';
    }
    const mbps: number = this.pfTotalMB * 8 / this.dur;
    return `${mbps.toFixed(1)} Mbps（${(this.pfTotalMB / this.dur).toFixed(2)} MB/s）`;
  }

  @Builder
  OptionRow(label: string, active: boolean, key: string) {
    Row() {
      Text(label).fontSize(15)
        .fontColor(active ? '#5B9DFF' : '#F2F3F5')
        .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (active) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor(['#5B9DFF'])
      }
    }
    .width('100%')
    .height(50)
    .padding({ left: 16, right: 16 })
    .onClick(() => {
      this.onPickOption(key);
    })
  }

  @Builder
  MenuRow(label: string, value: string, key: string) {
    Row() {
      Text(label).fontSize(15).fontColor('#F2F3F5').layoutWeight(1)
      Text(value).fontSize(13).fontColor('#9AA0A6').margin({ right: 6 })
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: 118 })
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor(['#6B7280'])
    }
    .width('100%')
    .height(52)
    .padding({ left: 16, right: 14 })
    .onClick(() => {
      if (key === 'lock') {
        this.onLock();
        return;
      }
      this.onSetView(key);
    })
  }

  @Builder
  StatRow(name: string, value: string, warn: boolean) {
    Row() {
      Text(name).fontSize(14).fontColor('#9AA0A6').width(76)
      Text(value).fontSize(14)
        .fontColor(warn ? '#FF7A6B' : '#F2F3F5')
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .height(38)
    .padding({ left: 16, right: 14 })
  }

  build() {
    Column() {
      Row() {
        if (this.panelView !== 'main') {
          SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(15).fontColor(['#9AA0A6']).width(24)
            .onClick(() => {
              this.onSetView('main');
            })
        }
        Text(panelTitle(this.panelView)).fontSize(13).fontColor('#9AA0A6').layoutWeight(1)
        SymbolGlyph($r('sys.symbol.xmark')).fontSize(15).fontColor(['#9AA0A6']).onClick(() => {
          this.onClose();
        })
      }
      .width('100%')
      .height(46)
      .padding({ left: 16, right: 16 })

      Scroll() {
        Column() {
          if (this.panelView === 'main') {
            this.MenuRow('字幕', this.subMenuValue(), 'sub')
            Divider().color('#22FFFFFF')
            this.MenuRow('音轨', this.audioMenuValue(), 'audio')
            Divider().color('#22FFFFFF')
            this.MenuRow('缩放', zoomLabel(this.fit), 'zoom')
            Divider().color('#22FFFFFF')
            this.MenuRow('播放速度', `${this.speed}x`, 'speed')
            Divider().color('#22FFFFFF')
            this.MenuRow('循环播放', this.loop ? '开' : '关', 'loop')
            Divider().color('#22FFFFFF')
            this.MenuRow('跳过片头片尾', this.skipLabel(), 'skip')
            Divider().color('#22FFFFFF')
            this.MenuRow('兼容模式', this.compat ? '开（mpv）' : '关', 'compat')
            Divider().color('#22FFFFFF')
            this.MenuRow('播放统计', '', 'stats')
            Divider().color('#22FFFFFF')
            this.MenuRow('屏幕锁定', this.locked ? '开' : '关', 'lock')
          } else if (this.panelView === 'sub') {
            this.OptionRow('从文件加载字幕…', this.hasExternalSub, 'sub|file')
            Divider().color('#22FFFFFF')
            this.OptionRow('关闭', this.subCur < 0 && !this.hasExternalSub, 'sub|off')
            if (this.subTracks.length === 0) {
              Text('这个文件没有内嵌字幕').fontSize(12).fontColor('#9AA0A6')
                .width('100%').padding({ left: 14, top: 12, bottom: 12 })
            } else {
              ForEach(this.subTracks, (t: TrackInfo, i: number) => {
                this.OptionRow(t.label, this.subCur === i && !this.hasExternalSub, `sub|${i}`)
              }, (t: TrackInfo, i: number) => `s_${t.id}_${t.label}_${this.subCur === i && !this.hasExternalSub}`)
            }
          } else if (this.panelView === 'audio') {
            if (this.audioTracks.length === 0) {
              Text('这个文件只有一条音轨').fontSize(12).fontColor('#9AA0A6')
                .width('100%').padding({ left: 14, top: 12, bottom: 12 })
            } else {
              ForEach(this.audioTracks, (t: TrackInfo, i: number) => {
                this.OptionRow(t.label, this.audioCur === i, `audio|${i}`)
              }, (t: TrackInfo, i: number) => `a_${t.id}_${t.label}_${this.audioCur === i}`)
            }
          } else if (this.panelView === 'zoom') {
            this.OptionRow('适应屏幕', this.fit === 'fit', 'zoom|fit')
            this.OptionRow('裁剪填满', this.fit === 'crop', 'zoom|crop')
            this.OptionRow('拉伸铺满', this.fit === 'stretch', 'zoom|stretch')
            this.OptionRow('原始 100%', this.fit === 'orig', 'zoom|orig')
          } else if (this.panelView === 'speed') {
            ForEach(SPEEDS, (v: number) => {
              this.OptionRow(v === 1 ? '正常 1x' : `${v}x`, this.speed === v, `speed|${v}`)
            }, (v: number) => `sp_${v}_${this.speed === v}`)
          } else if (this.panelView === 'loop') {
            this.OptionRow('关闭', !this.loop, 'loop|off')
            this.OptionRow('开启', this.loop, 'loop|on')
          } else if (this.panelView === 'compat') {
            this.OptionRow('关闭 · 系统播放器', !this.compat, 'compat|off')
            this.OptionRow('开启 · mpv 兜底', this.compat, 'compat|on')
            Text('系统播放器解不了某些片源时（只剩 E-AC3 / DTS 音轨、内挂字幕轨损坏），'
              + '用 mpv 解码。会重新加载当前片并接上播放位置。'
              + '开启后对整个 App 生效，换片也继续用。')
              .fontSize(11).fontColor('#6B7280').width('100%')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          } else if (this.panelView === 'skip') {
            Text(`当前位置 ${fmtClock(this.pos)} · 本文件夹共用`)
              .fontSize(12).fontColor('#9AA0A6').width('100%')
              .padding({ left: 16, top: 10, bottom: 6 })
            this.OptionRow(this.introEnd > 0 ? `片头结束：${fmtClock(this.introEnd)}（重设）` : '把当前位置设为片头结束',
              false, 'skip|intro')
            Divider().color('#22FFFFFF')
            this.OptionRow(this.outroFromEnd > 0 ? `片尾：距结束 ${fmtClock(this.outroFromEnd)}（重设）` : '把当前位置设为片尾起点',
              false, 'skip|outro')
            Divider().color('#22FFFFFF')
            this.OptionRow('清除片头片尾', false, 'skip|clear')
            Text('设置后对本文件夹内所有视频生效。片头按绝对时间跳；片尾按「距结尾多少秒」算，每集时长不同也能对上。')
              .fontSize(11).fontColor('#6B7280').width('100%')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          } else if (this.panelView === 'stats') {
            this.StatRow('播放引擎', this.mode === 'mpv' ? 'mpv 兼容模式' : '系统 AVPlayer', false)
            this.StatRow('分辨率', this.resText, false)
            if (this.mode === 'mpv') {
              this.StatRow('前向缓冲', this.mpvCacheSec > 0 ? `${this.mpvCacheSec.toFixed(1)} 秒` : '--', false)
              this.StatRow('拉流速度', this.mpvSpeedMBps > 0 ? `${this.mpvSpeedMBps.toFixed(2)} MB/s` : '--', false)
            } else {
              this.StatRow('编码', this.vCodec.length > 0 ? this.vCodec : '--', false)
              this.StatRow('源帧率', this.vFps > 0 ? `${this.vFps.toFixed(0)} fps` : '--', false)
              this.StatRow('平均码率', this.bitrateLabel(), false)
              this.StatRow('预读缓存', this.pfCachedMB > 0 ? `${this.pfCachedMB} MB` : '--',
                this.pfCachedMB > 0 && this.pfCachedMB < 32)
              this.StatRow('上游速度', this.pfSpeed > 0 ? `${this.pfSpeed.toFixed(2)} MB/s` : '--',
                this.pfSpeed > 0 && this.pfSpeed < 3)
              this.StatRow('已预读至', this.pfReadMB > 0 ? `${this.pfReadMB} MB` : '--', false)
            }
            this.StatRow('播放位置', `${fmtClock(this.pos)} / ${fmtClock(this.dur)}`, false)
          }
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxHeight: this.maxH() })
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    }
    .width(248)
    .padding({ top: 2, bottom: 10 })
    .constraintSize({ maxHeight: this.maxH() + 58 })
    .backgroundColor('#E6000000')
    .borderRadius(16)
    .position({ right: this.safeRight + 12, top: this.safeTop + 52 })
    .transition(TransitionEffect.scale({ x: 0.9, y: 0.9, centerX: '100%', centerY: 0 })
      .combine(TransitionEffect.OPACITY)
      .animation({ curve: SPRING_UI }))
  }
}
