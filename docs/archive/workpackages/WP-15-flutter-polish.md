# WP-15 Flutter 打磨与验收（M7 收官）

## 前置
WP-11~14 全部完成。本包 = 对照走查 + 缺口清零 + 旧 UI 退役评估 + 完成审计更新。

## 清单
1. **对照走查**：以旧 egui 版功能清单（GOALS §7 完成审计 + docs/evidence/m7-*.png）为基线，
   Flutter 版逐页核对：首页/记一笔(四档+键盘+分类+账户+时间+备注+币种)/明细(月导航/日分组/编辑/软删/
   报销)/账户/分类(五 Tab+排序)/账本(切换/币种)/图表(月年+横条+折线)/回收站(五 Tab)/预算/周期/报销。
   缺口逐条补齐（允许触碰全部 Flutter 文件）。
2. **旧 UI 退役评估**：Flutter 版全验收后——
   - xxjz-android 的 ui/ 模块与 host-preview bin **保留**（宿主预览与回归基线用途，报告评估去留建议）；
   - 旧 `xtask dist` 产物与 Flutter APK 双轨并存确认无冲突；
   - GOALS.md ADR 表标注 ADR-1/6 状态为「被 ADR-16 取代」。
3. **审计更新**：GOALS.md §7 追加「Flutter 版（M7）审计」小节——四门快照、flutter analyze 0、
   页面清单、遗留项（真机手测清单更新：CJK 组合输入改由系统 IME 保障→抽验即可）。
4. **真机手测清单刷新**：GOALS §7.4 改写为 Flutter 版口径（CJK 输入降级为抽验；真机自动记账 +
   POST_NOTIFICATIONS 不变；新增：Material 3 深浅色跟随真机系统验证）。

## 验收
1. 四门（fmt/clippy/test/dist）+ `flutter analyze` 0 issue + `flutter build apk --release`。
2. 全页面深浅色截图归档 docs/evidence/flutter-final/（11 页 ×2 色）。
3. GOALS §7 审计小节 + README WP-15 ✅。

## 红线
同前；发现旧 egui 版有而 Flutter 版缺的功能一律补齐（不得以「后续再说」降级）。
