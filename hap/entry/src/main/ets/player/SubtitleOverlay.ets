import { SubStyle, DEFAULT_STYLE } from '../common/Subtitle';
import { SPRING_FAST } from '../common/Motion';

/**
 * 独立字幕渲染子组件：隔离字幕文本/样式重绘，不触发播放器主面板与控制栏重建。
 */
@Component
export struct SubtitleOverlay {
  @Prop text: string = '';
  @Prop style: SubStyle = DEFAULT_STYLE;
  @Prop vh: number = 360;
  @Prop safeTop: number = 0;
  @Prop safeBottom: number = 0;

  private fontVp(): number {
    const h: number = this.vh > 0 ? this.vh : 360;
    const v: number = h * this.style.fontSize / 100;
    return Math.max(12, Math.min(48, v));
  }

  private marginVp(): number {
    const h: number = this.vh > 0 ? this.vh : 360;
    return h * this.style.marginV / 100;
  }

  private textAlignMode(): TextAlign {
    const col: number = (this.style.align - 1) % 3;
    if (col === 0) {
      return TextAlign.Start;
    }
    if (col === 2) {
      return TextAlign.End;
    }
    return TextAlign.Center;
  }

  build() {
    if (this.text.length > 0) {
      Text(this.text)
        .fontSize(this.fontVp())
        .fontColor(this.style.color)
        .fontWeight(this.style.bold ? FontWeight.Bold : FontWeight.Normal)
        .fontStyle(this.style.italic ? FontStyle.Italic : FontStyle.Normal)
        .textAlign(this.textAlignMode())
        .textShadow({
          radius: Math.max(2, this.fontVp() * this.style.outlineWidth / 100),
          color: this.style.outlineColor,
          offsetX: 0,
          offsetY: 0
        })
        .maxLines(6)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('88%')
        .position(this.style.align >= 7
          ? { left: '6%', top: this.safeTop + this.marginVp() + 12 }
          : (this.style.align >= 4
            ? { left: '6%', top: '45%' }
            : { left: '6%', bottom: this.safeBottom + this.marginVp() + 52 }))
        .hitTestBehavior(HitTestMode.None)
        .transition(TransitionEffect.OPACITY.animation({ curve: SPRING_FAST }))
    }
  }
}
