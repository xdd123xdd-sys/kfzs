// 录音纪要: records a meeting on this phone, transcribes each utterance with
// the same recognizer order as 语音输入 (callRecognizerProvider), then lets the
// account / engine model write the minutes. Records stay on this device.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../l10n/l10n.dart';
import '../../speech/speech_audio.dart';
import '../../speech/voice_cloud.dart';
import '../../state/meeting_minutes_ai.dart';
import '../shell/page_frame.dart';
import '../speech/speech_ui.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

class _MeetingRecord {
  const _MeetingRecord({
    required this.id,
    required this.createdAt,
    required this.transcript,
    required this.summary,
  });

  final String id;
  final DateTime createdAt;
  final String transcript;
  final String summary;

  Map<String, Object?> toJson() => {
    'id': id,
    'createdAt': createdAt.toIso8601String(),
    'transcript': transcript,
    'summary': summary,
  };

  static _MeetingRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final createdRaw = raw['createdAt'];
    final createdAt = createdRaw is String ? DateTime.tryParse(createdRaw) : null;
    final transcript = raw['transcript'];
    final summary = raw['summary'];
    if (id is! String || createdAt == null || transcript is! String || summary is! String) return null;
    return _MeetingRecord(id: id, createdAt: createdAt, transcript: transcript, summary: summary);
  }
}

Future<File> _recordsFile() async {
  final dir = await getApplicationDocumentsDirectory();
  return File('${dir.path}/meeting_minutes.json');
}

Future<List<_MeetingRecord>> _loadRecords() async {
  try {
    final file = await _recordsFile();
    if (!await file.exists()) return const [];
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! List) return const [];
    return [for (final raw in decoded) _MeetingRecord.fromJson(raw)].whereType<_MeetingRecord>().toList();
  } catch (_) {
    return const [];
  }
}

Future<void> _saveRecords(List<_MeetingRecord> records) async {
  final file = await _recordsFile();
  await file.writeAsString(jsonEncode([for (final r in records) r.toJson()]));
}

String _formatElapsed(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60);
  return h > 0 ? '${two(h)}:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

String _formatDate(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

enum _MinutesPhase { idle, starting, recording, finishing, summarizing }

class MeetingMinutesPage extends ConsumerStatefulWidget {
  const MeetingMinutesPage({super.key});

  @override
  ConsumerState<MeetingMinutesPage> createState() => _MeetingMinutesPageState();
}

class _MeetingMinutesPageState extends ConsumerState<MeetingMinutesPage> {
  late final SpeechAudio _audio;
  _MinutesPhase _phase = _MinutesPhase.idle;
  final _level = ValueNotifier<double>(0);
  final _segments = <String>[];
  final _history = <_MeetingRecord>[];
  VoiceCloud? _recognizer;
  StreamSubscription<SpeechAudioEvent>? _events;
  Future<void> _queue = Future.value();
  int _pending = 0;
  Duration _elapsed = Duration.zero;
  Timer? _ticker;
  String? _error;
  String _summary = '';
  bool _loadingHistory = true;

  bool get _active => _phase != _MinutesPhase.idle;

  @override
  void initState() {
    super.initState();
    _audio = ref.read(speechAudioProvider);
    unawaited(_loadHistory());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    unawaited(_events?.cancel());
    if (_phase == _MinutesPhase.recording || _phase == _MinutesPhase.finishing) {
      unawaited(_audio.stopCall().catchError((Object _) {}));
    }
    _level.dispose();
    super.dispose();
  }

  Future<void> _loadHistory() async {
    final records = await _loadRecords();
    if (!mounted) return;
    setState(() {
      _history
        ..clear()
        ..addAll(records);
      _loadingHistory = false;
    });
  }

  Future<void> _persistHistory() async {
    try {
      await _saveRecords(_history);
    } catch (_) {}
  }

  Future<void> _start() async {
    if (_active) return;
    setState(() {
      _phase = _MinutesPhase.starting;
      _error = null;
      _summary = '';
      _segments.clear();
      _pending = 0;
      _elapsed = Duration.zero;
    });
    _level.value = 0;
    VoiceCloud? recognizer;
    try {
      recognizer = await ref.read(callRecognizerProvider)();
    } catch (_) {
      recognizer = null;
    }
    if (!mounted) return;
    if (recognizer == null) {
      setState(() {
        _phase = _MinutesPhase.idle;
        _error = '没有可用的语音识别服务，请先在「设置 › 语音输入」中配置';
      });
      return;
    }
    _recognizer = recognizer;
    await _events?.cancel();
    _events = _audio.events.listen(_onAudioEvent);
    final status = await _audio.startCall(
      bargeIn: false,
      pause: CallPause.normal,
      background: true,
      title: '录音纪要',
    );
    if (!mounted) return;
    if (status != CallStart.ok) {
      await _events?.cancel();
      _events = null;
      _recognizer = null;
      setState(() {
        _phase = _MinutesPhase.idle;
        _error = switch (status) {
          CallStart.permission => '需要麦克风权限，请在系统设置中允许后重试',
          CallStart.microphone => '无法打开麦克风，可能被其他应用占用',
          _ => '当前设备暂不支持录音',
        };
      });
      return;
    }
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _elapsed += const Duration(seconds: 1));
    });
    setState(() => _phase = _MinutesPhase.recording);
  }

  void _onAudioEvent(SpeechAudioEvent event) {
    if (!mounted) return;
    if (event is Utterance) {
      if (_phase == _MinutesPhase.recording || _phase == _MinutesPhase.finishing) {
        _enqueue(event.wav);
      }
      return;
    }
    if (event is MicLevel) {
      _level.value = event.value.clamp(0.0, 1.0).toDouble();
      return;
    }
    if (event is CallError) {
      setState(() => _error = '录音出错：${event.reason}');
      unawaited(_stop());
      return;
    }
    if (event is CallActionEvent && event.action == 'hangup') {
      unawaited(_stop());
    }
  }

  void _enqueue(Uint8List wav) {
    if (wav.length < 44 + 9600) return;
    _pending++;
    if (mounted) setState(() {});
    _queue = _queue.then((_) async {
      final recognizer = _recognizer;
      if (recognizer == null) return;
      try {
        final text = (await recognizer.transcribe(wav)).trim();
        if (!mounted) return;
        if (text.isNotEmpty) setState(() => _segments.add(text));
      } catch (error) {
        if (!mounted) return;
        setState(() => _error = speechErrorText(context.l10n, error, listening: true));
      } finally {
        _pending--;
        if (mounted) setState(() {});
      }
    });
  }

  Future<void> _stop() async {
    if (_phase != _MinutesPhase.recording) return;
    setState(() => _phase = _MinutesPhase.finishing);
    _ticker?.cancel();
    _ticker = null;
    _level.value = 0;
    try {
      await _audio.stopCall();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await _queue;
    await _events?.cancel();
    _events = null;
    final transcript = _segments.join('\n').trim();
    if (!mounted) return;
    if (transcript.isEmpty) {
      setState(() {
        _phase = _MinutesPhase.idle;
        _recognizer = null;
        _error ??= '没有识别到内容，请靠近说话人后重试';
      });
      return;
    }
    final recordId = DateTime.now().microsecondsSinceEpoch.toString();
    final createdAt = DateTime.now();
    _history.insert(0, _MeetingRecord(id: recordId, createdAt: createdAt, transcript: transcript, summary: ''));
    unawaited(_persistHistory());
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _phase = _MinutesPhase.summarizing;
      _recognizer = null;
    });
    try {
      final summary = await summarizeMeetingMinutes(container, transcript);
      if (!mounted) return;
      setState(() {
        _summary = summary;
        _phase = _MinutesPhase.idle;
      });
      final index = _history.indexWhere((r) => r.id == recordId);
      if (index >= 0) {
        _history[index] = _MeetingRecord(id: recordId, createdAt: createdAt, transcript: transcript, summary: summary);
        await _persistHistory();
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _phase = _MinutesPhase.idle;
        _error = error is StateError ? error.message : '生成纪要失败，请检查网络或账户登录状态';
      });
    }
  }

  Future<void> _deleteRecord(String id) async {
    setState(() => _history.removeWhere((r) => r.id == id));
    await _persistHistory();
  }

  BoxDecoration _cardDecoration(ThemeData theme) => BoxDecoration(
    color: theme.colorScheme.onSurface.withValues(alpha: 0.045),
    borderRadius: BorderRadius.circular(20),
    border: Border.all(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.55)),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return AppPage.list(
      title: '录音纪要',
      subtitle: const Text('录音转写 · 自动生成会议纪要'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _controlCard(theme, dsh),
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            child: Text(
              error,
              key: const ValueKey('meeting-minutes-error'),
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error, height: 1.5),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _transcriptCard(theme, dsh),
        ),
        if (_phase == _MinutesPhase.summarizing || _summary.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            child: _summaryCard(theme, dsh),
          ),
        _historySection(theme, dsh),
        const SizedBox(height: 20),
      ],
    );
  }

  Widget _controlCard(ThemeData theme, DshColors dsh) {
    final recording = _phase == _MinutesPhase.recording;
    final busy = _phase == _MinutesPhase.starting || _phase == _MinutesPhase.finishing || _phase == _MinutesPhase.summarizing;
    final status = switch (_phase) {
      _MinutesPhase.idle => _segments.isEmpty && _summary.isEmpty ? '点击开始录音，会议结束后自动整理纪要' : '录音已结束',
      _MinutesPhase.starting => '正在准备录音…',
      _MinutesPhase.recording => '正在录音，尽量把手机放在桌面上',
      _MinutesPhase.finishing => '正在整理转写内容…',
      _MinutesPhase.summarizing => '正在生成会议纪要…',
    };
    return Container(
      key: const ValueKey('meeting-minutes-control'),
      padding: const EdgeInsets.all(16),
      decoration: _cardDecoration(theme),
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
                child: Icon(
                  recording ? Icons.fiber_manual_record : AppIcons.voice,
                  size: 22,
                  color: recording ? theme.colorScheme.error : theme.colorScheme.primary,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(status, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(
                      _formatElapsed(_elapsed),
                      key: const ValueKey('meeting-minutes-timer'),
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ValueListenableBuilder<double>(
            valueListenable: _level,
            builder: (context, level, _) => ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: recording ? level.clamp(0.0, 1.0) : 0,
                minHeight: 4,
                color: theme.colorScheme.primary,
                backgroundColor: theme.colorScheme.onSurface.withValues(alpha: 0.08),
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (recording)
            FilledButton.icon(
              key: const ValueKey('meeting-minutes-stop'),
              onPressed: () => unawaited(_stop()),
              icon: const Icon(Icons.stop_rounded, size: 20),
              label: const Text('结束并生成纪要'),
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.error,
                foregroundColor: theme.colorScheme.onError,
                minimumSize: const Size.fromHeight(50),
              ),
            )
          else
            FilledButton.icon(
              key: const ValueKey('meeting-minutes-start'),
              onPressed: busy ? null : () => unawaited(_start()),
              icon: const Icon(Icons.mic_none_outlined, size: 20),
              label: Text(busy ? '处理中…' : '开始录音'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
            ),
        ],
      ),
    );
  }

  Widget _transcriptCard(ThemeData theme, DshColors dsh) {
    final hasTranscript = _segments.isNotEmpty;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: _cardDecoration(theme),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('实时转写', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
              if (_pending > 0)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.8)),
                    const SizedBox(width: 6),
                    Text('识别中 $_pending 段', style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (!hasTranscript)
            Text(
              _phase == _MinutesPhase.recording ? '开始说话，停顿后会自动转写…' : '还没有转写内容',
              style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary, height: 1.5),
            )
          else
            SelectableText(
              _segments.join('\n'),
              key: const ValueKey('meeting-minutes-transcript'),
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.55),
            ),
        ],
      ),
    );
  }

  Widget _summaryCard(ThemeData theme, DshColors dsh) {
    return Container(
      key: const ValueKey('meeting-minutes-summary'),
      padding: const EdgeInsets.all(16),
      decoration: _cardDecoration(theme),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Text('会议纪要', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
            ],
          ),
          const SizedBox(height: 10),
          if (_phase == _MinutesPhase.summarizing)
            Row(
              children: [
                const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Text('正在根据转写生成纪要…', style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary)),
              ],
            )
          else if (_summary.isNotEmpty)
            SelectableText(_summary, style: theme.textTheme.bodyMedium?.copyWith(height: 1.6)),
        ],
      ),
    );
  }

  Widget _historySection(ThemeData theme, DshColors dsh) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('历史记录', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          if (_loadingHistory)
            const Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_history.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text('还没有录音纪要记录', style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary)),
            )
          else
            for (final record in _history)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
                  decoration: _cardDecoration(theme),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _formatDate(record.createdAt),
                              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          IconButton(
                            tooltip: '删除',
                            icon: Icon(AppIcons.delete, size: 18, color: dsh.textTertiary),
                            onPressed: () => unawaited(_deleteRecord(record.id)),
                          ),
                        ],
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (record.summary.isNotEmpty)
                              SelectableText(
                                record.summary,
                                style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
                              )
                            else
                              Text('未生成纪要', style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
                            const SizedBox(height: 4),
                            ExpansionTile(
                              tilePadding: EdgeInsets.zero,
                              childrenPadding: const EdgeInsets.only(bottom: 8),
                              minTileHeight: 40,
                              title: Text(
                                '查看转写',
                                style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary),
                              ),
                              children: [
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: SelectableText(
                                    record.transcript,
                                    style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}
