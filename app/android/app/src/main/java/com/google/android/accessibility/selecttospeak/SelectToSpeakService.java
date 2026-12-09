package com.google.android.accessibility.selecttospeak;

import com.cxincx.rstar.RstarAccessibilityService;

/**
 * 与系统“选择朗读”服务同名类的无障碍服务（ADR-0056）。
 *
 * <p>只是类名伪装：逻辑全部继承 {@link RstarAccessibilityService}；JNI 符号绑定在
 * 父类，子类实例调用时仍走 `Java_com_cxincx_rstar_RstarAccessibilityService_*`。
 * 是否真能影响微信的节点混淆，必须由真机 A/B 判定，不能当作保证。
 */
public class SelectToSpeakService extends RstarAccessibilityService {}
