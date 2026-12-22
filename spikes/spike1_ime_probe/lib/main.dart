// Debug-only SPIKE-1 probe UI (not production code).
// Renders a bottom panel inside a transparent AccessibilityService overlay with
// a TextField near the bottom and a save button, and reports MediaQuery/rect
// metrics to the native host over `spike1/probe`.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const MethodChannel _probeChannel = MethodChannel(
  'spike1/probe',
  StandardMethodCodec(),
);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProbeApp());
}

class ProbeApp extends StatelessWidget {
  const ProbeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2F6FED)),
      ),
      home: const ProbePage(),
    );
  }
}

class ProbePage extends StatefulWidget {
  const ProbePage({super.key});

  @override
  State<ProbePage> createState() => _ProbePageState();
}

class _ProbePageState extends State<ProbePage> {
  final GlobalKey _fieldKey = GlobalKey(debugLabel: 'remarkField');
  final GlobalKey _saveKey = GlobalKey(debugLabel: 'saveBtn');
  final GlobalKey _panelKey = GlobalKey(debugLabel: 'panel');
  final GlobalKey _copyKey = GlobalKey(debugLabel: 'copyBtn');
  final GlobalKey _pasteKey = GlobalKey(debugLabel: 'pasteBtn');
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focusNode = FocusNode(debugLabel: 'remarkField');

  MediaQueryData? _mq;
  String _clipLog = 'clip: -';
  int _copySeq = 0;
  int _saveSeq = 0;
  String _saveLog = '保存';
  String _lastSent = '';
  bool _reportScheduled = false;
  int? _hostInsetPx;
  String _rectLine = 'fieldPx=- savePx=-';

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _focusNode.addListener(_onChanged);
    _probeChannel.setMethodCallHandler(_onHostCall);
  }

  Future<Object?> _onHostCall(MethodCall call) async {
    if (!mounted) return null;
    switch (call.method) {
      case 'setHostInset':
        setState(() => _hostInsetPx = (call.arguments as num?)?.toInt());
        _scheduleReport();
        break;
      case 'setText':
        final String text = (call.arguments as Object?)?.toString() ?? '';
        _controller.text = text;
        _controller.selection = TextSelection.collapsed(offset: text.length);
        break;
      case 'command':
        final String cmd = (call.arguments as Object?).toString();
        switch (cmd) {
          case 'blur':
            _focusNode.unfocus();
            await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
            break;
          case 'focus':
            _focusNode.requestFocus();
            break;
          case 'clear':
            _controller.clear();
            break;
          default:
            break;
        }
        if (mounted) setState(() {});
        break;
      default:
        break;
    }
    return null;
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _probeChannel.setMethodCallHandler(null);
    _controller.removeListener(_onChanged);
    _focusNode.removeListener(_onChanged);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _copyTest() async {
    _copySeq += 1;
    _probeChannel.invokeMethod<void>('log', <String, Object?>{
      'event': 'copyStart',
      'seq': _copySeq,
    }).catchError((Object _) {});
    final text = 'SPIKE1_COPY_$_copySeq';
    String log;
    try {
      await Clipboard.setData(ClipboardData(text: text));
      log = 'copy ok "$text"';
    } catch (e) {
      log = 'copy ERR ${e.runtimeType}: ${e.toString().split('\n').first}';
    }
    _probeChannel.invokeMethod<void>('log', <String, Object?>{
      'event': 'copyDone',
      'log': log,
    }).catchError((Object _) {});
    if (!mounted) return;
    setState(() => _clipLog = log);
    _scheduleReport();
  }

  Future<void> _pasteTest() async {
    _probeChannel.invokeMethod<void>('log', <String, Object?>{
      'event': 'pasteStart',
    }).catchError((Object _) {});
    String log;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null) {
        log = 'paste -> null';
      } else {
        final shown = text.length > 24 ? '${text.substring(0, 24)}…' : text;
        log = 'paste -> "$shown" (${text.length})';
        if (mounted) {
          _controller.text = text;
          _controller.selection = TextSelection.collapsed(offset: text.length);
        }
      }
    } catch (e) {
      log = 'paste ERR ${e.runtimeType}: ${e.toString().split('\n').first}';
    }
    _probeChannel.invokeMethod<void>('log', <String, Object?>{
      'event': 'pasteDone',
      'log': log,
    }).catchError((Object _) {});
    if (!mounted) return;
    setState(() => _clipLog = log);
    _scheduleReport();
  }

  List<double>? _pxRect(GlobalKey key, double dpr) {
    final BuildContext? ctx = key.currentContext;
    if (ctx == null) return null;
    final RenderObject? ro = ctx.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
    final Offset off = ro.localToGlobal(Offset.zero);
    return <double>[
      off.dx * dpr,
      off.dy * dpr,
      (off.dx + ro.size.width) * dpr,
      (off.dy + ro.size.height) * dpr,
    ];
  }

  void _scheduleReport() {
    if (_reportScheduled) return;
    _reportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportScheduled = false;
      _report();
    });
  }

  void _report() {
    final MediaQueryData? mq = _mq;
    if (mq == null || !mounted) return;
    final double dpr = mq.devicePixelRatio;
    final List<double>? fieldPx = _pxRect(_fieldKey, dpr);
    final List<double>? savePx = _pxRect(_saveKey, dpr);
    final Map<String, Object?> payload = <String, Object?>{
      'reason': 'frame',
      'dpr': dpr,
      'screenPx': <double>[mq.size.width * dpr, mq.size.height * dpr],
      'sizeDp': <double>[mq.size.width, mq.size.height],
      'viewInsetsDp': <double>[
        mq.viewInsets.left,
        mq.viewInsets.top,
        mq.viewInsets.right,
        mq.viewInsets.bottom,
      ],
      'viewPaddingDp': <double>[
        mq.viewPadding.left,
        mq.viewPadding.top,
        mq.viewPadding.right,
        mq.viewPadding.bottom,
      ],
      'paddingDp': <double>[
        mq.padding.left,
        mq.padding.top,
        mq.padding.right,
        mq.padding.bottom,
      ],
      'fieldPx': fieldPx,
      'savePx': savePx,
      'copyPx': _pxRect(_copyKey, dpr),
      'pastePx': _pxRect(_pasteKey, dpr),
      'panelPx': _pxRect(_panelKey, dpr),
      'focus': _focusNode.hasFocus,
      'text': _controller.text,
      'selection': <int>[
        _controller.selection.baseOffset,
        _controller.selection.extentOffset,
      ],
      'clipLog': _clipLog,
      'saveLog': _saveLog,
      'hostInsetPx': _hostInsetPx,
    };
    String fmt(List<double>? r) => r == null
        ? '-'
        : '[${r.map((double v) => v.toStringAsFixed(0)).join(',')}]';
    final String newRectLine =
        'fieldPx=${fmt(fieldPx)} savePx=${fmt(savePx)}';
    if (newRectLine != _rectLine) {
      _rectLine = newRectLine;
      if (mounted) setState(() {});
    }
    final String encoded = payload.toString();
    // Compare with JSON encoding (toString is stable for LinkedHashMap order).
    if (encoded == _lastSent) return;
    _lastSent = encoded;
    _probeChannel.invokeMethod<void>('log', payload).catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    final MediaQueryData mq = MediaQuery.of(context);
    _mq = mq;
    _scheduleReport();

    final double hostInsetDp = (_hostInsetPx ?? 0) / mq.devicePixelRatio;
    final double contentBottom = math.max(
      math.max(mq.padding.bottom, mq.viewPadding.bottom),
      math.max(mq.viewInsets.bottom, hostInsetDp),
    );
    final bool landscape = mq.size.width > mq.size.height;
    final double panelHeight = mq.size.height * (landscape ? 0.96 : 0.66);
    final ThemeData theme = Theme.of(context);
    final Color onPanel = theme.colorScheme.onSurface;

    final String metricsLine =
        'size=${mq.size.width.toStringAsFixed(0)}x${mq.size.height.toStringAsFixed(0)} '
        'dpr=${mq.devicePixelRatio.toStringAsFixed(2)} '
        'viewInsets.b=${mq.viewInsets.bottom.toStringAsFixed(1)} '
        'viewPadding.b=${mq.viewPadding.bottom.toStringAsFixed(1)} '
        'padding.b=${mq.padding.bottom.toStringAsFixed(1)} '
        'hostInsetPx=${_hostInsetPx ?? -1}';
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (PointerDownEvent e) {
        _probeChannel.invokeMethod<void>('log', <String, Object?>{
          'event': 'pointerDown',
          'x': e.position.dx,
          'y': e.position.dy,
          'kind': e.kind.toString(),
        }).catchError((Object _) {});
      },
      child: Material(
      color: Colors.transparent,
      child: Stack(
        children: <Widget>[
          const Positioned.fill(child: ColoredBox(color: Color(0x99000000))),
          Positioned(
            left: 8,
            right: 8,
            top: 24,
            child: IgnorePointer(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xCC000000),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  'SPIKE-1 DEBUG\n$metricsLine\n$_rectLine',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    height: 1.25,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              key: _panelKey,
              height: panelHeight,
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(28),
                ),
              ),
              child: Padding(
                padding: EdgeInsets.fromLTRB(16, 12, 16, 8 + contentBottom),
                child: CustomScrollView(
                  slivers: <Widget>[
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  'SPIKE-1 悬浮记账面板探针',
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    color: onPanel,
                                    fontWeight: FontWeight.w600,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Text(
                                'ime=${mq.viewInsets.bottom.toStringAsFixed(0)}',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: onPanel,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: <Widget>[
                              OutlinedButton(
                                key: _copyKey,
                                onPressed: _copyTest,
                                child: const Text('复制测试'),
                              ),
                              const SizedBox(width: 8),
                              OutlinedButton(
                                key: _pasteKey,
                                onPressed: _pasteTest,
                                child: const Text('粘贴测试'),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _clipLog,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11),
                                ),
                              ),
                            ],
                          ),
                          const Spacer(),
                          TextField(
                            key: _fieldKey,
                            controller: _controller,
                            focusNode: _focusNode,
                            autofocus: false,
                            minLines: 1,
                            maxLines: 2,
                            style: const TextStyle(fontSize: 16),
                            decoration: const InputDecoration(
                              border: OutlineInputBorder(),
                              labelText: '备注（底部附近）',
                              hintText: '输入中文/English',
                            ),
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            height: 52,
                            child: FilledButton(
                              key: _saveKey,
                              onPressed: () {
                                _saveSeq += 1;
                                setState(() => _saveLog = '保存 ($_saveSeq)');
                              },
                              child: Text(_saveLog),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
