// 统一联网总开关「联网控制」的状态门（ADR-0091，纯 Dart，不联网）。
//
// 为什么用三态（未加载 / 开 / 关）而不是简单 bool：启动时 DB 可能尚未打开、
// 迁移/救援可能处于 pending，读取配置也可能失败；这些情况下必须 fail-closed
//（不发起新请求），但又不能把失败缓存成「已加载关闭」，否则 DB/store 恢复后
// 无法重试读取真实意愿。键缺失/损坏值则按产品默认「开」处理。
//
// 加载失败不向启动闸门抛出：联网开关读不到不应把用户拦在启动救援页，界面照常
// 进入、effective 关闭、零请求，后续 guard()/reload() 再重试。
library;

import 'package:flutter/foundation.dart' show ChangeNotifier, visibleForTesting;

import 'rust/api.dart' as rust;

/// 配置键：联网总开关（`'1'` 开 / `'0'` 关；缺失或损坏按默认开）。
const String kNetworkEnabledKey = 'network_enabled';

/// 对外有效三态在内部的具体状态值（是否可用还取决于已加载/加载中/失败标志）。
enum NetworkGateState {
  /// 已加载且配置为开。
  enabled,

  /// 已加载且配置为关，或读取失败时的 fail-closed 状态。
  disabled,
}

/// 联网总开关关闭或尚未就绪时由 [NetworkGate.guard] 抛出的稳定异常。
///
/// `toString()` 固定以稳定错误码 `network_disabled` 开头，`message` 只放可读
/// 短句；原始码不作为用户文案，也不拼接 URL/底层异常。
class NetworkDisabledException implements Exception {
  /// 创建异常（默认可读短句）。
  const NetworkDisabledException([this.message = '联网总开关已关闭']);

  /// 稳定错误码（全应用唯一）。
  static const String code = 'network_disabled';

  /// 面向上层的可读短句。
  final String message;

  @override
  String toString() => '$code: $message';
}

/// 配置读取函数类型。
typedef NetworkConfigReader = Future<String> Function(String key);

/// 配置写入函数类型。
typedef NetworkConfigWriter = Future<void> Function(String key, String value);

/// 联网总开关状态机与守卫（单例 [instance]）。
class NetworkGate extends ChangeNotifier {
  /// 创建 gate；测试可注入 config reader/writer（生产使用 bridge 配置读写）。
  NetworkGate({
    NetworkConfigReader? readConfig,
    NetworkConfigWriter? writeConfig,
  }) : _defaultReader = readConfig ?? _bridgeReadConfig,
       _defaultWriter = writeConfig ?? _bridgeWriteConfig,
       _readConfig = readConfig ?? _bridgeReadConfig,
       _writeConfig = writeConfig ?? _bridgeWriteConfig;

  /// 进程内唯一实例。
  static final NetworkGate instance = NetworkGate();

  static Future<String> _bridgeReadConfig(String key) =>
      rust.getConfig(key: key);

  static Future<void> _bridgeWriteConfig(String key, String value) =>
      rust.setConfig(key: key, value: value);

  final NetworkConfigReader _defaultReader;
  final NetworkConfigWriter _defaultWriter;
  NetworkConfigReader _readConfig;
  NetworkConfigWriter _writeConfig;

  bool _storeReady = false;
  bool _loaded = false;
  bool _loadFailed = false;
  bool _loading = false;
  Future<void>? _inFlight;
  int _writeGeneration = 0;
  NetworkGateState _state = NetworkGateState.enabled;
  bool? _override;
  bool _restoreWriteFailed = false;

  /// 有效开关：override 优先；否则必须已 attach、非加载中、已成功加载、
  /// 未失败且状态为开。未加载/加载中/失败/读取关闭一律返回 false。
  bool get enabled => _override != null
      ? _override!
      : (_storeReady &&
            !_loading &&
            _loaded &&
            !_loadFailed &&
            _state == NetworkGateState.enabled);

  /// 恢复前捕获本机意图专用的「已成功加载且非加载中」判断（不受 override 影响）。
  bool get isLoadedForRestore =>
      _storeReady && _loaded && !_loadFailed && !_loading;

  /// 恢复前捕获：上次成功加载的结果是否为显式关闭（不受 override 影响）。
  bool get wasLoadedOff =>
      isLoadedForRestore && _state == NetworkGateState.disabled;

  /// 当前内部状态（仅测试/诊断；effective 值以 [enabled] 为准）。
  NetworkGateState get state => _state;

  /// 是否已 attach 到已打开的 DB/store。
  bool get storeReady => _storeReady;

  /// 是否正在读取配置（加载中按未加载处理）。
  bool get loading => _loading;

  /// 直接读取一条原始配置（不经状态机）；恢复前旧库意图捕获用，与注入的
  /// config reader 保持一致。
  Future<String> readConfigValue(String key) => _readConfig(key);

  NetworkGateState _parseValue(String raw) {
    final value = raw.trim().toLowerCase();
    if (value == '0' || value == 'false') return NetworkGateState.disabled;
    if (value == '1' || value == 'true') return NetworkGateState.enabled;
    // 缺失/空串/未知/损坏值：产品默认开。
    return NetworkGateState.enabled;
  }

  /// 标记 store 已就绪并读取 `network_enabled`；仅由已确认 `ensureDb()` 成功且
  /// `!pendingMigration` 的路径调用。读异常内部吞掉（不抛给启动闸门）。
  Future<void> attachStoreAndReload() async {
    _storeReady = true;
    await _load();
  }

  /// 重新读取 `network_enabled`；未 attach 时直接返回，不读配置、不抛。
  Future<void> reload() {
    if (!_storeReady) return Future<void>.value();
    return _load();
  }

  Future<void> _load() {
    final pending = _inFlight;
    if (pending != null) return pending;
    _loading = true;
    final generation = _writeGeneration;
    notifyListeners();
    late final Future<void> tracked;
    tracked = _read(generation).whenComplete(() {
      if (identical(_inFlight, tracked)) {
        _inFlight = null;
      }
    });
    _inFlight = tracked;
    return tracked;
  }

  Future<void> _read(int generation) async {
    try {
      final raw = await _readConfig(kNetworkEnabledKey);
      if (generation != _writeGeneration) {
        // 读期间 setEnabled 已成功写回：旧读结果作废，不覆盖写入值。
        return;
      }
      _state = _restoreWriteFailed
          ? NetworkGateState.disabled
          : _parseValue(raw);
      _loaded = true;
      _loadFailed = false;
      _loading = false;
      notifyListeners();
    } catch (_) {
      if (generation != _writeGeneration) {
        return;
      }
      // fail-closed：不缓存为已加载，供后续 guard()/reload() 重试。
      _loaded = false;
      _loadFailed = true;
      _state = NetworkGateState.disabled;
      _loading = false;
      notifyListeners();
    }
  }

  /// 发起网络动作前的统一守卫；关闭/未就绪/失败时抛 [NetworkDisabledException]。
  Future<void> guard() async {
    if (_override != null) {
      if (_override == true) return;
      throw const NetworkDisabledException();
    }
    if (!_storeReady) {
      // 未 attach：不读 config、不重试 reload、不发起请求。
      throw const NetworkDisabledException();
    }
    if (_loading) {
      final pending = _inFlight;
      if (pending != null) {
        await pending;
      }
    } else if (!_loaded) {
      // 已 ready 但未加载（含上次读取失败）：仅重试一次，不循环。
      await reload();
    }
    if (_override != null) {
      if (_override == true) return;
      throw const NetworkDisabledException();
    }
    if (_storeReady &&
        !_loading &&
        _loaded &&
        !_loadFailed &&
        _state == NetworkGateState.enabled) {
      return;
    }
    throw const NetworkDisabledException();
  }

  /// 写入总开关并同步内存状态；要求已 attach，否则抛 [StateError] 且不写配置。
  ///
  /// 写成功才更新状态并清 `_loading`/`_loadFailed`，同时递增写世代作废在途旧读；
  /// 写失败保持原状态并把错误抛给调用方展示。
  Future<void> setEnabled(bool value) async {
    if (!_storeReady) {
      throw StateError('NetworkGate is not attached to a ready store');
    }
    await _writeConfig(kNetworkEnabledKey, value ? '1' : '0');
    _writeGeneration++;
    _inFlight = null;
    _restoreWriteFailed = false;
    _state = value ? NetworkGateState.enabled : NetworkGateState.disabled;
    _loaded = true;
    _loadFailed = false;
    _loading = false;
    notifyListeners();
  }

  /// 恢复后回写 `'0'` 失败时在当前进程保持 fail-closed。
  ///
  /// 配置可能仍是恢复值；后续 reload 也不能把有效状态翻回开，直到用户显式
  /// [setEnabled] 成功写入一次。这样页面返回后的外壳 reload 不会绕过保护。
  void failClosedForRestoreWriteFailure() {
    _writeGeneration++;
    _inFlight = null;
    _restoreWriteFailed = true;
    _state = NetworkGateState.disabled;
    _loaded = true;
    _loadFailed = false;
    _loading = false;
    notifyListeners();
  }

  /// 测试缝：强制覆盖 effective 开关（生产代码禁止使用）。
  @visibleForTesting
  void overrideForTest({bool enabled = true}) {
    _override = enabled;
    notifyListeners();
  }

  /// 测试缝：注入 config reader/writer（生产代码禁止使用）。
  @visibleForTesting
  void configureForTest({
    NetworkConfigReader? readConfig,
    NetworkConfigWriter? writeConfig,
  }) {
    _readConfig = readConfig ?? _defaultReader;
    _writeConfig = writeConfig ?? _defaultWriter;
  }

  /// 测试缝：复位全部状态与测试注入（含 `_loading`/在途 Future/写世代）。
  @visibleForTesting
  void resetForTest() {
    _override = null;
    _restoreWriteFailed = false;
    _storeReady = false;
    _loaded = false;
    _loadFailed = false;
    _loading = false;
    _inFlight = null;
    _writeGeneration++;
    _state = NetworkGateState.enabled;
    _readConfig = _defaultReader;
    _writeConfig = _defaultWriter;
  }
}
