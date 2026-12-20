// 公共测试 harness（WP-15 B03）：显式注入平台语言。
//
// 根 `RstarApp` 解锁应用语言后会跟随平台 locale；测试宿主默认 en_US，直接
// pump `RstarApp` 且断言中文文案的既有用例需在 setUp 中显式注入中文，
// 避免默认 locale 变化造成既有断言雪崩。英文回归用例自行注入英文。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 测试用中文 Locale。
const Locale kTestLocaleZh = Locale('zh');

/// 测试用英文 Locale。
const Locale kTestLocaleEn = Locale('en');

/// 把测试宿主平台语言显式设为 [locale]（在 setUp 中调用）。
void setTestPlatformLocale(Locale locale) {
  final dispatcher =
      TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher;
  dispatcher.localesTestValue = <Locale>[locale];
  dispatcher.localeTestValue = locale;
}

/// 清除测试宿主平台语言覆盖（在 tearDown 中调用）。
void clearTestPlatformLocale() {
  final dispatcher =
      TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher;
  dispatcher.clearLocalesTestValue();
  dispatcher.clearLocaleTestValue();
}
