// 测试用平台通道桩：为恢复/备份空间预检返回充足可用字节，其它方法保持
// MissingPluginException（与未注册通道一致）。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel testPlatformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

void installStorageFreeBytes(int? bytes) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(testPlatformChannel, (call) async {
        if (call.method == 'storageFreeBytes') return bytes;
        throw MissingPluginException();
      });
}

void installGenerousStorageFreeBytes({int bytes = 1 << 40}) {
  installStorageFreeBytes(bytes);
}

void removeStorageFreeBytesMock() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(testPlatformChannel, null);
}
