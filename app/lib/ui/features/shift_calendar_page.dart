// 倒班日历: a local-first shift rota prototype inspired by SimpleShiftScheduler.
// Stores the selected rotation, team and per-day adjustments on this device only.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../common/app_sheet.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

enum ShiftKind { morning, middle, night, rest }

extension ShiftKindCopy on ShiftKind {
  String get label => switch (this) {
    ShiftKind.morning => '白班',
    ShiftKind.middle => '中班',
    ShiftKind.night => '夜班',
    ShiftKind.rest => '休息',
  };

  String get short => switch (this) {
    ShiftKind.morning => '白',
    ShiftKind.middle => '中',
    ShiftKind.night => '夜',
    ShiftKind.rest => '休',
  };

  Color get color => switch (this) {
    ShiftKind.morning => const Color(0xFFE89A2B),
    ShiftKind.middle => const Color(0xFF3B82F6),
    ShiftKind.night => const Color(0xFF8B5CF6),
    ShiftKind.rest => const Color(0xFF10B981),
  };
}

class ShiftTime {
  const ShiftTime(this.startMinutes, this.endMinutes);

  final int startMinutes;
  final int endMinutes;
}

const _defaultShiftTimes = <ShiftKind, ShiftTime>{
  ShiftKind.morning: ShiftTime(8 * 60, 16 * 60),
  ShiftKind.middle: ShiftTime(16 * 60, 0),
  ShiftKind.night: ShiftTime(0, 8 * 60),
};

String _clockText(int minutes) {
  final normalized = minutes % (24 * 60);
  return '${_two(normalized ~/ 60)}:${_two(normalized % 60)}';
}

String _shiftTimeText(ShiftKind kind, Map<ShiftKind, ShiftTime> times) {
  if (kind == ShiftKind.rest) return '休息日';
  final time = times[kind] ?? _defaultShiftTimes[kind]!;
  final start = _clockText(time.startMinutes);
  final end = _clockText(time.endMinutes);
  return time.endMinutes <= time.startMinutes ? '$start-次日$end' : '$start-$end';
}

class ShiftPreset {
  const ShiftPreset({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.pattern,
    required this.teamCount,
  });

  final String id;
  final String name;
  final String subtitle;
  final List<ShiftKind> pattern;
  final int teamCount;

  int get stride => pattern.length ~/ teamCount;

  int cycleIndex(DateTime date, DateTime start, int team) {
    final days = _dayOnly(date).difference(_dayOnly(start)).inDays;
    final offset = team * stride;
    return ((days + offset) % pattern.length + pattern.length) % pattern.length;
  }

  ShiftKind shiftAt(DateTime date, DateTime start, int team) => pattern[cycleIndex(date, start, team)];
}

const _presets = <ShiftPreset>[
  ShiftPreset(
    id: 'four-shift-three',
    name: '四班三倒',
    subtitle: '白白中中夜夜休休',
    pattern: [
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.middle,
      ShiftKind.middle,
      ShiftKind.night,
      ShiftKind.night,
      ShiftKind.rest,
      ShiftKind.rest,
    ],
    teamCount: 4,
  ),
  ShiftPreset(
    id: 'two-white-two-night-four-rest',
    name: '两白两夜四休',
    subtitle: '白白夜夜休休休休',
    pattern: [
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.night,
      ShiftKind.night,
      ShiftKind.rest,
      ShiftKind.rest,
      ShiftKind.rest,
      ShiftKind.rest,
    ],
    teamCount: 4,
  ),
  ShiftPreset(
    id: 'three-shift-two',
    name: '三班两倒',
    subtitle: '白白夜夜休休',
    pattern: [
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.night,
      ShiftKind.night,
      ShiftKind.rest,
      ShiftKind.rest,
    ],
    teamCount: 3,
  ),
  ShiftPreset(
    id: 'four-rest-two',
    name: '上四休二',
    subtitle: '白白白白休休',
    pattern: [
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.rest,
      ShiftKind.rest,
    ],
    teamCount: 3,
  ),
  ShiftPreset(
    id: 'long-day',
    name: '长白班',
    subtitle: '白白白白白休休',
    pattern: [
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.morning,
      ShiftKind.rest,
      ShiftKind.rest,
    ],
    teamCount: 1,
  ),
];

DateTime _dayOnly(DateTime date) => DateTime(date.year, date.month, date.day);

String _dateKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

String _two(int value) => value.toString().padLeft(2, '0');

String _fmtDate(DateTime date) => '${date.year}-${_two(date.month)}-${_two(date.day)}';

String _teamLabel(int index) => const ['一班', '二班', '三班', '四班', '五班', '六班'][index.clamp(0, 5)];

String _patternText(List<ShiftKind> pattern) => pattern.map((kind) => kind.short).join();

String _weekdayLabel(DateTime date) =>
    const ['周一', '周二', '周三', '周四', '周五', '周六', '周日'][date.weekday - 1];

const _presetKey = 'shift_calendar_preset_v1';
const _teamKey = 'shift_calendar_team_v1';
const _startKey = 'shift_calendar_start_v1';
const _overrideKey = 'shift_calendar_overrides_v1';
const _patternsKey = 'shift_calendar_patterns_v1';
const _teamNamesKey = 'shift_calendar_team_names_v1';
const _teamMembersKey = 'shift_calendar_team_members_v1';
const _shiftTimesKey = 'shift_calendar_shift_times_v1';

String _memberKey(String presetId, int team) => '$presetId:$team';

Map<ShiftKind, ShiftTime> _shiftTimesFromPrefs(SharedPreferences prefs) {
  final times = <ShiftKind, ShiftTime>{..._defaultShiftTimes};
  try {
    final raw = prefs.getString(_shiftTimesKey);
    if (raw != null && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final kinds = ShiftKind.values.asNameMap();
        for (final entry in decoded.entries) {
          final kind = entry.key is String ? kinds[entry.key] : null;
          final value = entry.value;
          if (kind == null || kind == ShiftKind.rest || value is! Map) continue;
          final start = value['start'];
          final end = value['end'];
          if (start is num && end is num) {
            times[kind] = ShiftTime(start.toInt().clamp(0, 1439), end.toInt().clamp(0, 1439));
          }
        }
      }
    }
  } catch (_) {}
  return times;
}

class ShiftCalendarPage extends StatefulWidget {
  const ShiftCalendarPage({super.key});

  @override
  State<ShiftCalendarPage> createState() => _ShiftCalendarPageState();
}

class _ShiftCalendarPageState extends State<ShiftCalendarPage> {
  late DateTime _today;
  late DateTime _month;
  late DateTime _start;
  ShiftPreset _preset = _presets.first;
  int _team = 0;
  Map<String, ShiftKind> _overrides = {};
  Map<String, List<ShiftKind>> _patterns = {};
  Map<String, List<String>> _teamNames = {};
  Map<String, List<String>> _teamMembers = {};
  Map<ShiftKind, ShiftTime> _shiftTimes = {..._defaultShiftTimes};
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    final now = _dayOnly(DateTime.now());
    _today = now;
    _month = DateTime(now.year, now.month);
    _start = DateTime(now.year, now.month, 1);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final presetId = prefs.getString(_presetKey);
      final preset = _presets.where((item) => item.id == presetId).firstOrNull ?? _presets.first;
      final patternsRaw = prefs.getString(_patternsKey);
      if (patternsRaw != null && patternsRaw.isNotEmpty) {
        final decoded = jsonDecode(patternsRaw);
        if (decoded is Map) {
          final kinds = ShiftKind.values.asNameMap();
          final parsed = <String, List<ShiftKind>>{};
          for (final entry in decoded.entries) {
            final value = entry.value;
            if (entry.key is! String || value is! List) continue;
            final pattern = [for (final item in value) if (item is String) ?kinds[item]];
            if (pattern.isNotEmpty) parsed[entry.key as String] = List.unmodifiable(pattern);
          }
          _patterns = parsed;
        }
      }
      final teamNamesRaw = prefs.getString(_teamNamesKey);
      if (teamNamesRaw != null && teamNamesRaw.isNotEmpty) {
        final decoded = jsonDecode(teamNamesRaw);
        if (decoded is Map) {
          final parsed = <String, List<String>>{};
          for (final entry in decoded.entries) {
            final value = entry.value;
            if (entry.key is! String || value is! List) continue;
            final names = [
              for (final item in value)
                if (item is String && item.trim().isNotEmpty) item.trim(),
            ];
            if (names.isNotEmpty) parsed[entry.key as String] = List.unmodifiable(names);
          }
          _teamNames = parsed;
        }
      }
      final membersRaw = prefs.getString(_teamMembersKey);
      if (membersRaw != null && membersRaw.isNotEmpty) {
        final decoded = jsonDecode(membersRaw);
        if (decoded is Map) {
          final parsed = <String, List<String>>{};
          for (final entry in decoded.entries) {
            final value = entry.value;
            if (entry.key is! String || value is! List) continue;
            final names = [
              for (final item in value)
                if (item is String && item.trim().isNotEmpty) item.trim(),
            ];
            if (names.isNotEmpty) parsed[entry.key as String] = List.unmodifiable(names);
          }
          _teamMembers = parsed;
        }
      }
      _shiftTimes = _shiftTimesFromPrefs(prefs);
      _preset = _resolvedPreset(preset);
      final team = prefs.getInt(_teamKey);
      if (team != null) _team = team.clamp(0, _preset.teamCount - 1);
      final start = DateTime.tryParse(prefs.getString(_startKey) ?? '');
      if (start != null) _start = _dayOnly(start);
      final raw = prefs.getString(_overrideKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final parsed = <String, ShiftKind>{};
          final kinds = ShiftKind.values.asNameMap();
          for (final entry in decoded.entries) {
            final kind = kinds[entry.value];
            if (entry.key is String && kind != null) parsed[entry.key as String] = kind;
          }
          _overrides = parsed;
        }
      }
    } catch (_) {
      // Unavailable or corrupt preferences: keep the defaults for this run.
    }
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _saveSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_presetKey, _preset.id);
      await prefs.setInt(_teamKey, _team);
      await prefs.setString(_startKey, _dateKey(_start));
    } catch (_) {}
  }

  Future<void> _saveOverrides() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _overrideKey,
        jsonEncode({for (final entry in _overrides.entries) entry.key: entry.value.name}),
      );
    } catch (_) {}
  }

  Future<void> _savePatterns() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _patternsKey,
        jsonEncode({
          for (final entry in _patterns.entries)
            entry.key: [for (final kind in entry.value) kind.name],
        }),
      );
    } catch (_) {}
  }

  Future<void> _saveTeamNames() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_teamNamesKey, jsonEncode(_teamNames));
    } catch (_) {}
  }

  Future<void> _saveTeamMembers() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _teamMembersKey,
        jsonEncode(_teamMembers),
      );
    } catch (_) {}
  }

  Future<void> _saveShiftTimes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _shiftTimesKey,
        jsonEncode({
          for (final entry in _shiftTimes.entries)
            entry.key.name: {'start': entry.value.startMinutes, 'end': entry.value.endMinutes},
        }),
      );
    } catch (_) {}
  }

  Future<void> _pickShiftTime(ShiftKind kind, {required bool start}) async {
    if (kind == ShiftKind.rest) return;
    final current = _shiftTimes[kind] ?? _defaultShiftTimes[kind]!;
    final minutes = start ? current.startMinutes : current.endMinutes;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60),
    );
    if (picked == null || !mounted) return;
    final value = picked.hour * 60 + picked.minute;
    setState(() {
      final next = {..._shiftTimes};
      next[kind] = ShiftTime(
        start ? value : current.startMinutes,
        start ? current.endMinutes : value,
      );
      _shiftTimes = next;
    });
    unawaited(_saveShiftTimes());
  }

  ShiftTime _timeOf(ShiftKind kind) => _shiftTimes[kind] ?? _defaultShiftTimes[kind]!;

  String _startText(ShiftKind kind) => _clockText(_timeOf(kind).startMinutes);

  String _endText(ShiftKind kind) {
    final time = _timeOf(kind);
    final text = _clockText(time.endMinutes);
    return time.endMinutes <= time.startMinutes ? '次日$text' : text;
  }

  List<String> _membersOf(int team) => _teamMembers[_memberKey(_preset.id, team)] ?? const [];

  Future<void> _addMember() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('添加${_teamName(_team)}成员'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 20,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(hintText: '请输入姓名'),
          onSubmitted: (value) => Navigator.pop(dialog, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, controller.text), child: const Text('添加')),
        ],
      ),
    );
    // 延后到下一帧再 dispose，避免弹窗树尚未完全移除时 TextField 仍依赖 controller 导致 _dependents.isEmpty 断言失败
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    if (name == null || !mounted) return;
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    final key = _memberKey(_preset.id, _team);
    final current = [...?_teamMembers[key]];
    if (current.contains(trimmed)) return;
    current.add(trimmed);
    setState(() => _teamMembers[key] = List.unmodifiable(current));
    unawaited(_saveTeamMembers());
  }

  void _removeMember(String name) {
    final key = _memberKey(_preset.id, _team);
    final current = [...?_teamMembers[key]];
    current.remove(name);
    setState(() {
      if (current.isEmpty) {
        _teamMembers.remove(key);
      } else {
        _teamMembers[key] = List.unmodifiable(current);
      }
    });
    unawaited(_saveTeamMembers());
  }

  ShiftPreset _resolvedPreset(ShiftPreset base) {
    final pattern = _patterns[base.id] ?? base.pattern;
    return ShiftPreset(
      id: base.id,
      name: base.name,
      subtitle: _patternText(pattern),
      pattern: pattern,
      teamCount: base.teamCount,
    );
  }

  String _teamName(int index) => _teamNames[_preset.id]?[index] ?? _teamLabel(index);

  ShiftKind _shiftOf(DateTime date) {
    final override = _overrides[_dateKey(date)];
    if (override != null) return override;
    return _preset.shiftAt(date, _start, _team);
  }

  int _cycleDay(DateTime date) => _preset.cycleIndex(date, _start, _team) + 1;

  int _daysToRest() {
    for (var i = 0; i < _preset.pattern.length * 2; i++) {
      if (_shiftOf(_today.add(Duration(days: i))) == ShiftKind.rest) return i;
    }
    return 0;
  }

  ({int work, int rest, int night, int hours}) _monthStats() {
    final lastDay = DateTime(_month.year, _month.month + 1, 0).day;
    var work = 0;
    var rest = 0;
    var night = 0;
    for (var day = 1; day <= lastDay; day++) {
      final shift = _shiftOf(DateTime(_month.year, _month.month, day));
      if (shift == ShiftKind.rest) {
        rest++;
      } else {
        work++;
        if (shift == ShiftKind.night) night++;
      }
    }
    return (work: work, rest: rest, night: night, hours: work * 8);
  }

  void _changeMonth(int delta) {
    setState(() => _month = DateTime(_month.year, _month.month + delta));
  }

  void _goToday() {
    setState(() {
      _month = DateTime(_today.year, _today.month);
      _selected = _today;
    });
  }

  DateTime? _selected;

  void _applyPreset(ShiftPreset preset) {
    if (preset.id == _preset.id) return;
    setState(() {
      _preset = _resolvedPreset(preset);
      if (_team >= _preset.teamCount) _team = 0;
      _overrides = {};
      _selected = null;
    });
    unawaited(_saveSettings());
    unawaited(_saveOverrides());
  }

  Future<void> _editTeamNames() async {
    final initial = [for (var i = 0; i < _preset.teamCount; i++) _teamName(i)];
    final result = await showAppSheet<List<String>>(
      context,
      isScrollControlled: true,
      builder: (_) => _TeamNamesSheet(preset: _preset, initial: initial),
    );
    if (result == null || !mounted) return;
    setState(() => _teamNames[_preset.id] = List.unmodifiable(result));
    unawaited(_saveTeamNames());
  }

  Future<void> _editPattern() async {
    final result = await showAppSheet<List<ShiftKind>>(
      context,
      isScrollControlled: true,
      builder: (_) => _ShiftPatternSheet(preset: _preset, initial: _preset.pattern, times: _shiftTimes),
    );
    if (result == null || !mounted) return;
    setState(() {
      final pattern = List<ShiftKind>.unmodifiable(result);
      _patterns[_preset.id] = pattern;
      _preset = ShiftPreset(
        id: _preset.id,
        name: _preset.name,
        subtitle: _patternText(pattern),
        pattern: pattern,
        teamCount: _preset.teamCount,
      );
      _overrides = {};
      _selected = null;
    });
    unawaited(_savePatterns());
    unawaited(_saveOverrides());
  }

  void _applyTeam(int team) {
    if (team == _team) return;
    setState(() => _team = team);
    unawaited(_saveSettings());
  }

  Future<void> _pickStartDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _start,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _start = _dayOnly(picked);
      _month = DateTime(picked.year, picked.month);
      _selected = null;
      _overrides = {};
    });
    unawaited(_saveSettings());
    unawaited(_saveOverrides());
  }

  Future<void> _editDay(DateTime date) async {
    final key = _dateKey(date);
    final current = _shiftOf(date);
    final result = await showAppSheet<String>(
      context,
      builder: (_) => _ShiftDaySheet(
        date: date,
        current: current,
        hasOverride: _overrides.containsKey(key),
        times: _shiftTimes,
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _selected = date;
      if (result == 'clear') {
        _overrides.remove(key);
      } else {
        final kind = ShiftKind.values.asNameMap()[result];
        if (kind != null) _overrides[key] = kind;
      }
    });
    unawaited(_saveOverrides());
  }

  BoxDecoration _cardDecoration(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return BoxDecoration(
      color: colors.onSurface.withValues(alpha: 0.045),
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.55)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return AppPage.list(
        title: '倒班日历',
        children: const [Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator())),
        ],
      );
    }
    return AppPage.list(
      title: '倒班日历',
      subtitle: const Text('倒班排班 · 数据只保存在本机'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _summaryCard(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _calendarCard(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _statsCard(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _settingsCard(context),
        ),
        const SizedBox(height: 20),
      ],
    );
  }

  Widget _summaryCard(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final todayShift = _shiftOf(_today);
    final tomorrowShift = _shiftOf(_today.add(const Duration(days: 1)));
    final restIn = _daysToRest();
    final restText = restIn == 0 ? '今天休息，好好放松一下' : restIn == 1 ? '明天休息' : '距离下次休息还有 $restIn 天';
    return Container(
      key: const ValueKey('shift-summary-card'),
      padding: const EdgeInsets.all(16),
      decoration: _cardDecoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: todayShift.color.withValues(alpha: 0.16),
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Text(
                  todayShift.short,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    color: todayShift.color,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '今日班次 · ${_fmtDate(_today)}',
                      style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Text(
                          todayShift.label,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: todayShift.color,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '${_teamName(_team)} · 第 ${_cycleDay(_today)}/${_preset.pattern.length} 天',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      restText,
                      style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '本班时间：${_shiftTimeText(todayShift, _shiftTimes)}',
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: _MiniInfo(
                  label: '明日班次',
                  value: '${tomorrowShift.short} · ${tomorrowShift.label}',
                  color: tomorrowShift.color,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _MiniInfo(label: '当前方案', value: _preset.name, color: colors.onSurface),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _MiniInfo(label: '周期开始', value: _fmtDate(_start), color: colors.onSurface),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _calendarCard(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final first = DateTime(_month.year, _month.month, 1);
    final leading = first.weekday - 1;
    final daysInMonth = DateTime(_month.year, _month.month + 1, 0).day;
    final cells = ((leading + daysInMonth + 6) ~/ 7) * 7;
    return Container(
      key: const ValueKey('shift-calendar-card'),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 14),
      decoration: _cardDecoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconButton(
                tooltip: '上个月',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 36, height: 36),
                onPressed: () => _changeMonth(-1),
                icon: Icon(AppIcons.back, size: 18, color: colors.onSurfaceVariant),
              ),
              Expanded(
                child: Center(
                  child: Text(
                    '${_month.year}年${_month.month}月',
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              TextButton(
                onPressed: _goToday,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 36),
                ),
                child: const Text('今天'),
              ),
              IconButton(
                tooltip: '下个月',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 36, height: 36),
                onPressed: () => _changeMonth(1),
                icon: Icon(AppIcons.forward, size: 18, color: colors.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              for (final weekday in const ['一', '二', '三', '四', '五', '六', '日'])
                Expanded(
                  child: Center(
                    child: Text(
                      weekday,
                      style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: cells,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 7,
              mainAxisSpacing: 4,
              crossAxisSpacing: 4,
              childAspectRatio: 0.8,
            ),
            itemBuilder: (context, index) {
              final day = index - leading + 1;
              if (day < 1 || day > daysInMonth) return const SizedBox.shrink();
              final date = DateTime(_month.year, _month.month, day);
              final shift = _shiftOf(date);
              final isToday = DateUtils.isSameDay(date, _today);
              final isSelected = _selected != null && DateUtils.isSameDay(date, _selected);
              final isWeekend = date.weekday >= 6;
              return InkWell(
                key: ValueKey('shift-day-${_dateKey(date)}'),
                borderRadius: BorderRadius.circular(10),
                onTap: () => unawaited(_editDay(date)),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
                  decoration: BoxDecoration(
                    color: shift == ShiftKind.rest
                        ? colors.onSurface.withValues(alpha: 0.035)
                        : shift.color.withValues(alpha: 0.13),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: isSelected
                          ? colors.primary
                          : isToday
                          ? shift.color
                          : colors.outlineVariant.withValues(alpha: 0.45),
                      width: isSelected || isToday ? 1.5 : 0.7,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '$day',
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight: isToday ? FontWeight.w700 : FontWeight.w500,
                          color: isToday
                              ? colors.primary
                              : isWeekend
                              ? dsh.textTertiary
                              : colors.onSurfaceVariant,
                        ),
                      ),
                      const Spacer(),
                      Center(
                        child: Text(
                          shift.short,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: shift == ShiftKind.rest ? dsh.textTertiary : shift.color,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            alignment: WrapAlignment.center,
            children: [
              for (final kind in ShiftKind.values)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(color: kind.color, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      kind.label,
                      style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statsCard(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final stats = _monthStats();
    return Container(
      key: const ValueKey('shift-stats-card'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: _cardDecoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('本月统计', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _StatTile(label: '上班', value: '${stats.work}', unit: '天')),
              Expanded(child: _StatTile(label: '休息', value: '${stats.rest}', unit: '天')),
              Expanded(child: _StatTile(label: '夜班', value: '${stats.night}', unit: '天')),
              Expanded(child: _StatTile(label: '预计工时', value: '${stats.hours}', unit: 'h')),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '点击日历中的日期可临时调班、标记休息或恢复按周期计算。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
          ),
        ],
      ),
    );
  }

  Widget _settingsCard(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return Container(
      key: const ValueKey('shift-settings-card'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: _cardDecoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('排班设置', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
          const SizedBox(height: 10),
          Text('轮班方案', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final preset in _presets)
                ChoiceChip(
                  label: Text(preset.name),
                  selected: preset.id == _preset.id,
                  showCheckmark: false,
                  onSelected: (_) => _applyPreset(preset),
                  selectedColor: colors.primary.withValues(alpha: 0.14),
                  side: BorderSide(
                    color: preset.id == _preset.id ? colors.primary : colors.outlineVariant.withValues(alpha: 0.7),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Text('班次顺序', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
              const Spacer(),
              TextButton.icon(
                key: const ValueKey('shift-edit-pattern'),
                onPressed: () => unawaited(_editPattern()),
                icon: const Icon(AppIcons.edit, size: 16),
                label: const Text('编辑顺序'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 32),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (index, kind) in _preset.pattern.indexed)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: kind.color.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: kind.color.withValues(alpha: 0.25)),
                  ),
                  child: Text(
                    '${index + 1}${kind.short}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: kind == ShiftKind.rest ? dsh.textTertiary : kind.color,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '共 ${_preset.pattern.length} 天一个循环 · 点击「编辑顺序」可修改每一天班次',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
          const SizedBox(height: 14),
          Text('班次时间', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
          const SizedBox(height: 6),
          for (final kind in const [ShiftKind.morning, ShiftKind.middle, ShiftKind.night]) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(color: kind.color, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 40,
                    child: Text(
                      kind.label,
                      style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurface),
                    ),
                  ),
                  const Spacer(),
                  _TimeChip(
                    key: ValueKey('shift-time-${kind.name}-start'),
                    text: _startText(kind),
                    onTap: () => unawaited(_pickShiftTime(kind, start: true)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      '至',
                      style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ),
                  _TimeChip(
                    key: ValueKey('shift-time-${kind.name}-end'),
                    text: _endText(kind),
                    onTap: () => unawaited(_pickShiftTime(kind, start: false)),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            '结束时间不晚于开始时间时按次日下班计算，可用于计算上班前提醒时间。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
          ),
          if (_preset.teamCount > 1) ...[
            const SizedBox(height: 14),
            Row(
              children: [
                Text('班组', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
                const Spacer(),
                TextButton.icon(
                  key: const ValueKey('shift-edit-team-names'),
                  onPressed: () => unawaited(_editTeamNames()),
                  icon: const Icon(AppIcons.edit, size: 16),
                  label: const Text('改名'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < _preset.teamCount; i++)
                  ChoiceChip(
                    label: Text(_teamName(i)),
                    selected: i == _team,
                    showCheckmark: false,
                    onSelected: (_) => _applyTeam(i),
                    selectedColor: colors.primary.withValues(alpha: 0.14),
                    side: BorderSide(
                      color: i == _team ? colors.primary : colors.outlineVariant.withValues(alpha: 0.7),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          Row(
            children: [
              Text('班组成员', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
              const Spacer(),
              Text(
                '当前：${_teamName(_team)}',
                style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final name in _membersOf(_team))
                InputChip(
                  key: ValueKey('shift-member-$name'),
                  label: Text(name),
                  onDeleted: () => _removeMember(name),
                  deleteIcon: const Icon(AppIcons.close, size: 14),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ActionChip(
                key: const ValueKey('shift-add-member'),
                avatar: const Icon(AppIcons.add, size: 16),
                label: const Text('添加成员'),
                onPressed: () => unawaited(_addMember()),
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ],
          ),
          const SizedBox(height: 12),
          InkWell(
            key: const ValueKey('shift-start-date'),
            borderRadius: BorderRadius.circular(12),
            onTap: () => unawaited(_pickStartDate()),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  Icon(AppIcons.calendar, size: 18, color: colors.onSurfaceVariant),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '周期开始日期',
                          style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurface),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '（选择${_teamName(0)}第一个白班）',
                          style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    _fmtDate(_start),
                    style: theme.textTheme.bodyMedium?.copyWith(color: colors.primary),
                  ),
                  const SizedBox(width: 4),
                  Icon(AppIcons.disclosure, size: 16, color: dsh.textTertiary),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TimeChip extends StatelessWidget {
  const _TimeChip({super.key, required this.text, required this.onTap});

  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: colors.onSurface.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.65)),
        ),
        child: Text(
          text,
          style: theme.textTheme.labelLarge?.copyWith(
            color: colors.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _MiniInfo extends StatelessWidget {
  const _MiniInfo({required this.label, required this.value, required this.color});

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.onSurface.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary)),
          const SizedBox(height: 3),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: color, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({required this.label, required this.value, required this.unit});

  final String label;
  final String value;
  final String unit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary)),
        const SizedBox(height: 3),
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              value,
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(width: 2),
            Text(unit, style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary)),
          ],
        ),
      ],
    );
  }
}



class _ShiftDaySheet extends StatelessWidget {
  const _ShiftDaySheet({
    required this.date,
    required this.current,
    required this.hasOverride,
    required this.times,
  });

  final DateTime date;
  final ShiftKind current;
  final bool hasOverride;
  final Map<ShiftKind, ShiftTime> times;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: colors.onSurface.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              '${date.year}年${date.month}月${date.day}日 · 调整班次',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            for (final kind in ShiftKind.values)
              ListTile(
                key: ValueKey('shift-option-${kind.name}'),
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                leading: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: kind.color.withValues(alpha: 0.16),
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    kind.short,
                    style: theme.textTheme.labelLarge?.copyWith(color: kind.color, fontWeight: FontWeight.w700),
                  ),
                ),
                title: Text(kind.label),
                subtitle: Text(
                  _shiftTimeText(kind, times),
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                ),
                trailing: kind == current
                    ? Icon(AppIcons.selected, size: 20, color: colors.primary)
                    : null,
                onTap: () => Navigator.of(context).pop(kind.name),
              ),
            if (hasOverride) ...[
              const SizedBox(height: 4),
              TextButton(
                onPressed: () => Navigator.of(context).pop('clear'),
                child: const Text('恢复按周期计算'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ShiftPatternSheet extends StatefulWidget {
  const _ShiftPatternSheet({required this.preset, required this.initial, required this.times});

  final ShiftPreset preset;
  final List<ShiftKind> initial;
  final Map<ShiftKind, ShiftTime> times;

  @override
  State<_ShiftPatternSheet> createState() => _ShiftPatternSheetState();
}

class _ShiftPatternSheetState extends State<_ShiftPatternSheet> {
  late List<ShiftKind> _pattern = [...widget.initial];

  void _reset() => setState(() => _pattern = [...widget.preset.pattern]);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.78,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 10, 8),
            child: Row(
              children: [
                Expanded(child: Text('编辑班次顺序', style: theme.textTheme.titleLarge)),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(AppIcons.close, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
            child: Text(
              '${widget.preset.name} · 共 ${_pattern.length} 天，点击每一天可改成白班 / 中班 / 夜班 / 休息',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              itemCount: _pattern.length,
              itemBuilder: (context, index) {
                final kind = _pattern[index];
                return Padding(
                  key: ValueKey('shift-pattern-row-$index'),
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 58,
                        child: Text(
                          '第 ${index + 1} 天',
                          style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                        ),
                      ),
                      Expanded(
                        child: PopupMenuButton<ShiftKind>(
                          key: ValueKey('shift-pattern-option-$index'),
                          initialValue: kind,
                          onSelected: (value) => setState(() => _pattern[index] = value),
                          itemBuilder: (context) => [
                            for (final option in ShiftKind.values)
                              PopupMenuItem<ShiftKind>(
                                value: option,
                                child: Row(
                                  children: [
                                    Container(
                                      width: 10,
                                      height: 10,
                                      decoration: BoxDecoration(color: option.color, shape: BoxShape.circle),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(option.label),
                                    const SizedBox(width: 8),
                                    Text(
                                      _shiftTimeText(option, widget.times),
                                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: kind.color.withValues(alpha: 0.13),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: kind.color.withValues(alpha: 0.35)),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 26,
                                  height: 26,
                                  decoration: BoxDecoration(
                                    color: kind.color.withValues(alpha: 0.2),
                                    shape: BoxShape.circle,
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    kind.short,
                                    style: theme.textTheme.labelMedium?.copyWith(
                                      color: kind.color,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    kind.label,
                                    style: theme.textTheme.bodyLarge?.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: kind == ShiftKind.rest ? dsh.textTertiary : colors.onSurface,
                                    ),
                                  ),
                                ),
                                Text(
                                  _shiftTimeText(kind, widget.times),
                                  style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                                ),
                                const SizedBox(width: 6),
                                Icon(AppIcons.expand, size: 16, color: dsh.textTertiary),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  TextButton(
                    key: const ValueKey('shift-pattern-reset'),
                    onPressed: _reset,
                    child: const Text('恢复默认顺序'),
                  ),
                  const Spacer(),
                  FilledButton(
                    key: const ValueKey('shift-pattern-save'),
                    onPressed: () => Navigator.of(context).pop(List<ShiftKind>.of(_pattern)),
                    child: const Text('保存顺序'),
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

class _TeamNamesSheet extends StatefulWidget {
  const _TeamNamesSheet({required this.preset, required this.initial});

  final ShiftPreset preset;
  final List<String> initial;

  @override
  State<_TeamNamesSheet> createState() => _TeamNamesSheetState();
}

class _TeamNamesSheetState extends State<_TeamNamesSheet> {
  late final List<TextEditingController> _controllers = [
    for (var i = 0; i < widget.preset.teamCount; i++)
      TextEditingController(text: i < widget.initial.length ? widget.initial[i] : _teamLabel(i)),
  ];

  @override
  void dispose() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _reset() {
    for (var i = 0; i < _controllers.length; i++) {
      _controllers[i].text = _teamLabel(i);
    }
  }

  List<String> _names() => [
    for (var i = 0; i < _controllers.length; i++)
      _controllers[i].text.trim().isEmpty ? _teamLabel(i) : _controllers[i].text.trim(),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 10, 8),
            child: Row(
              children: [
                Expanded(child: Text('班组改名', style: theme.textTheme.titleLarge)),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(AppIcons.close, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
            child: Text(
              '${widget.preset.name} · 留空恢复默认名称，可改成甲班、乙班等',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              itemCount: _controllers.length,
              itemBuilder: (context, index) => Padding(
                key: ValueKey('team-name-row-$index'),
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    SizedBox(
                      width: 58,
                      child: Text(
                        _teamLabel(index),
                        style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                      ),
                    ),
                    Expanded(
                      child: TextField(
                        key: ValueKey('team-name-$index'),
                        controller: _controllers[index],
                        maxLength: 12,
                        textInputAction: TextInputAction.done,
                        decoration: InputDecoration(
                          hintText: _teamLabel(index),
                          counterText: '',
                          isDense: true,
                          filled: true,
                          fillColor: colors.onSurface.withValues(alpha: 0.05),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  TextButton(
                    key: const ValueKey('team-name-reset'),
                    onPressed: _reset,
                    child: const Text('恢复默认名称'),
                  ),
                  const Spacer(),
                  FilledButton(
                    key: const ValueKey('team-name-save'),
                    onPressed: () => Navigator.of(context).pop(_names()),
                    child: const Text('保存名称'),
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

/// Reads the local shift calendar into a compact model-only note so chat can
/// answer questions such as 「明天什么班」 without exposing the note to the user.
Future<String> shiftCalendarModelContext({DateTime? now}) async {
  final today = _dayOnly(now ?? DateTime.now());
  final prefs = await SharedPreferences.getInstance();
  final shiftTimes = _shiftTimesFromPrefs(prefs);
  final basePreset = _presets.where((item) => item.id == prefs.getString(_presetKey)).firstOrNull ?? _presets.first;
  var pattern = basePreset.pattern;
  try {
    final rawPatterns = prefs.getString(_patternsKey);
    if (rawPatterns != null && rawPatterns.isNotEmpty) {
      final decoded = jsonDecode(rawPatterns);
      if (decoded is Map) {
        final value = decoded[basePreset.id];
        if (value is List) {
          final kinds = ShiftKind.values.asNameMap();
          final parsed = [for (final item in value) if (item is String) ?kinds[item]];
          if (parsed.isNotEmpty) pattern = List.unmodifiable(parsed);
        }
      }
    }
  } catch (_) {}
  final preset = ShiftPreset(
    id: basePreset.id,
    name: basePreset.name,
    subtitle: _patternText(pattern),
    pattern: pattern,
    teamCount: basePreset.teamCount,
  );
  final team = (prefs.getInt(_teamKey) ?? 0).clamp(0, preset.teamCount - 1);
  final teamNames = <String, List<String>>{};
  try {
    final rawNames = prefs.getString(_teamNamesKey);
    if (rawNames != null && rawNames.isNotEmpty) {
      final decoded = jsonDecode(rawNames);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final value = entry.value;
          if (entry.key is! String || value is! List) continue;
          final names = [
            for (final item in value)
              if (item is String && item.trim().isNotEmpty) item.trim(),
          ];
          if (names.isNotEmpty) teamNames[entry.key as String] = List.unmodifiable(names);
        }
      }
    }
  } catch (_) {}
  String teamName(int teamIndex) => teamNames[preset.id]?[teamIndex] ?? _teamLabel(teamIndex);
  final teamMembers = <String, List<String>>{};
  try {
    final rawMembers = prefs.getString(_teamMembersKey);
    if (rawMembers != null && rawMembers.isNotEmpty) {
      final decoded = jsonDecode(rawMembers);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final value = entry.value;
          if (entry.key is! String || value is! List) continue;
          final names = [
            for (final item in value)
              if (item is String && item.trim().isNotEmpty) item.trim(),
          ];
          if (names.isNotEmpty) teamMembers[entry.key as String] = List.unmodifiable(names);
        }
      }
    }
  } catch (_) {}
  List<String> membersOf(int teamIndex) => teamMembers[_memberKey(preset.id, teamIndex)] ?? const [];
  String memberText(int teamIndex) {
    final names = membersOf(teamIndex);
    return names.isEmpty ? '成员未填写' : '成员：${names.join('、')}';
  }

  final startValue = DateTime.tryParse(prefs.getString(_startKey) ?? '');
  final start = startValue == null ? DateTime(today.year, today.month, 1) : _dayOnly(startValue);
  final overrides = <String, ShiftKind>{};
  try {
    final raw = prefs.getString(_overrideKey);
    if (raw != null && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final kinds = ShiftKind.values.asNameMap();
        for (final entry in decoded.entries) {
          final kind = kinds[entry.value];
          if (entry.key is String && kind != null) overrides[entry.key as String] = kind;
        }
      }
    }
  } catch (_) {}
  ShiftKind baseShiftOf(DateTime date, int teamIndex) => preset.shiftAt(date, start, teamIndex);
  ShiftKind shiftOf(DateTime date) => overrides[_dateKey(date)] ?? baseShiftOf(date, team);
  ShiftKind teamShiftOf(DateTime date, int teamIndex) => teamIndex == team ? shiftOf(date) : baseShiftOf(date, teamIndex);
  final tomorrow = today.add(const Duration(days: 1));
  var restDays = 0;
  for (var i = 0; i < preset.pattern.length * 2; i++) {
    if (shiftOf(today.add(Duration(days: i))) == ShiftKind.rest) {
      restDays = i;
      break;
    }
  }
  final lastDay = DateTime(today.year, today.month + 1, 0).day;
  var work = 0;
  var rest = 0;
  var night = 0;
  for (var day = 1; day <= lastDay; day++) {
    final shift = shiftOf(DateTime(today.year, today.month, day));
    if (shift == ShiftKind.rest) {
      rest++;
    } else {
      work++;
      if (shift == ShiftKind.night) night++;
    }
  }
  final out = StringBuffer()
    ..writeln('【本地倒班日历数据（由空分助手读取，仅用于回答用户问题，用户看不到本说明）】')
    ..writeln('当前方案：${preset.name}')
    ..writeln('当前选择班组：${teamName(team)}（${memberText(team)}）')
    ..writeln('周期开始日期：${_fmtDate(start)}（该日期为${teamName(0)}第一个白班）')
    ..writeln('周期顺序：${_patternText(preset.pattern)}（共 ${preset.pattern.length} 天）')
    ..writeln(
      '班次时间：${[for (final kind in const [ShiftKind.morning, ShiftKind.middle, ShiftKind.night]) '${kind.label} ${_shiftTimeText(kind, shiftTimes)}'].join('；')}',
    );
  String shiftWithTime(ShiftKind shift) => '${shift.label}（${_shiftTimeText(shift, shiftTimes)}）';
  out.writeln(
    '当前班组今天：${_fmtDate(today)} ${_weekdayLabel(today)}，${shiftWithTime(shiftOf(today))}；'
    '明天：${_fmtDate(tomorrow)} ${_weekdayLabel(tomorrow)}，${shiftWithTime(shiftOf(tomorrow))}',
  );
  out.writeln(restDays == 0 ? '当前班组今天休息。' : '当前班组距离下次休息还有 $restDays 天。');
  out.writeln('当前班组本月统计：上班 $work 天，休息 $rest 天，夜班 $night 天，预计工时 ${work * 8} 小时。');
  if (preset.teamCount > 1) {
    out.writeln('所有班组今日/明日：');
    for (var i = 0; i < preset.teamCount; i++) {
      out.writeln(
        '${teamName(i)}（${memberText(i)}）：今天 ${shiftWithTime(teamShiftOf(today, i))}，明天 ${shiftWithTime(teamShiftOf(tomorrow, i))}',
      );
    }
    out.writeln('其他班组未来 30 天排班（不含当前班组的单日手动调整；格式 月-日 星期 班次简称）：');
    for (var i = 0; i < preset.teamCount; i++) {
      if (i == team) continue;
      final parts = <String>[];
      for (var offset = 0; offset <= 30; offset++) {
        final date = today.add(Duration(days: offset));
        parts.add('${_two(date.month)}-${_two(date.day)} ${_weekdayLabel(date)} ${teamShiftOf(date, i).short}');
      }
      out.writeln('${teamName(i)}（${memberText(i)}）：${parts.join('；')}');
    }
  }
  out.writeln('当前班组近期排班（含用户单日调整，格式 日期 星期：班次）：');
  for (var offset = -7; offset <= 60; offset++) {
    final date = today.add(Duration(days: offset));
    final marker = offset == 0 ? '（今天）' : offset == 1 ? '（明天）' : '';
    out.writeln('${_fmtDate(date)} ${_weekdayLabel(date)}$marker：${shiftOf(date).label}');
  }
  out.writeln('请依据以上本地数据回答用户关于班次的问题，包括其他班组；如果用户问到某个姓名，请先在班组成员名单中找到所属班组，再按该班组排班回答。班次时间已给出；如果用户要求“上班前 X 分钟提醒”，请用对应班次开始时间减去 X 分钟计算提醒时间，并说明是否跨天。单日手动调整只对当前选择班组生效。若询问日期超出范围，请说明只能查看该范围或按周期顺序推算，不要编造。');
  return out.toString();
}
