// 连点器: sequential repeated auto-clicker using the accessibility gesture channel.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/page_frame.dart';
import '../theme/theme.dart';

const _autoClickerChannel = MethodChannel('dsh/app');

class _ClickPoint {
  const _ClickPoint(this.x, this.y);

  final double x;
  final double y;

  Map<String, double> toJson() => {'x': x, 'y': y};
}

class AutoClickerPage extends StatefulWidget {
  const AutoClickerPage({super.key});

  @override
  State<AutoClickerPage> createState() => _AutoClickerPageState();
}

class _AutoClickerPageState extends State<AutoClickerPage> with WidgetsBindingObserver {
  static const _pointsKey = 'auto_clicker_points_v1';
  static const _intervalKey = 'auto_clicker_interval_v1';
  static const _loopsKey = 'auto_clicker_loops_v1';
  static const _loopDelayKey = 'auto_clicker_loop_delay_v1';
  static const _pressKey = 'auto_clicker_press_v1';

  final _interval = TextEditingController(text: '500');
  final _loops = TextEditingController(text: '1');
  final _loopDelay = TextEditingController(text: '1000');
  final _press = TextEditingController(text: '50');

  List<_ClickPoint> _points = const [];
  bool _connected = false;
  bool _running = false;
  bool _controllerVisible = false;
  bool _busy = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadConfig());
    unawaited(_refreshStatus());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _interval.dispose();
    _loops.dispose();
    _loopDelay.dispose();
    _press.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refreshStatus());
  }

  Future<void> _loadConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final pointsRaw = prefs.getString(_pointsKey);
      if (pointsRaw != null && pointsRaw.isNotEmpty) {
        final decoded = jsonDecode(pointsRaw);
        if (decoded is List) {
          _points = List.unmodifiable([
            for (final item in decoded)
              if (item is Map &&
                  item['x'] is num &&
                  item['y'] is num)
                _ClickPoint(
                  (item['x'] as num).toDouble().clamp(0.0, 1.0),
                  (item['y'] as num).toDouble().clamp(0.0, 1.0),
                ),
          ]);
        }
      }
      final interval = prefs.getInt(_intervalKey);
      final loops = prefs.getInt(_loopsKey);
      final loopDelay = prefs.getInt(_loopDelayKey);
      final press = prefs.getInt(_pressKey);
      if (interval != null) _interval.text = '$interval';
      if (loops != null) _loops.text = '$loops';
      if (loopDelay != null) _loopDelay.text = '$loopDelay';
      if (press != null) _press.text = '$press';
    } catch (_) {
      // Missing or corrupt preferences keep defaults.
    }
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _saveConfig({bool syncNative = true}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_pointsKey, jsonEncode([for (final point in _points) point.toJson()]));
      final interval = int.tryParse(_interval.text.trim());
      final loops = int.tryParse(_loops.text.trim());
      final loopDelay = int.tryParse(_loopDelay.text.trim());
      final press = int.tryParse(_press.text.trim());
      if (interval != null) await prefs.setInt(_intervalKey, interval.clamp(10, 60000));
      if (loops != null) await prefs.setInt(_loopsKey, loops.clamp(0, 99999));
      if (loopDelay != null) await prefs.setInt(_loopDelayKey, loopDelay.clamp(0, 600000));
      if (press != null) await prefs.setInt(_pressKey, press.clamp(10, 2000));
    } catch (_) {}
    if (syncNative) await _syncNativeConfig();
  }

  Map<String, Object?> _configPayload({List<_ClickPoint>? points}) {
    return {
      'points': [for (final point in (points ?? _points)) point.toJson()],
      'intervalMs': _readSetting(_interval, 500, 10, 60000),
      'loops': _readSetting(_loops, 1, 0, 99999),
      'loopDelayMs': _readSetting(_loopDelay, 1000, 0, 600000),
      'pressDurationMs': _readSetting(_press, 50, 10, 2000),
    };
  }

  Future<void> _syncNativeConfig() async {
    if (!_connected) return;
    try {
      await _autoClickerChannel.invokeMethod<bool>('autoClickerUpdateConfig', _configPayload());
    } catch (_) {}
  }

  bool _samePoints(List<_ClickPoint> a, List<_ClickPoint> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i].x - b[i].x).abs() > 0.0001 || (a[i].y - b[i].y).abs() > 0.0001) return false;
    }
    return true;
  }

  Future<void> _refreshStatus() async {
    try {
      final raw = await _autoClickerChannel.invokeMethod<Object?>('autoClickerStatus');
      if (!mounted || raw is! Map) return;
      final connected = raw['connected'] == true;
      final running = raw['running'] == true;
      final controller = raw['controller'] == true;
      final hasConfig = raw['hasConfig'] == true;
      List<_ClickPoint>? nativePoints;
      if (hasConfig) {
        final list = raw['points'];
        if (list is List) {
          nativePoints = [
            for (final item in list)
              if (item is Map && item['x'] is num && item['y'] is num)
                _ClickPoint(
                  (item['x'] as num).toDouble().clamp(0.0, 1.0),
                  (item['y'] as num).toDouble().clamp(0.0, 1.0),
                ),
          ];
        }
      }
      final pointsChanged = nativePoints != null && !_samePoints(nativePoints, _points);
      if (!mounted) return;
      if (connected != _connected || running != _running || controller != _controllerVisible || pointsChanged) {
        setState(() {
          _connected = connected;
          _running = running;
          _controllerVisible = controller;
          if (pointsChanged) _points = List.unmodifiable(nativePoints!);
        });
        if (pointsChanged) unawaited(_saveConfig(syncNative: false));
      }
    } catch (_) {}
  }

  void _toast(String message) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
  }

  Future<void> _openSettings() async {
    try {
      await _autoClickerChannel.invokeMethod<bool>('autoClickerOpenSettings');
      if (mounted) _toast('请在系统无障碍里开启「空分助手连点器」');
    } catch (_) {
      if (mounted) _toast('无法打开无障碍设置');
    }
  }

  Future<void> _toggleController() async {
    if (_busy) return;
    if (!_connected) {
      _toast('请先开启连点器无障碍服务');
      return;
    }
    setState(() => _busy = true);
    try {
      if (_controllerVisible) {
        final hidden = await _autoClickerChannel.invokeMethod<bool>('autoClickerHideController');
        if (!mounted) return;
        if (hidden == false) {
          _toast('运行中不能隐藏悬浮控制窗');
        } else {
          setState(() => _controllerVisible = false);
        }
      } else {
        await _saveConfig();
        final shown = await _autoClickerChannel.invokeMethod<bool>(
          'autoClickerShowController',
          _configPayload(),
        );
        if (!mounted) return;
        if (shown == true) {
          setState(() => _controllerVisible = true);
          _toast('已显示悬浮控制窗，可切到其他应用调整点位或开始/停止');
        }
      }
    } on PlatformException catch (error) {
      if (mounted) _toast(error.message ?? '悬浮控制窗操作失败');
    } catch (_) {
      if (mounted) _toast('悬浮控制窗操作失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickPoints() async {
    if (_busy) return;
    if (!_connected) {
      _toast('请先开启连点器无障碍服务');
      return;
    }
    setState(() => _busy = true);
    try {
      final raw = await _autoClickerChannel.invokeMethod<List<Object?>>(
        'autoClickerPickPoints',
        _configPayload(),
      );
      if (!mounted || raw == null) return;
      final next = <_ClickPoint>[];
      for (final item in raw) {
        if (item is Map && item['x'] is num && item['y'] is num) {
          next.add(
            _ClickPoint(
              (item['x'] as num).toDouble().clamp(0.0, 1.0),
              (item['y'] as num).toDouble().clamp(0.0, 1.0),
            ),
          );
        }
      }
      setState(() => _points = List.unmodifiable(next));
      await _saveConfig();
      if (mounted) _toast('已选择 ${_points.length} 个点位');
    } on PlatformException catch (error) {
      if (mounted) _toast(error.message ?? '取点失败');
    } catch (_) {
      if (mounted) _toast('取点失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  int _readSetting(TextEditingController controller, int fallback, int min, int max) {
    final value = int.tryParse(controller.text.trim()) ?? fallback;
    return value.clamp(min, max);
  }

  Future<void> _start() async {
    if (_busy || _running) return;
    if (!_connected) {
      _toast('请先开启连点器无障碍服务');
      return;
    }
    if (_points.isEmpty) {
      _toast('请先选择点击点位');
      return;
    }
    setState(() => _busy = true);
    try {
      final interval = _readSetting(_interval, 500, 10, 60000);
      final loops = _readSetting(_loops, 1, 0, 99999);
      final loopDelay = _readSetting(_loopDelay, 1000, 0, 600000);
      final press = _readSetting(_press, 50, 10, 2000);
      _interval.text = '$interval';
      _loops.text = '$loops';
      _loopDelay.text = '$loopDelay';
      _press.text = '$press';
      await _saveConfig();
      final started = await _autoClickerChannel.invokeMethod<bool>(
        'autoClickerStart',
        _configPayload(),
      );
      if (!mounted) return;
      if (started == true) {
        setState(() => _running = true);
        _toast('已开始连点，可切换到目标应用，点悬浮红色停止按钮结束');
      } else {
        _toast('启动连点失败');
      }
    } on PlatformException catch (error) {
      if (mounted) _toast(error.message ?? '启动连点失败');
    } catch (_) {
      if (mounted) _toast('启动连点失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stop() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _autoClickerChannel.invokeMethod<bool>('autoClickerStop');
      if (mounted) {
        setState(() => _running = false);
        _toast('已停止连点');
      }
    } catch (_) {
      if (mounted) _toast('停止连点失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _removePoint(int index) {
    final next = [..._points]..removeAt(index);
    setState(() => _points = List.unmodifiable(next));
    unawaited(_saveConfig());
  }

  void _movePoint(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _points.length) return;
    final next = [..._points];
    final item = next.removeAt(index);
    next.insert(target, item);
    setState(() => _points = List.unmodifiable(next));
    unawaited(_saveConfig());
  }

  BoxDecoration _cardDecoration(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return BoxDecoration(
      color: colors.onSurface.withValues(alpha: 0.045),
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.55)),
    );
  }

  Widget _numberRow(
    BuildContext context, {
    required String label,
    required String hint,
    required TextEditingController controller,
    required String suffix,
  }) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurface)),
                const SizedBox(height: 2),
                Text(hint, style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 108,
            child: TextField(
              controller: controller,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              textAlign: TextAlign.end,
              onSubmitted: (_) => unawaited(_saveConfig()),
              onTapOutside: (_) => unawaited(_saveConfig()),
              decoration: InputDecoration(
                isDense: true,
                border: const OutlineInputBorder(),
                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                suffixText: suffix,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return AppPage.list(
      title: '连点器',
      subtitle: const Text('按顺序循环自动点击屏幕'),
      children: [
        if (!_loaded)
          const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator()),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            child: Container(
              key: const ValueKey('auto-clicker-status-card'),
              padding: const EdgeInsets.all(16),
              decoration: _cardDecoration(context),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary.withValues(alpha: 0.12),
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(Icons.touch_app_outlined, size: 22, color: theme.colorScheme.primary),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('无障碍服务', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text(
                              _connected ? '已开启，可以取点和运行' : '未开启，需要在系统无障碍里启用「空分助手连点器」',
                              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        key: const ValueKey('auto-clicker-open-settings'),
                        onPressed: _openSettings,
                        child: Text(_connected ? '设置' : '去开启'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    key: const ValueKey('auto-clicker-controller-toggle'),
                    onPressed: _busy || !_connected ? null : () => unawaited(_toggleController()),
                    icon: Icon(
                      _controllerVisible
                          ? Icons.picture_in_picture_alt_outlined
                          : Icons.picture_in_picture_alt,
                      size: 20,
                    ),
                    label: Text(_controllerVisible ? '隐藏悬浮控制窗' : '显示悬浮控制窗'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                      textStyle: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            child: Container(
              key: const ValueKey('auto-clicker-params-card'),
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
              decoration: _cardDecoration(context),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('点击参数', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  _numberRow(
                    context,
                    label: '点击间隔',
                    hint: '每个点位点击后的等待时间',
                    controller: _interval,
                    suffix: 'ms',
                  ),
                  _numberRow(
                    context,
                    label: '循环次数',
                    hint: '0 表示无限循环，直到手动停止',
                    controller: _loops,
                    suffix: '次',
                  ),
                  _numberRow(
                    context,
                    label: '每轮间隔',
                    hint: '一轮点位全部点完后等待时间',
                    controller: _loopDelay,
                    suffix: 'ms',
                  ),
                  _numberRow(
                    context,
                    label: '按压时长',
                    hint: '每次点击按住屏幕的时间',
                    controller: _press,
                    suffix: 'ms',
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),
        ],
      ],
    );
  }
}
