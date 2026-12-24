// 答题: a local question-bank reader for 空分助手.
// First version: import textual single-choice / true-false questions from .xlsx,
// keep them on this device, and answer by matching the typed or pasted stem.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:xml/xml.dart';

import '../../state/answer_ai_bridge.dart';
import '../../state/answer_bank_bridge.dart';
import '../../state/settings_state.dart';
import '../common/app_sheet.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

enum AnswerKind { single, judge }

enum AnswerMode { photo, screen }

extension AnswerKindCopy on AnswerKind {
  String get label => this == AnswerKind.judge ? '判断题' : '单选题';
}

class AnswerQuestion {
  const AnswerQuestion({
    required this.id,
    required this.kind,
    required this.stem,
    required this.options,
    required this.answer,
    this.analysis = '',
  });

  final String id;
  final AnswerKind kind;
  final String stem;
  final Map<String, String> options;
  final String answer;
  final String analysis;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'stem': stem,
    'options': options,
    'answer': answer,
    'analysis': analysis,
  };

  static AnswerQuestion? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final stem = raw['stem'];
    final answer = raw['answer'];
    if (id is! String || stem is! String || stem.trim().isEmpty || answer is! String) return null;
    final kind = raw['kind'] == AnswerKind.judge.name ? AnswerKind.judge : AnswerKind.single;
    final opts = <String, String>{};
    if (raw['options'] is Map) {
      for (final entry in (raw['options'] as Map).entries) {
        if (entry.key is String && entry.value is String) {
          opts[entry.key as String] = entry.value as String;
        }
      }
    }
    final analysis = raw['analysis'];
    return AnswerQuestion(
      id: id,
      kind: kind,
      stem: stem.trim(),
      options: Map.unmodifiable(opts),
      answer: answer.trim(),
      analysis: analysis is String ? analysis.trim() : '',
    );
  }
}

class BankGroup {
  const BankGroup({required this.name, required this.questions});

  final String name;
  final List<AnswerQuestion> questions;

  Map<String, Object?> toJson() => {
    'name': name,
    'questions': [for (final q in questions) q.toJson()],
  };

  static BankGroup? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    if (name is! String || name.isEmpty) return null;
    final qs = raw['questions'];
    if (qs is! List) return null;
    final items = [for (final item in qs) AnswerQuestion.fromJson(item)].whereType<AnswerQuestion>().toList();
    return BankGroup(name: name, questions: List.unmodifiable(items));
  }
}

class _ImportResult {
  const _ImportResult({required this.questions, required this.skipped});

  final List<AnswerQuestion> questions;
  final int skipped;
}

int _columnIndex(String letters) {
  var value = 0;
  for (final code in letters.toUpperCase().codeUnits) {
    if (code < 65 || code > 90) continue;
    value = value * 26 + (code - 64);
  }
  return value - 1;
}

List<String> _parseSharedStrings(Archive archive) {
  final file = archive.files.where((f) => f.isFile && f.name == 'xl/sharedStrings.xml').firstOrNull;
  if (file == null) return const [];
  final bytes = file.readBytes();
  if (bytes == null || bytes.isEmpty) return const [];
  final doc = XmlDocument.parse(utf8.decode(bytes));
  return [
    for (final si in doc.findAllElements('si'))
      si.findAllElements('t').map((node) => node.innerText).join(),
  ];
}

String? _normalizeJudge(String raw) {
  final text = raw.replaceAll(RegExp(r'[\s。.,，!！]'), '').toLowerCase();
  if (const {'对', '正确', '是', '√', '✓', 't', 'true', 'y', 'yes', '判断正确'}.contains(text)) return '对';
  if (const {'错', '错误', '否', '×', '✗', 'x', 'f', 'false', 'n', 'no', '判断错误'}.contains(text)) return '错';
  return null;
}

String? _normalizeSingleAnswer(String raw, Map<String, String> options) {
  final cleaned = raw.trim().replaceAll(RegExp(r'[\s\.．、,，;；()（）]'), '');
  final upper = cleaned.toUpperCase();
  if (RegExp(r'^[A-H]$').hasMatch(upper) && options.containsKey(upper)) return upper;
  for (final entry in options.entries) {
    if (entry.value.trim() == raw.trim()) return entry.key;
  }
  final letters = RegExp(r'[A-H]').allMatches(upper).map((match) => match.group(0)!).toList();
  if (letters.length == 1 && options.containsKey(letters.first)) return letters.first;
  return null;
}

_ImportResult _parseAnswerWorkbook(Uint8List bytes) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    throw const FormatException('文件不是有效的 .xlsx Excel 工作簿');
  }
  final sharedStrings = _parseSharedStrings(archive);
  final sheets = archive.files
      .where((file) => file.isFile && RegExp(r'^xl/worksheets/sheet\d+\.xml$').hasMatch(file.name))
      .toList()
    ..sort((a, b) => a.name.compareTo(b.name));
  if (sheets.isEmpty) throw const FormatException('Excel 中没有找到工作表');
  final sheetBytes = sheets.first.readBytes();
  if (sheetBytes == null || sheetBytes.isEmpty) throw const FormatException('工作表内容为空');
  final XmlDocument document;
  try {
    document = XmlDocument.parse(utf8.decode(sheetBytes));
  } catch (_) {
    throw const FormatException('无法解析 Excel 工作表');
  }
  final rows = <Map<int, String>>[];
  for (final row in document.findAllElements('row')) {
    final cells = <int, String>{};
    for (final cell in row.findElements('c')) {
      final reference = cell.getAttribute('r') ?? '';
      final letters = reference.replaceAll(RegExp(r'[^A-Za-z]'), '');
      final column = letters.isEmpty ? cells.length : _columnIndex(letters);
      if (column < 0) continue;
      final type = cell.getAttribute('t');
      var text = '';
      if (type == 's') {
        final raw = cell.findAllElements('v').firstOrNull?.innerText ?? '';
        final index = int.tryParse(raw.trim());
        if (index != null && index >= 0 && index < sharedStrings.length) text = sharedStrings[index];
      } else if (type == 'inlineStr') {
        text = cell.findAllElements('t').map((node) => node.innerText).join();
      } else {
        text = cell.findAllElements('v').firstOrNull?.innerText ?? cell.innerText;
      }
      text = text.trim();
      if (text.isNotEmpty) cells[column] = text;
    }
    if (cells.isNotEmpty) rows.add(cells);
  }
  if (rows.isEmpty) throw const FormatException('工作表是空的');

  String normalizeHeader(String value) => value.replaceAll(RegExp(r'\s+'), '').toLowerCase();

  bool hasHeader(Map<int, String> row, String keyword) =>
      row.values.any((value) => normalizeHeader(value).contains(keyword));

  final headerIndex = rows.indexWhere((row) => hasHeader(row, '题干') || hasHeader(row, '题目'));
  if (headerIndex < 0) {
    throw const FormatException('第一行需要包含「题型、题干、选项A~D、答案」表头');
  }
  final headerRow = rows[headerIndex];
  final headers = <int, String>{
    for (final entry in headerRow.entries) entry.key: normalizeHeader(entry.value),
  };

  int? findHeader(Iterable<String> names) {
    for (final entry in headers.entries) {
      if (names.contains(entry.value)) return entry.key;
    }
    return null;
  }

  final stemColumn = findHeader(const ['题干', '题目', '问题', '题目内容', 'stem']);
  final answerColumn = findHeader(const ['答案', '正确答案', '标准答案', 'answer']);
  final typeColumn = findHeader(const ['题型', '类型', 'type']);
  final analysisColumn = findHeader(const ['解析', '答案解析', '分析', 'analysis']);
  if (stemColumn == null || answerColumn == null) {
    throw const FormatException('Excel 表头缺少「题干」或「答案」列');
  }
  final optionColumns = <String, int>{};
  for (final entry in headers.entries) {
    final normalized = entry.value;
    final match = RegExp(r'^选项([a-h])').firstMatch(normalized) ?? RegExp(r'^([a-h])$').firstMatch(normalized);
    if (match != null) optionColumns[match.group(1)!.toUpperCase()] = entry.key;
  }

  final questions = <AnswerQuestion>[];
  var skipped = 0;
  var sequence = 0;
  final stamp = DateTime.now().microsecondsSinceEpoch;
  for (final row in rows.skip(headerIndex + 1)) {
    final stem = (row[stemColumn] ?? '').trim();
    final answerRaw = (row[answerColumn] ?? '').trim();
    if (stem.isEmpty && answerRaw.isEmpty) continue;
    if (stem.isEmpty || answerRaw.isEmpty) {
      skipped++;
      continue;
    }
    final options = <String, String>{};
    for (final entry in optionColumns.entries) {
      final text = (row[entry.value] ?? '').trim();
      if (text.isNotEmpty) options[entry.key] = text;
    }
    final typeText = typeColumn == null ? '' : (row[typeColumn] ?? '').replaceAll(RegExp(r'\s+'), '');
    final isJudge = typeText.contains('判断') || (typeText.isEmpty && options.isEmpty);
    final analysis = analysisColumn == null ? '' : (row[analysisColumn] ?? '').trim();
    if (isJudge) {
      final answer = _normalizeJudge(answerRaw);
      if (answer == null) {
        skipped++;
        continue;
      }
      questions.add(
        AnswerQuestion(
          id: 'xlsx-$stamp-${sequence++}',
          kind: AnswerKind.judge,
          stem: stem,
          options: const {},
          answer: answer,
          analysis: analysis,
        ),
      );
    } else {
      if (options.isEmpty) {
        skipped++;
        continue;
      }
      final answer = _normalizeSingleAnswer(answerRaw, options);
      if (answer == null) {
        skipped++;
        continue;
      }
      questions.add(
        AnswerQuestion(
          id: 'xlsx-$stamp-${sequence++}',
          kind: AnswerKind.single,
          stem: stem,
          options: Map.unmodifiable(options),
          answer: answer,
          analysis: analysis,
        ),
      );
    }
  }
  return _ImportResult(questions: questions, skipped: skipped);
}

/// Parses an attached .xlsx workbook and merges it into the phone-local bank.
Future<int> importAnswerWorkbookToBank(Uint8List bytes) async {
  final result = _parseAnswerWorkbook(bytes);
  final raw = [for (final question in result.questions) question.toJson()];
  return mergeAnswerQuestionsIntoBank(raw);
}

String _normalizeStem(String text) {
  final out = StringBuffer();
  for (final code in text.runes) {
    var rune = code;
    if (rune >= 0xFF01 && rune <= 0xFF5E) rune -= 0xFEE0;
    final isDigit = rune >= 0x30 && rune <= 0x39;
    final isLower = rune >= 0x61 && rune <= 0x7A;
    final isUpper = rune >= 0x41 && rune <= 0x5A;
    final isCjk = rune >= 0x4E00 && rune <= 0x9FFF;
    if (isDigit || isLower || isCjk) {
      out.writeCharCode(rune);
    } else if (isUpper) {
      out.writeCharCode(rune + 32);
    }
  }
  return out.toString();
}

Set<String> _bigrams(String value) {
  if (value.length < 2) return {value};
  return {
    for (var i = 0; i < value.length - 1; i++) value.substring(i, i + 2),
  };
}

double _similarity(String a, String b) {
  if (a.isEmpty || b.isEmpty) return 0;
  if (a == b) return 1;
  final left = _bigrams(a);
  final right = _bigrams(b);
  if (left.isEmpty || right.isEmpty) return 0;
  final overlap = left.intersection(right).length;
  final union = left.union(right).length;
  return union == 0 ? 0 : overlap / union;
}

const _answerChannel = MethodChannel('dsh/app');

Future<File> _answerBankFile() async {
  final dir = await getApplicationDocumentsDirectory();
  return File('${dir.path}/answer_bank.json');
}

Future<File> _answerBanksFile() async {
  final dir = await getApplicationDocumentsDirectory();
  return File('${dir.path}/answer_banks.json');
}

Future<List<BankGroup>> _loadAllBanks() async {
  final file = await _answerBanksFile();
  if (await file.exists()) {
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is List) {
        final groups = [for (final raw in decoded) BankGroup.fromJson(raw)].whereType<BankGroup>().toList();
        if (groups.isNotEmpty) return groups;
      }
    } catch (_) {}
  }
  // Migrate old flat format
  final oldFile = await _answerBankFile();
  if (await oldFile.exists()) {
    try {
      final decoded = jsonDecode(await oldFile.readAsString());
      if (decoded is Map && decoded['questions'] is List) {
        final items = [for (final raw in decoded['questions'] as List) AnswerQuestion.fromJson(raw)].whereType<AnswerQuestion>().toList();
        if (items.isNotEmpty) {
          final group = BankGroup(name: '默认题库', questions: List.unmodifiable(items));
          await _saveAllBanks([group]);
          return [group];
        }
      }
    } catch (_) {}
  }
  return const [];
}

Future<void> _saveAllBanks(List<BankGroup> groups) async {
  final file = await _answerBanksFile();
  await file.writeAsString(jsonEncode([for (final g in groups) g.toJson()]));
  // Also write flat format for overlay native code
  final allQuestions = [for (final g in groups) ...g.questions];
  final flatFile = await _answerBankFile();
  await flatFile.writeAsString(jsonEncode({
    'schema': 1,
    'questions': [for (final q in allQuestions) q.toJson()],
  }));
}

Future<void> showAnswerModeSheet(BuildContext context) async {
  final result = await showAppSheet<int>(
    context,
    isScrollControlled: true,
    builder: (sheetContext) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 6, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '答题',
              style: Theme.of(sheetContext).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              '答题优先搜索题库内容，无相关题库则AI识别',
              style: Theme.of(sheetContext).textTheme.bodySmall?.copyWith(
                color: DshColors.of(sheetContext).textTertiary,
              ),
            ),
            const SizedBox(height: 16),
            _AnswerModeTile(
              key: const ValueKey('answer-mode-photo'),
              icon: Icons.photo_camera_outlined,
              title: '拍照答题',
              subtitle: '拍照或从相册选图，本地 OCR 识别后匹配题库',
              onTap: () => Navigator.of(sheetContext).pop(0),
            ),
            const SizedBox(height: 10),
            _AnswerModeTile(
              key: const ValueKey('answer-mode-screen'),
              icon: Icons.screen_share_outlined,
              title: '读屏搜题',
              subtitle: '开启悬浮窗，点击悬浮球截屏读取并匹配题库',
              onTap: () => Navigator.of(sheetContext).pop(1),
            ),
            const SizedBox(height: 10),
            _AnswerModeTile(
              key: const ValueKey('answer-mode-import'),
              icon: AppIcons.download,
              title: '题库导入',
              subtitle: '从 Excel 文件导入单选题 / 判断题',
              onTap: () => Navigator.of(sheetContext).pop(2),
            ),
            const SizedBox(height: 10),
            _AnswerModeTile(
              key: const ValueKey('answer-mode-preview'),
              icon: AppIcons.school,
              title: '题库预览',
              subtitle: '查看已导入的题目列表',
              onTap: () => Navigator.of(sheetContext).pop(3),
            ),
          ],
        ),
      ),
    ),
  );
  if (result == null || !context.mounted) return;
  switch (result) {
    case 0:
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => AnswerPage(mode: AnswerMode.photo)));
      break;
    case 1:
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => AnswerPage(mode: AnswerMode.screen)));
      break;
    case 2:
      await _answerImportExcel(context);
      break;
    case 3:
      await _answerShowBankPreview(context);
      break;
  }
}

Future<void> _answerImportExcel(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('题库导入格式说明'),
      scrollable: true,
      content: const Text(
        '1. 仅支持 .xlsx（Excel 工作簿），读取第一张工作表。\n'
        '2. 第一行需包含表头：题干、答案；题型、解析、选项A～选项H 为可选列。\n'
        '3. 题型填「单选题」或「判断题」；判断题答案可填 对/错、正确/错误、√/×。\n'
        '4. 单选题答案填选项字母（A～H）；一行一题，题干或答案为空的行会被跳过。\n'
        '5. 导入同名题库时按题干合并去重，已有题目会被新内容覆盖。\n\n'
        '示例表头：题型 | 题干 | 选项A | 选项B | 选项C | 选项D | 答案 | 解析',
        style: TextStyle(height: 1.55),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('确认导入')),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  final picked = await FilePicker.pickFile(
    type: FileType.custom,
    allowedExtensions: const ['xlsx'],
  );
  if (picked == null || !context.mounted) return;
  final path = picked.path;
  if (path == null || path.isEmpty) {
    if (context.mounted) _answerToast(context, '无法读取所选文件');
    return;
  }
  final bankName = picked.name.replaceAll(RegExp(r'\.xlsx?$'), '');
  try {
    final bytes = await File(path).readAsBytes();
    final result = _parseAnswerWorkbook(bytes);
    if (result.questions.isEmpty) {
      if (context.mounted) _answerToast(context, '没有导入到有效题目${result.skipped > 0 ? '，跳过 ${result.skipped} 行' : ''}');
      return;
    }
    final groups = await _loadAllBanks();
    final existingIdx = groups.indexWhere((g) => g.name == bankName);
    if (existingIdx >= 0) {
      // Merge into existing bank
      final merged = <String, AnswerQuestion>{
        for (final q in groups[existingIdx].questions) _normalizeStem(q.stem): q,
      };
      for (final q in result.questions) {
        merged[_normalizeStem(q.stem)] = q;
      }
      groups[existingIdx] = BankGroup(name: bankName, questions: List.unmodifiable(merged.values));
    } else {
      groups.add(BankGroup(name: bankName, questions: List.unmodifiable(result.questions)));
    }
    await _saveAllBanks(groups);
    if (!context.mounted) return;
    _answerToast(context, '已导入「$bankName」${result.questions.length} 题${result.skipped > 0 ? '，跳过 ${result.skipped} 行' : ''}');
  } on FormatException catch (error) {
    if (context.mounted) _answerToast(context, '导入失败：${error.message}');
  } catch (_) {
    if (context.mounted) _answerToast(context, '导入失败，请确认文件是有效的 .xlsx 表格');
  }
}

Future<void> _answerShowBankPreview(BuildContext context) async {
  final groups = await _loadAllBanks();
  if (!context.mounted) return;
  if (groups.isEmpty) {
    _answerToast(context, '题库为空，请先导入题目');
    return;
  }
  final theme = Theme.of(context);
  final dsh = DshColors.of(context);
  await showDialog<void>(
    context: context,
    builder: (dialog) => _BankPreviewDialog(groups: groups, theme: theme, dsh: dsh),
  );
}

class _BankPreviewDialog extends StatefulWidget {
  const _BankPreviewDialog({required this.groups, required this.theme, required this.dsh});

  final List<BankGroup> groups;
  final ThemeData theme;
  final DshColors dsh;

  @override
  State<_BankPreviewDialog> createState() => _BankPreviewDialogState();
}

class _BankPreviewDialogState extends State<_BankPreviewDialog> {
  late List<BankGroup> _groups;

  @override
  void initState() {
    super.initState();
    _groups = List.of(widget.groups);
  }

  Future<void> _deleteBank(int index) async {
    final name = _groups[index].name;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('删除题库？'),
        content: Text('将删除「$name」共 ${_groups[index].questions.length} 道题，此操作不可恢复。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _groups.removeAt(index);
    await _saveAllBanks(_groups);
    setState(() {});
    if (mounted) _answerToast(context, '已删除「$name」');
    if (_groups.isEmpty && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final dsh = widget.dsh;
    return AlertDialog(
      title: const Text('题库列表'),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final (index, group) in _groups.indexed)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: CircleAvatar(
                  radius: 18,
                  backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.12),
                  child: Icon(AppIcons.school, size: 18, color: theme.colorScheme.primary),
                ),
                title: Text(group.name, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                subtitle: Text('共 ${group.questions.length} 题', style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
                trailing: IconButton(
                  icon: Icon(Icons.delete_outline, size: 20, color: theme.colorScheme.error),
                  onPressed: () => _deleteBank(index),
                ),
                onTap: () {
                  Navigator.pop(context);
                  _answerShowBankQuestions(context, group);
                },
              ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
    );
  }
}

Future<void> _answerShowBankQuestions(BuildContext context, BankGroup group) async {
  if (!context.mounted) return;
  final theme = Theme.of(context);
  final dsh = DshColors.of(context);
  final shown = group.questions.take(50).toList(growable: false);
  await showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text('${group.name} · 共 ${group.questions.length} 题'),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final (index, question) in shown.indexed)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${index + 1}.', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(question.stem, style: theme.textTheme.bodyMedium?.copyWith(height: 1.4)),
                          if (question.options.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                question.options.entries.map((e) => '${e.key}. ${e.value}').join('  '),
                                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.3),
                              ),
                            ),
                          Text('答案：${question.answer}', style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary, fontWeight: FontWeight.w700)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            if (group.questions.length > shown.length)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('仅显示前 ${shown.length} 题', style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
              ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('关闭'))],
    ),
  );
}

void _answerToast(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
}

class _AnswerModeTile extends StatelessWidget {
  const _AnswerModeTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.onSurface.withValues(alpha: 0.045),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 22, color: colors.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: DshColors.of(context).textTertiary,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(AppIcons.disclosure, size: 16, color: DshColors.of(context).textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

class _PhotoCameraPage extends StatefulWidget {
  const _PhotoCameraPage();

  @override
  State<_PhotoCameraPage> createState() => _PhotoCameraPageState();
}

class _PhotoCameraPageState extends State<_PhotoCameraPage> with WidgetsBindingObserver {
  CameraController? _controller;
  String? _error;
  bool _capturing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initCamera());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final controller = _controller;
    _controller = null;
    if (controller != null) unawaited(controller.dispose());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (state == AppLifecycleState.inactive) {
      unawaited(controller.pausePreview());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(controller.resumePreview());
    }
  }

  Future<void> _initCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) setState(() => _error = '没有找到可用相机，可先从相册选择题目图片。');
        return;
      }
      final camera = cameras.where((item) => item.lensDirection == CameraLensDirection.back).firstOrNull ?? cameras.first;
      final controller = CameraController(camera, ResolutionPreset.high, enableAudio: false);
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() => _controller = controller);
    } on CameraException catch (error) {
      if (!mounted) return;
      final denied = error.code == 'CameraAccessDenied' || error.code == 'CameraAccessDeniedWithoutPrompt';
      setState(() {
        _error = denied
            ? '没有相机权限，请在系统设置中允许相机权限，或从相册选择题目图片。'
            : '相机启动失败：${error.description ?? error.code}';
      });
    } catch (_) {
      if (mounted) setState(() => _error = '相机启动失败，请从相册选择题目图片。');
    }
  }

  Future<void> _capture() async {
    final controller = _controller;
    if (controller == null || _capturing || !controller.value.isInitialized) return;
    setState(() => _capturing = true);
    try {
      final picture = await controller.takePicture();
      if (!mounted) return;
      Navigator.of(context).pop(picture.path);
    } catch (_) {
      if (!mounted) return;
      setState(() => _capturing = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('拍照失败，请重试')),
      );
    }
  }

  Future<void> _pickGallery() async {
    if (_capturing) return;
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        imageQuality: 90,
      );
      if (picked == null || !mounted) return;
      Navigator.of(context).pop(picked.path);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('无法选择图片')),
        );
      }
    }
  }

  Widget _preview(CameraController controller) {
    final previewSize = controller.value.previewSize;
    if (previewSize == null) return CameraPreview(controller);
    return ClipRect(
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: previewSize.height,
          height: previewSize.width,
          child: CameraPreview(controller),
        ),
      ),
    );
  }

  Widget _actionButton({required IconData icon, required String label, required VoidCallback? onTap, Key? key}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: Colors.black.withValues(alpha: 0.45),
          shape: const CircleBorder(),
          child: InkWell(
            key: key,
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(width: 52, height: 52, child: Icon(icon, color: Colors.white, size: 24)),
          ),
        ),
        const SizedBox(height: 6),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: 12)),
      ],
    );
  }

  Widget _errorView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.no_photography_outlined, size: 52, color: Colors.white54),
            const SizedBox(height: 14),
            Text(
              _error ?? '相机不可用',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 14, height: 1.5),
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: _pickGallery,
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: const Text('从相册选择'),
                ),
                const SizedBox(width: 10),
                FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('返回')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_error != null)
              _errorView()
            else if (controller == null)
              const Center(child: CircularProgressIndicator(color: Colors.white))
            else
              _preview(controller),
            if (_error == null) const IgnorePointer(child: CustomPaint(painter: _CameraScanPainter())),
            Positioned(
              top: 8,
              left: 8,
              child: _actionButton(
                key: const ValueKey('photo-camera-close'),
                icon: Icons.close,
                label: '',
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            const Positioned(
              top: 20,
              left: 72,
              right: 72,
              child: Text(
                '拍照搜题',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w600),
              ),
            ),
            const Positioned(
              top: 78,
              left: 24,
              right: 24,
              child: Text(
                '将题目放入框内，拍完后自动框选题目',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ),
            if (_error == null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 18,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _capturing ? '正在拍照…' : '点击拍摄，自动框选题目区域',
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        _actionButton(
                          key: const ValueKey('photo-camera-gallery'),
                          icon: Icons.photo_library_outlined,
                          label: '相册',
                          onTap: _capturing ? null : _pickGallery,
                        ),
                        GestureDetector(
                          key: const ValueKey('photo-camera-shutter'),
                          onTap: _capturing ? null : _capture,
                          child: Container(
                            width: 78,
                            height: 78,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.black.withValues(alpha: 0.18),
                              border: Border.all(color: Colors.white, width: 4),
                            ),
                            alignment: Alignment.center,
                            child: Container(
                              width: 58,
                              height: 58,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.white.withValues(alpha: _capturing ? 0.45 : 0.96),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 52),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _CameraScanPainter extends CustomPainter {
  const _CameraScanPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final frame = Rect.fromCenter(
      center: Offset(size.width / 2, size.height * 0.44),
      width: size.width * 0.86,
      height: (size.width * 0.9).clamp(220.0, size.height * 0.46),
    );
    final outer = Path()..addRect(Offset.zero & size);
    final hole = Path()..addRRect(RRect.fromRectAndRadius(frame, const Radius.circular(18)));
    final overlay = Path.combine(PathOperation.difference, outer, hole);
    canvas.drawPath(overlay, Paint()..color = Colors.black.withValues(alpha: 0.46));
    final border = Paint()
      ..color = Colors.white.withValues(alpha: 0.5)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    canvas.drawRRect(RRect.fromRectAndRadius(frame, const Radius.circular(18)), border);
    final corner = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    const len = 26.0;
    canvas.drawLine(frame.topLeft, frame.topLeft + const Offset(len, 0), corner);
    canvas.drawLine(frame.topLeft, frame.topLeft + const Offset(0, len), corner);
    canvas.drawLine(frame.topRight, frame.topRight + const Offset(-len, 0), corner);
    canvas.drawLine(frame.topRight, frame.topRight + const Offset(0, len), corner);
    canvas.drawLine(frame.bottomLeft, frame.bottomLeft + const Offset(len, 0), corner);
    canvas.drawLine(frame.bottomLeft, frame.bottomLeft + const Offset(0, -len), corner);
    canvas.drawLine(frame.bottomRight, frame.bottomRight + const Offset(-len, 0), corner);
    canvas.drawLine(frame.bottomRight, frame.bottomRight + const Offset(0, -len), corner);
  }

  @override
  bool shouldRepaint(covariant _CameraScanPainter oldDelegate) => false;
}

enum _CropDragMode { move, topLeft, topRight, bottomLeft, bottomRight, left, right, top, bottom }

class _PhotoCropPage extends StatefulWidget {
  const _PhotoCropPage({required this.imageBytes, this.initialSelection});

  final Uint8List imageBytes;
  final Rect? initialSelection;

  @override
  State<_PhotoCropPage> createState() => _PhotoCropPageState();
}

class _PhotoCropPageState extends State<_PhotoCropPage> {
  ui.Image? _image;
  late Rect _selection;
  _CropDragMode? _dragMode;
  Offset? _dragStart;
  Rect? _dragStartSelection;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _selection = _sanitizeSelection(widget.initialSelection ?? const Rect.fromLTRB(0.06, 0.08, 0.94, 0.92));
    unawaited(_decode());
  }

  static Rect _sanitizeSelection(Rect raw) {
    var left = raw.left.clamp(0.0, 1.0).toDouble();
    var top = raw.top.clamp(0.0, 1.0).toDouble();
    var right = raw.right.clamp(0.0, 1.0).toDouble();
    var bottom = raw.bottom.clamp(0.0, 1.0).toDouble();
    const minSize = 0.1;
    if (right - left < minSize) {
      final center = ((left + right) / 2).clamp(0.0, 1.0).toDouble();
      left = (center - minSize / 2).clamp(0.0, 1.0 - minSize).toDouble();
      right = left + minSize;
    }
    if (bottom - top < minSize) {
      final center = ((top + bottom) / 2).clamp(0.0, 1.0).toDouble();
      top = (center - minSize / 2).clamp(0.0, 1.0 - minSize).toDouble();
      bottom = top + minSize;
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _decode() async {
    try {
      final codec = await ui.instantiateImageCodec(widget.imageBytes);
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() => _image = frame.image);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法打开图片，请重新拍摄')),
        );
        Navigator.of(context).pop();
      }
    }
  }

  Offset _normalized(Offset local, Rect imageRect) => Offset(
    ((local.dx - imageRect.left) / imageRect.width).clamp(0.0, 1.0).toDouble(),
    ((local.dy - imageRect.top) / imageRect.height).clamp(0.0, 1.0).toDouble(),
  );

  Rect _selectionDisplay(Rect imageRect) => Rect.fromLTRB(
    imageRect.left + _selection.left * imageRect.width,
    imageRect.top + _selection.top * imageRect.height,
    imageRect.left + _selection.right * imageRect.width,
    imageRect.top + _selection.bottom * imageRect.height,
  );

  _CropDragMode? _hitTest(Offset local, Rect imageRect) {
    final box = _selectionDisplay(imageRect);
    const cornerRadius = 30.0;
    const edgeRadius = 22.0;
    if ((local - box.topLeft).distance <= cornerRadius) return _CropDragMode.topLeft;
    if ((local - box.topRight).distance <= cornerRadius) return _CropDragMode.topRight;
    if ((local - box.bottomLeft).distance <= cornerRadius) return _CropDragMode.bottomLeft;
    if ((local - box.bottomRight).distance <= cornerRadius) return _CropDragMode.bottomRight;
    if (local.dy >= box.top - edgeRadius && local.dy <= box.bottom + edgeRadius) {
      if ((local.dx - box.left).abs() <= edgeRadius) return _CropDragMode.left;
      if ((local.dx - box.right).abs() <= edgeRadius) return _CropDragMode.right;
    }
    if (local.dx >= box.left - edgeRadius && local.dx <= box.right + edgeRadius) {
      if ((local.dy - box.top).abs() <= edgeRadius) return _CropDragMode.top;
      if ((local.dy - box.bottom).abs() <= edgeRadius) return _CropDragMode.bottom;
    }
    if (box.contains(local)) return _CropDragMode.move;
    return null;
  }

  void _startDrag(Offset local, Rect imageRect) {
    final mode = _hitTest(local, imageRect);
    if (mode == null) return;
    _dragMode = mode;
    _dragStart = _normalized(local, imageRect);
    _dragStartSelection = _selection;
  }

  void _updateDrag(Offset local, Rect imageRect) {
    final mode = _dragMode;
    final start = _dragStart;
    final startSelection = _dragStartSelection;
    if (mode == null || start == null || startSelection == null) return;
    final current = _normalized(local, imageRect);
    if (mode == _CropDragMode.move) {
      final delta = current - start;
      var next = startSelection.shift(delta);
      if (next.left < 0) next = next.shift(Offset(-next.left, 0));
      if (next.right > 1) next = next.shift(Offset(1 - next.right, 0));
      if (next.top < 0) next = next.shift(Offset(0, -next.top));
      if (next.bottom > 1) next = next.shift(Offset(0, 1 - next.bottom));
      setState(() => _selection = next);
      return;
    }
    const minSize = 0.08;
    var left = startSelection.left;
    var top = startSelection.top;
    var right = startSelection.right;
    var bottom = startSelection.bottom;
    switch (mode) {
      case _CropDragMode.left:
        left = current.dx.clamp(0.0, right - minSize).toDouble();
      case _CropDragMode.right:
        right = current.dx.clamp(left + minSize, 1.0).toDouble();
      case _CropDragMode.top:
        top = current.dy.clamp(0.0, bottom - minSize).toDouble();
      case _CropDragMode.bottom:
        bottom = current.dy.clamp(top + minSize, 1.0).toDouble();
      case _CropDragMode.topLeft:
        left = current.dx.clamp(0.0, right - minSize).toDouble();
        top = current.dy.clamp(0.0, bottom - minSize).toDouble();
      case _CropDragMode.topRight:
        right = current.dx.clamp(left + minSize, 1.0).toDouble();
        top = current.dy.clamp(0.0, bottom - minSize).toDouble();
      case _CropDragMode.bottomLeft:
        left = current.dx.clamp(0.0, right - minSize).toDouble();
        bottom = current.dy.clamp(top + minSize, 1.0).toDouble();
      case _CropDragMode.bottomRight:
        right = current.dx.clamp(left + minSize, 1.0).toDouble();
        bottom = current.dy.clamp(top + minSize, 1.0).toDouble();
      case _CropDragMode.move:
        break;
    }
    setState(() => _selection = Rect.fromLTRB(left, top, right, bottom));
  }

  Future<Uint8List?> _crop(Rect selection) async {
    final image = _image;
    if (image == null) return null;
    final left = (selection.left * image.width).clamp(0.0, image.width.toDouble());
    final top = (selection.top * image.height).clamp(0.0, image.height.toDouble());
    final right = (selection.right * image.width).clamp(left + 1.0, image.width.toDouble());
    final bottom = (selection.bottom * image.height).clamp(top + 1.0, image.height.toDouble());
    final source = Rect.fromLTRB(left, top, right, bottom);
    final width = source.width.round().clamp(1, image.width);
    final height = source.height.round().clamp(1, image.height);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      image,
      source,
      Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      ui.Paint(),
    );
    final picture = recorder.endRecording();
    final cropped = await picture.toImage(width, height);
    final data = await cropped.toByteData(format: ui.ImageByteFormat.png);
    picture.dispose();
    cropped.dispose();
    return data?.buffer.asUint8List();
  }

  Future<void> _recognizeSelection() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final bytes = await _crop(_selection);
      if (!mounted) return;
      if (bytes == null || bytes.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('框选区域裁剪失败，请重试')),
        );
        return;
      }
      Navigator.of(context).pop(bytes);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return Scaffold(
      backgroundColor: const Color(0xFF0E1116),
      appBar: AppBar(
        backgroundColor: const Color(0xFF0E1116),
        foregroundColor: Colors.white,
        title: const Text('框选题目区域'),
      ),
      body: image == null
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 8, 16, 10),
                  child: Text(
                    '已自动框选题目区域，拖动四角或边缘调整框的大小，拖动框内可移动位置；确认后再开始识别。',
                    style: TextStyle(color: Color(0xFFB0B6C0), fontSize: 13, height: 1.45),
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final available = Size(constraints.maxWidth, constraints.maxHeight);
                      final fitted = applyBoxFit(
                        BoxFit.contain,
                        Size(image.width.toDouble(), image.height.toDouble()),
                        available,
                      );
                      final destination = fitted.destination;
                      final imageRect = Rect.fromLTWH(
                        (constraints.maxWidth - destination.width) / 2,
                        (constraints.maxHeight - destination.height) / 2,
                        destination.width,
                        destination.height,
                      );
                      final selectionDisplay = _selectionDisplay(imageRect);
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onPanStart: (details) => _startDrag(details.localPosition, imageRect),
                        onPanUpdate: (details) => _updateDrag(details.localPosition, imageRect),
                        onPanEnd: (_) {
                          _dragMode = null;
                          _dragStart = null;
                          _dragStartSelection = null;
                        },
                        child: Stack(
                          children: [
                            Positioned.fromRect(
                              rect: imageRect,
                              child: RawImage(image: image, fit: BoxFit.fill),
                            ),
                            Positioned.fill(
                              child: IgnorePointer(
                                child: CustomPaint(painter: _CropSelectionPainter(selection: selectionDisplay)),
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
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                    child: Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            key: const ValueKey('photo-recognize-selection'),
                            onPressed: _busy ? null : () => unawaited(_recognizeSelection()),
                            icon: const Icon(Icons.crop_free, size: 18),
                            label: Text(_busy ? '识别中…' : '确认识别'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton(
                          key: const ValueKey('photo-recognize-full'),
                          onPressed: _busy ? null : () => Navigator.of(context).pop(widget.imageBytes),
                          child: const Text('整图'),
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

class _CropSelectionPainter extends CustomPainter {
  const _CropSelectionPainter({required this.selection});

  final Rect selection;

  @override
  void paint(Canvas canvas, Size size) {
    final outer = Path()..addRect(Offset.zero & size);
    final hole = Path()..addRRect(RRect.fromRectAndRadius(selection, const Radius.circular(10)));
    canvas.drawPath(
      Path.combine(PathOperation.difference, outer, hole),
      Paint()..color = Colors.black.withValues(alpha: 0.58),
    );
    final border = Paint()
      ..color = const Color(0xFFFFB300)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2;
    final rrect = RRect.fromRectAndRadius(selection, const Radius.circular(10));
    canvas.drawRRect(rrect, border);
    final handleFill = Paint()..color = Colors.white;
    final handleBorder = Paint()
      ..color = const Color(0xFFFFB300)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    for (final point in [selection.topLeft, selection.topRight, selection.bottomLeft, selection.bottomRight]) {
      final handle = Rect.fromCenter(center: point, width: 12, height: 12);
      final rr = RRect.fromRectAndRadius(handle, const Radius.circular(3));
      canvas.drawRRect(rr, handleFill);
      canvas.drawRRect(rr, handleBorder);
    }
  }

  @override
  bool shouldRepaint(covariant _CropSelectionPainter oldDelegate) => oldDelegate.selection != selection;
}

class AnswerPage extends ConsumerStatefulWidget {
  const AnswerPage({super.key, this.mode = AnswerMode.screen});

  final AnswerMode mode;

  @override
  ConsumerState<AnswerPage> createState() => _AnswerPageState();
}

class _AnswerPageState extends ConsumerState<AnswerPage> with WidgetsBindingObserver {
  List<BankGroup> _bank = const [];
  bool _loaded = false;
  bool _busy = false;
  bool _overlayRunning = false;
  bool _overlayBusy = false;
  bool _photoBusy = false;
  bool _photoSearched = false;
  bool _photoAiBusy = false;
  String? _photoAiAnswer;
  String? _photoAiError;
  AnswerQuestion? _photoMatched;
  Uint8List? _photoImageBytes;
  String _photoOcrText = '';

  List<AnswerQuestion> get _allQuestions => [for (final g in _bank) ...g.questions];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadBank());
    unawaited(_refreshOverlayStatus());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refreshOverlayStatus());
  }

  Future<void> _refreshOverlayStatus() async {
    try {
      final running = await _answerChannel.invokeMethod<bool>('answerOverlayRunning');
      if (mounted && running != null && running != _overlayRunning) {
        setState(() => _overlayRunning = running);
      }
    } catch (_) {}
  }

  Future<void> _startOverlay() async {
    if (_overlayBusy) return;
    setState(() => _overlayBusy = true);
    try {
      final file = await _answerBankFile();
      await _saveAllBanks(_bank);
      final settings = ref.read(settingsProvider);
      final status = await _answerChannel.invokeMethod<String>(
        'answerOverlayStart',
        {
          'bankPath': file.path,
          'apiKey': settings.apiKey.trim(),
          'model': settings.companionLightModel,
        },
      );
      if (!mounted) return;
      if (status == 'overlay_permission') {
        _toast('请先允许显示在其他应用上层，返回后再次点击开启');
      } else if (status == 'requesting_projection') {
        _toast('请在系统弹窗中允许屏幕录制，然后回到其他应用点击悬浮球');
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else if (status == 'running') {
        _toast('答题悬浮窗已开启');
      }
      await _refreshOverlayStatus();
    } on PlatformException catch (error) {
      if (mounted) _toast('开启失败：${error.message ?? error.code}');
    } catch (_) {
      if (mounted) _toast('开启悬浮窗失败');
    } finally {
      if (mounted) setState(() => _overlayBusy = false);
    }
  }

  Future<void> _openNotificationSettings() async {
    try {
      final opened = await _answerChannel.invokeMethod<bool>('openNotificationSettings');
      if (!mounted) return;
      if (opened == true) _toast('请在系统设置中关闭空分助手的「允许通知」');
    } catch (_) {
      if (mounted) _toast('无法打开通知设置');
    }
  }

  Future<void> _stopOverlay() async {
    if (_overlayBusy) return;
    setState(() => _overlayBusy = true);
    try {
      await _answerChannel.invokeMethod<bool>('answerOverlayStop');
      if (mounted) {
        setState(() => _overlayRunning = false);
        _toast('答题悬浮窗已停止');
      }
    } catch (_) {
      if (mounted) _toast('停止悬浮窗失败');
    } finally {
      if (mounted) setState(() => _overlayBusy = false);
    }
  }

  AnswerQuestion? _matchBank(String text) {
    final query = _normalizeStem(text);
    if (query.isEmpty) return null;
    AnswerQuestion? best;
    var bestScore = 0.0;
    for (final question in _allQuestions) {
      final stem = _normalizeStem(question.stem);
      if (stem.isEmpty) continue;
      double score;
      if (stem == query) {
        score = 1;
      } else if (stem.length >= 4 && query.contains(stem)) {
        score = 0.95;
      } else if (query.length >= 4 && stem.contains(query)) {
        score = query.length / stem.length + 0.2;
        if (score > 1) score = 1;
      } else {
        score = _similarity(query, stem);
      }
      if (score > bestScore) {
        bestScore = score;
        best = question;
      }
    }
    return bestScore >= 0.62 ? best : null;
  }

  Future<void> _openPhotoCamera() async {
    if (_photoBusy || _busy) return;
    setState(() => _photoBusy = true);
    try {
      final path = await Navigator.of(context).push<String>(
        MaterialPageRoute<String>(builder: (_) => const _PhotoCameraPage()),
      );
      if (path == null || path.isEmpty || !mounted) return;
      await _openImageFlow(path);
    } on PlatformException catch (error) {
      if (mounted) _toast('拍照失败：${error.message ?? error.code}');
    } catch (_) {
      if (mounted) _toast('拍照失败，请重试');
    } finally {
      if (mounted) setState(() => _photoBusy = false);
    }
  }

  Future<void> _pickGalleryPhoto() async {
    if (_photoBusy || _busy) return;
    setState(() => _photoBusy = true);
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        imageQuality: 90,
      );
      if (picked == null || !mounted) return;
      await _openImageFlow(picked.path);
    } on PlatformException catch (error) {
      if (mounted) _toast('识别失败：${error.message ?? error.code}');
    } catch (_) {
      if (mounted) _toast('识别失败，请重试');
    } finally {
      if (mounted) setState(() => _photoBusy = false);
    }
  }

  Future<void> _openImageFlow(String path) async {
    final detected = await _answerChannel.invokeMapMethod<String, Object?>(
      'answerDetectQuestionBox',
      {'path': path},
    );
    if (!mounted) return;
    final bytes = detected?['bytes'];
    if (bytes is! Uint8List) {
      _toast('图片处理失败，请重试');
      return;
    }
    Rect? initial;
    final rawRect = detected?['rect'];
    if (rawRect is Map) {
      double? read(String key) {
        final value = rawRect[key];
        return value is num ? value.toDouble() : null;
      }

      final left = read('left');
      final top = read('top');
      final right = read('right');
      final bottom = read('bottom');
      if (left != null && top != null && right != null && bottom != null && right > left && bottom > top) {
        initial = Rect.fromLTRB(
          left.clamp(0.0, 1.0).toDouble(),
          top.clamp(0.0, 1.0).toDouble(),
          right.clamp(0.0, 1.0).toDouble(),
          bottom.clamp(0.0, 1.0).toDouble(),
        );
      }
    }
    if (!mounted) return;
    final selected = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute<Uint8List>(
        builder: (_) => _PhotoCropPage(imageBytes: bytes, initialSelection: initial),
      ),
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    await _recognizePhotoBytes(selected);
  }

  Future<void> _reCropPhoto() async {
    final imageBytes = _photoImageBytes;
    if (_photoBusy || _busy || imageBytes == null) return;
    setState(() => _photoBusy = true);
    try {
      final selectedBytes = await Navigator.of(context).push<Uint8List>(
        MaterialPageRoute<Uint8List>(
          builder: (_) => _PhotoCropPage(imageBytes: imageBytes),
        ),
      );
      if (selectedBytes == null || selectedBytes.isEmpty || !mounted) return;
      await _recognizePhotoBytes(selectedBytes);
    } on PlatformException catch (error) {
      if (mounted) _toast('识别失败：${error.message ?? error.code}');
    } catch (_) {
      if (mounted) _toast('识别失败，请重试');
    } finally {
      if (mounted) setState(() => _photoBusy = false);
    }
  }

  Future<void> _recognizePhotoBytes(Uint8List bytes) async {
    final text = await _answerChannel.invokeMethod<String>(
      'answerOcrImage',
      {'bytes': bytes},
    );
    if (!mounted) return;
    final ocr = (text ?? '').trim();
    final matched = _matchBank(ocr);
    if (!mounted) return;
    setState(() {
      _photoImageBytes = bytes;
      _photoSearched = true;
      _photoOcrText = ocr;
      _photoMatched = matched;
      _photoAiBusy = matched == null && ocr.isNotEmpty;
      _photoAiAnswer = null;
      _photoAiError = null;
    });
    if (matched == null && ocr.isNotEmpty) await _askAiForPhoto(ocr);
  }

  Future<void> _askAiForPhoto(String question) async {
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final answer = await askAnswerQuestion(container, question);
      if (!mounted) return;
      setState(() {
        _photoAiBusy = false;
        _photoAiAnswer = answer;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _photoAiBusy = false;
        _photoAiError = error is StateError ? error.message : '调用 AI 失败，请检查网络或账户登录状态';
      });
    }
  }

  Future<void> _loadBank() async {
    try {
      _bank = await _loadAllBanks();
    } catch (_) {
      // Missing or corrupt bank: start with an empty local bank.
    }
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _saveBank() async {
    await _saveAllBanks(_bank);
  }

  void _toast(String message) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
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
    if (widget.mode == AnswerMode.photo) return _buildPhotoSearchPage(context);
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final isPhoto = widget.mode == AnswerMode.photo;
    return AppPage.list(
      title: isPhoto ? '拍照答题' : '读屏搜题',
      subtitle: Text(isPhoto ? '拍照或选图识别' : '悬浮窗截屏读取'),
      children: [
        if (!_loaded)
          const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator()),
          )
        else ...[
          if (_photoSearched)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: _buildPhotoResult(context),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: Container(
                key: const ValueKey('answer-overlay-card'),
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
                          child: Icon(AppIcons.school, size: 22, color: theme.colorScheme.primary),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('悬浮窗截屏读取', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text(
                                _overlayRunning
                                    ? '悬浮球「答」运行中，切到任意应用点击即可识别'
                                    : '开启后显示可拖动悬浮球，点击截屏识别题目',
                                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '开启后切到其他应用或停在题目页面，点击悬浮球会自动截屏并识别题目，在本地题库中匹配答案，结果直接显示在悬浮窗里。结果框可按住标题拖动，拖动边框或四角可调整大小。\n首次开启需要允许：显示在其他应用上层、屏幕录制。',
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.55),
                    ),
                    const SizedBox(height: 12),
                    if (_overlayRunning)
                      Row(
                        children: [
                          Expanded(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                              decoration: BoxDecoration(
                                color: theme.colorScheme.primary.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                children: [
                                  Icon(AppIcons.selected, size: 18, color: theme.colorScheme.primary),
                                  const SizedBox(width: 8),
                                  Text(
                                    '悬浮窗已开启',
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: theme.colorScheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            key: const ValueKey('answer-overlay-stop'),
                            onPressed: _overlayBusy ? null : () => unawaited(_stopOverlay()),
                            child: const Text('停止悬浮窗'),
                          ),
                        ],
                      )
                    else
                      FilledButton.icon(
                        key: const ValueKey('answer-overlay-start'),
                        onPressed: _overlayBusy ? null : () => unawaited(_startOverlay()),
                        icon: const Icon(AppIcons.school, size: 18),
                        label: Text(_overlayBusy ? '处理中…' : '开启悬浮窗'),
                      ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const ValueKey('answer-notification-settings'),
                        onPressed: () => unawaited(_openNotificationSettings()),
                        icon: const Icon(Icons.notifications_off_outlined, size: 18),
                        label: const Text('临时关闭顶部通知'),
                      ),
                    ),
                    Text(
                      '会打开系统通知设置，关闭空分助手的「允许通知」即可隐藏顶部通知。',
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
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

  Widget _buildPhotoSearchPage(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return AppPage.list(
      title: '拍照搜题',
      subtitle: const Text('拍照或选图 · 自动识别题目并解答'),
      children: [
        if (!_loaded)
          const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator()),
          )
        else ...[
          if (!_photoSearched) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: FilledButton.icon(
                key: const ValueKey('answer-photo-camera'),
                onPressed: _photoBusy ? null : () => unawaited(_openPhotoCamera()),
                icon: const Icon(Icons.photo_camera_outlined, size: 20),
                label: Text(_photoBusy ? '正在打开相机…' : '拍照搜题'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                  textStyle: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: OutlinedButton.icon(
                key: const ValueKey('answer-photo-gallery'),
                onPressed: _photoBusy ? null : () => unawaited(_pickGalleryPhoto()),
                icon: const Icon(Icons.photo_library_outlined, size: 18),
                label: const Text('从相册选择题目图片'),
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(46)),
              ),
            ),
          ] else ...[
            if (_photoImageBytes != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Stack(
                    children: [
                      Image.memory(
                        _photoImageBytes!,
                        height: 170,
                        width: double.infinity,
                        fit: BoxFit.cover,
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Text('题目图片', style: TextStyle(color: Colors.white, fontSize: 11)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: _buildPhotoResult(context),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('answer-photo-recrop'),
                      onPressed: _photoBusy || _photoImageBytes == null
                          ? null
                          : () => unawaited(_reCropPhoto()),
                      icon: const Icon(Icons.crop_free, size: 18),
                      label: const Text('框选重识'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      key: const ValueKey('answer-photo-retake'),
                      onPressed: _photoBusy ? null : () => unawaited(_openPhotoCamera()),
                      icon: const Icon(Icons.photo_camera_outlined, size: 18),
                      label: Text(_photoBusy ? '识别中…' : '重新拍题'),
                    ),
                  ),
                ],
              ),
            ),
            Center(
              child: TextButton.icon(
                key: const ValueKey('answer-photo-gallery-change'),
                onPressed: _photoBusy ? null : () => unawaited(_pickGalleryPhoto()),
                icon: const Icon(Icons.photo_library_outlined, size: 16),
                label: const Text('从相册换一张'),
              ),
            ),
          ],
          const SizedBox(height: 20),
        ],
      ],
    );
  }

  Widget _buildPhotoResult(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final question = _photoMatched;
    if (question == null) {
      final aiAnswer = _photoAiAnswer;
      final aiError = _photoAiError;
      return Container(
        key: const ValueKey('answer-photo-not-found'),
        padding: const EdgeInsets.all(16),
        decoration: _cardDecoration(context),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.info_outline, size: 20, color: dsh.textTertiary),
                const SizedBox(width: 8),
                Text('该题不在本地题库', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 10),
            if (_photoAiBusy)
              Row(
                children: [
                  const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 10),
                  Text('正在调用 AI 识别解答…', style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary)),
                ],
              )
            else if (aiAnswer != null) ...[
              Row(
                children: [
                  Icon(Icons.auto_awesome, size: 18, color: theme.colorScheme.primary),
                  const SizedBox(width: 8),
                  Text('AI 解答', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                ],
              ),
              const SizedBox(height: 6),
              SelectableText(
                aiAnswer,
                key: const ValueKey('answer-photo-ai-answer'),
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.55),
              ),
            ] else if (aiError != null)
              Text(
                'AI 调用失败：$aiError',
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error, height: 1.5),
              )
            else
              Text(
                _photoOcrText.isEmpty ? '没有识别到文字，请换一张更清晰的题目图片重试。' : '请重新识别题目。',
                style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary, height: 1.5),
              ),
            if (_photoOcrText.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                '识别内容：\n${_photoOcrText.length > 1200 ? '${_photoOcrText.substring(0, 1200)}…' : _photoOcrText}',
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
              ),
            ],
          ],
        ),
      );
    }
    final answerColor = theme.colorScheme.primary;
    return Container(
      key: const ValueKey('answer-photo-result'),
      padding: const EdgeInsets.all(16),
      decoration: _cardDecoration(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: answerColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  question.kind.label,
                  style: theme.textTheme.labelSmall?.copyWith(color: answerColor, fontWeight: FontWeight.w700),
                ),
              ),
              const Spacer(),
              Text('本地题库命中', style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary)),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            question.stem,
            style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w600, height: 1.5),
          ),
          if (question.options.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final entry in question.options.entries)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: entry.key == question.answer
                      ? answerColor.withValues(alpha: 0.12)
                      : theme.colorScheme.onSurface.withValues(alpha: 0.035),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: entry.key == question.answer
                        ? answerColor.withValues(alpha: 0.5)
                        : theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
                child: Text(
                  '${entry.key}. ${entry.value}',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: entry.key == question.answer ? FontWeight.w700 : FontWeight.w400,
                    color: entry.key == question.answer ? answerColor : theme.colorScheme.onSurface,
                  ),
                ),
              ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              Text('答案：', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
              Expanded(
                child: Text(
                  question.answer,
                  key: const ValueKey('answer-photo-answer'),
                  style: theme.textTheme.titleMedium?.copyWith(color: answerColor, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          if (question.analysis.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '解析：${question.analysis}',
              style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary, height: 1.55),
            ),
          ],
        ],
      ),
    );
  }
}
