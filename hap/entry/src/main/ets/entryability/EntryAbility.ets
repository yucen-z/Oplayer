import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import hego from 'libhego.so';
import { diagError, diagInfo, diagWarn, flushDiagLogSync, initDiagLog } from '../common/DiagLog';

export default class EntryAbility extends UIAbility {
  private mainWin: window.Window | undefined = undefined;

  private updateSafeArea(win: window.Window): void {
    try {
      const uiCtx = win.getUIContext();
      const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const nav: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const cut: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      AppStorage.setOrCreate('safeTop', uiCtx.px2vp(sys.topRect.height));
      AppStorage.setOrCreate('safeBottom', uiCtx.px2vp(nav.bottomRect.height));
      // 横屏时挖孔/刘海在左右两侧，只读上下会让返回按钮、进度条被摄像头挡住
      AppStorage.setOrCreate('safeLeft', uiCtx.px2vp(Math.max(sys.leftRect.width, cut.leftRect.width)));
      AppStorage.setOrCreate('safeRight', uiCtx.px2vp(Math.max(sys.rightRect.width, cut.rightRect.width)));
    } catch (e) {
      diagWarn('Ability', `updateSafeArea failed: ${(e as Error).message ?? ''}`);
    }
  }

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    initDiagLog(this.context.filesDir);
    AppStorage.setOrCreate('appForeground', true);
    diagInfo('Ability', 'onCreate');
  }

  onDestroy(): void {
    diagInfo('Ability', 'onDestroy');
    flushDiagLogSync();
    try {
      hego.olStopAsync().catch(() => {
      });
    } catch (e) {
      diagWarn('Ability', `olStopAsync onDestroy failed: ${(e as Error).message ?? ''}`);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    diagInfo('Ability', 'onWindowStageCreate');
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        diagError('Ability', `Failed to load content: ${JSON.stringify(err) ?? ''}`);
        return;
      }
      windowStage.getMainWindow().then((win: window.Window) => {
        this.mainWin = win;
        this.updateSafeArea(win);
        win.on('avoidAreaChange', () => {
          this.updateSafeArea(win);
        });
      }).catch(() => {
      });
    });
  }

  onWindowStageDestroy(): void {
    diagInfo('Ability', 'onWindowStageDestroy');
    if (this.mainWin !== undefined) {
      try {
        this.mainWin.off('avoidAreaChange');
      } catch (e) {
        // 忽略窗口已释放
      }
      this.mainWin = undefined;
    }
  }

  onForeground(): void {
    AppStorage.setOrCreate('appForeground', true);
    diagInfo('Ability', 'onForeground');
  }

  onBackground(): void {
    AppStorage.setOrCreate('appForeground', false);
    diagInfo('Ability', 'onBackground');
    flushDiagLogSync();
  }
}
