import { curves } from '@kit.ArkUI';

/**
 * 全应用统一动效。
 *
 * 用官方 @ohos.curves 的 springMotion（物理弹簧）而不是 EaseInOut：
 * 弹簧曲线时长由参数决定，收尾带一点自然减速，不会像匀速曲线那样"停得很硬"。
 */

// 页面级：整页进出、大块布局变化
export const SPRING_PAGE: curves.ICurve = curves.springMotion(0.36, 0.94);

// 弹层/面板：出现要快、收尾要稳
export const SPRING_UI: curves.ICurve = curves.springMotion(0.28, 0.95);

// 轻量反馈：按压、HUD、状态文字
export const SPRING_FAST: curves.ICurve = curves.springMotion(0.2, 1.0);

// 位移距离（vp），统一大小
export const SHIFT_SM: number = 12;
export const SHIFT_MD: number = 28;
export const SHIFT_LG: number = 64;
