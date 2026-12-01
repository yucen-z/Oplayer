import { SPRING_UI, SPRING_FAST, SHIFT_SM } from '../common/Motion';
import { fmtTime } from './PlayerTypes';

/**
 * 独立顶栏、底栏与手势 HUD 组件，隔离 10Hz 进度条刷新作用域。
 */
@Component
export struct PlayerTopBar {
  @Prop title: string = '播放';
  @Prop embedded: boolean = false;
  @Prop safeTop: number = 0;
  @Prop safeLeft: number = 0;
  @Prop safeRight: number = 0;
  onClose: () => void = () => {
  };
  onTogglePanel: () => void = () => {
  };

  build() {
    Column() {
      Row() {
        Column() {
          SymbolGlyph(this.embedded ? $r('sys.symbol.xmark') : $r('sys.symbol.chevron_left'))
            .fontSize(20).fontColor(['#FFFFFF'])
        }
        .width(40).height(40).borderRadius(20)
        .backgroundColor('#26FFFFFF')
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.onClose();
        })
        Text(this.title).fontSize(15).fontColor('#fff').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1).margin({ left: 4 })
        Column() {
          SymbolGlyph($r('sys.symbol.more')).fontSize(20).fontColor(['#FFFFFF'])
        }
        .width(40).height(40).borderRadius(20)
        .backgroundColor('#26FFFFFF')
        .justifyContent(FlexAlign.Center)
        .onClick(() => {
          this.onTogglePanel();
        })
      }
      .width('100%')
      .height(48)
      .padding({ left: this.safeLeft + 4, right: this.safeRight + 4 })
      .linearGradient({ angle: 180, colors: [['#CC000000', 0], ['#00000000', 1]] })
    }
    .width('100%')
    .position({ left: 0, right: 0, top: 0 })
    .padding({ top: this.safeTop + 8 })
    .transition(TransitionEffect.translate({ y: -SHIFT_SM })
      .combine(TransitionEffect.OPACITY)
      .animation({ curve: SPRING_UI }))
  }
}

@Component
export struct PlayerBottomBar {
  @Prop pos: number = 0;
  @Prop dur: number = 0;
  @Prop scrubDraft: number = -1;
  @Prop paused: boolean = false;
  @Prop fullscreen: boolean = false;
  @Prop safeBottom: number = 0;
  @Prop safeLeft: number = 0;
  @Prop safeRight: number = 0;

  onScrubBegin: () => void = () => {
  };
  onScrubUpdate: (v: number) => void = () => {
  };
  onScrubEnd: (v: number) => void = () => {
  };
  onLock: () => void = () => {
  };
  onSeekBy: (delta: number) => void = () => {
  };
  onEpisode: (delta: number) => void = () => {
  };
  onTogglePlay: () => void = () => {
  };
  onToggleFullscreen: () => void = () => {
  };

  @Builder
  CtrlBtn(icon: Resource, size: number, iconPx: number, action: () => void) {
    Column() {
      Image(icon)
        .width(iconPx > 0 ? iconPx : (size > 50 ? 26 : 21))
        .height(iconPx > 0 ? iconPx : (size > 50 ? 26 : 21))
        .fillColor('#FFFFFF')
        .draggable(false)
    }
    .width(size)
    .height(size)
    .borderRadius(size / 2)
    .backgroundColor('#26FFFFFF')
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      action();
    })
  }

  build() {
    Column() {
      Column() {
        Row() {
          Text(this.scrubDraft >= 0 ? fmtTime(this.scrubDraft) : fmtTime(this.pos))
            .fontSize(12)
            .fontColor(this.scrubDraft >= 0 ? '#5B9DFF' : '#fff')
            .width(58)
          Slider({
            value: this.scrubDraft >= 0 ? this.scrubDraft : this.pos,
            min: 0,
            max: this.dur > 0 ? this.dur : 1,
            step: 0.5
          })
            .layoutWeight(1)
            .enabled(this.dur > 0)
            .blockColor(this.scrubDraft >= 0 ? '#5B9DFF' : '#FFFFFF')
            .selectedColor(this.scrubDraft >= 0 ? '#5B9DFF' : '#FFFFFF')
            .trackColor('#33FFFFFF')
            .onChange((v: number, m: SliderChangeMode) => {
              if (m === SliderChangeMode.Begin) {
                this.onScrubBegin();
                return;
              }
              if (m === SliderChangeMode.Moving) {
                this.onScrubUpdate(v);
                return;
              }
              this.onScrubEnd(v);
            })
          Text(this.dur > 0 ? fmtTime(this.dur) : '--:--')
            .fontSize(12)
            .fontColor('#fff')
            .width(58).textAlign(TextAlign.End)
        }
        .width('100%')

        Row({ space: 8 }) {
          this.CtrlBtn($r('app.media.ic_lock'), 40, 0, () => {
            this.onLock();
          })
          this.CtrlBtn($r('app.media.ic_back10'), 44, 0, () => {
            this.onSeekBy(-10);
          })
          this.CtrlBtn($r('app.media.ic_prev_ep'), 44, 27, () => {
            this.onEpisode(-1);
          })
          Column() {
            SymbolGlyph(this.paused ? $r('sys.symbol.play_fill') : $r('sys.symbol.pause_fill'))
              .fontSize(28)
              .fontColor(['#FFFFFF'])
          }
          .width(56)
          .height(56)
          .borderRadius(28)
          .backgroundColor('#26FFFFFF')
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.onTogglePlay();
          })
          this.CtrlBtn($r('app.media.ic_next_ep'), 44, 27, () => {
            this.onEpisode(1);
          })
          this.CtrlBtn($r('app.media.ic_fwd10'), 44, 0, () => {
            this.onSeekBy(10);
          })
          Column() {
            SymbolGlyph(this.fullscreen
              ? $r('sys.symbol.arrowtriangle_2_inward_square')
              : $r('sys.symbol.arrow_outward_and_rectangle'))
              .fontSize(21)
              .fontColor(['#FFFFFF'])
          }
          .width(44)
          .height(44)
          .borderRadius(22)
          .backgroundColor('#26FFFFFF')
          .justifyContent(FlexAlign.Center)
          .onClick(() => {
            this.onToggleFullscreen();
          })
        }
        .width('100%')
        .justifyContent(FlexAlign.SpaceEvenly)
        .margin({ top: 2 })
      }
      .width('100%')
      .padding({ left: this.safeLeft + 14, right: this.safeRight + 14, bottom: this.safeBottom + 10 })
      .linearGradient({ angle: 0, colors: [['#CC000000', 0], ['#00000000', 1]] })
    }
    .width('100%')
    .position({ left: 0, right: 0, bottom: 0 })
    .transition(TransitionEffect.translate({ y: SHIFT_SM })
      .combine(TransitionEffect.OPACITY)
      .animation({ curve: SPRING_UI }))
  }
}

@Component
export struct PlayerHud {
  @Prop hudKind: string = '';
  @Prop hud: string = '';
  @Prop hudRatio: number = 0;

  build() {
    if (this.hudKind === 'bright' || this.hudKind === 'vol') {
      Column() {
        Image(this.hudKind === 'bright' ? $r('app.media.ic_brightness') : $r('app.media.ic_volume'))
          .width(16)
          .height(16)
          .objectFit(ImageFit.Contain)
          .margin({ bottom: 8 })
        Stack({ alignContent: Alignment.Bottom }) {
          Column().width(6).height(150).borderRadius(3).backgroundColor('#4DFFFFFF')
          Column().width(6).height(150 * this.hudRatio).borderRadius(3).backgroundColor('#FFFFFF')
        }
        .width(6)
        .height(150)
        Text(`${Math.round(this.hudRatio * 100)}`).fontSize(11).fontColor('#FFFFFF').margin({ top: 8 })
      }
      .width(44)
      .padding({ top: 12, bottom: 12 })
      .backgroundColor('#66000000')
      .borderRadius(10)
      .position({
        left: this.hudKind === 'bright' ? 18 : undefined,
        right: this.hudKind === 'vol' ? 18 : undefined,
        top: 120
      })
      .transition(TransitionEffect.translate({
        x: this.hudKind === 'bright' ? -SHIFT_SM : SHIFT_SM
      })
        .combine(TransitionEffect.OPACITY)
        .animation({ curve: SPRING_FAST }))
    } else {
      Column() {
        if (this.hudKind === 'scrub') {
          Text(this.hud).fontSize(26).fontWeight(FontWeight.Medium).fontColor('#fff')
        } else {
          Text(this.hud).fontSize(16).fontColor('#fff')
        }
      }
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })
      .backgroundColor('#99000000')
      .borderRadius(10)
      .transition(TransitionEffect.scale({ x: 0.94, y: 0.94 })
        .combine(TransitionEffect.OPACITY)
        .animation({ curve: SPRING_FAST }))
    }
  }
}
