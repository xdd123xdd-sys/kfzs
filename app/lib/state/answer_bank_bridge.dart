// Bridge between chat and the local 答题 question bank.
// The model only outputs a tagged JSON block; this file validates it and writes
// the phone-local answer_bank.json used by the 答题 page.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

final ValueNotifier<String?> answerBankImportNotice = ValueNotifier<String?>(null);

Future<File> answerBankFile() async {
  final dir = await getApplicationDocumentsDirectory();
  return File('${dir.path}/answer_bank.json');
}

String normalizeAnswerStem(String text) {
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

String? _normalizeJudgeAnswer(String raw) {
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

String? _optionKey(Object? key, int index) {
  if (key is! String) return null;
  final match = RegExp(r'([A-Ha-h])').allMatches(key.trim()).lastOrNull;
  if (match != null) return match.group(1)!.toUpperCase();
  if (key.trim().isEmpty) return String.fromCharCode(65 + index);
  return null;
}

Map<String, String> _parseOptions(Object? raw) {
  final options = <String, String>{};
  if (raw is Map) {
    var index = 0;
    for (final entry in raw.entries) {
      final key = _optionKey(entry.key, index++);
      final value = entry.value;
      if (key != null && value is String && value.trim().isNotEmpty) {
        options[key] = value.trim();
      }
    }
  } else if (raw is List) {
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is String && item.trim().isNotEmpty) {
        final key = String.fromCharCode(65 + i);
        options[key] = item.trim();
      } else if (item is Map) {
        final key = _optionKey(item['key'] ?? item['label'], i) ?? String.fromCharCode(65 + i);
        final text = item['text'] ?? item['value'];
        if (text is String && text.trim().isNotEmpty) options[key] = text.trim();
      }
    }
  }
  return options;
}

Map<String, Object?>? _normalizeQuestion(Object? raw, int index) {
  if (raw is! Map) return null;
  final stemRaw = raw['stem'] ?? raw['题干'] ?? raw['question'];
  final answerRaw = raw['answer'] ?? raw['答案'] ?? raw['correctAnswer'];
  if (stemRaw is! String || stemRaw.trim().isEmpty || answerRaw == null) return null;
  final stem = stemRaw.trim();
  final answerText = answerRaw is String ? answerRaw.trim() : answerRaw.toString().trim();
  if (answerText.isEmpty) return null;
  final options = _parseOptions(raw['options'] ?? raw['选项']);
  final kindRaw = (raw['kind'] ?? raw['type'] ?? raw['题型'] ?? '').toString().toLowerCase();
  final isJudge = kindRaw.contains('judge') ||
      kindRaw.contains('判断') ||
      (kindRaw.isEmpty && options.isEmpty && _normalizeJudgeAnswer(answerText) != null);
  String normalizedAnswer;
  if (isJudge) {
    final answer = _normalizeJudgeAnswer(answerText);
    if (answer == null) return null;
    normalizedAnswer = answer;
  } else {
    if (options.isEmpty) return null;
    final answer = _normalizeSingleAnswer(answerText, options);
    if (answer == null) return null;
    normalizedAnswer = answer;
  }
  final idRaw = raw['id'];
  final analysisRaw = raw['analysis'] ?? raw['解析'] ?? '';
  return <String, Object?>{
    'id': idRaw is String && idRaw.trim().isNotEmpty
        ? idRaw.trim()
        : 'chat-${DateTime.now().microsecondsSinceEpoch}-$index',
    'kind': isJudge ? 'judge' : 'single',
    'stem': stem,
    'options': isJudge ? <String, String>{} : options,
    'answer': normalizedAnswer,
    'analysis': analysisRaw is String ? analysisRaw.trim() : '',
  };
}

List<Map<String, Object?>> extractAnswerBankQuestions(String text) {
  String? payload;
  final tagged = RegExp(r'<answer-bank>([\s\S]*?)</answer-bank>').firstMatch(text);
  if (tagged != null) {
    payload = tagged.group(1);
  } else {
    for (final match in RegExp(r'```(?:json)?\s*([\s\S]*?)```').allMatches(text)) {
      final body = match.group(1);
      if (body != null && body.contains('"questions"')) {
        payload = body;
        break;
      }
    }
  }
  if (payload == null) return const [];
  var cleaned = payload.trim();
  cleaned = cleaned.replaceFirst(RegExp(r'^```(?:json)?\s*'), '');
  cleaned = cleaned.replaceFirst(RegExp(r'\s*```$'), '');
  Object? decoded;
  try {
    decoded = jsonDecode(cleaned);
  } catch (_) {
    return const [];
  }
  final rawList = switch (decoded) {
    List() => decoded,
    Map() when decoded['questions'] is List => decoded['questions'] as List,
    Map() when decoded.containsKey('stem') => [decoded],
    _ => const [],
  };
  final out = <Map<String, Object?>>[];
  var index = 0;
  for (final raw in rawList) {
    final normalized = _normalizeQuestion(raw, index);
    index++;
    if (normalized != null) out.add(normalized);
  }
  return out;
}

Future<int> mergeAnswerQuestionsIntoBank(List<Map<String, Object?>> incoming) async {
  if (incoming.isEmpty) return 0;
  final file = await answerBankFile();
  final existing = <String, Map<String, Object?>>{};
  try {
    if (await file.exists()) {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map && decoded['questions'] is List) {
        for (final raw in decoded['questions'] as List) {
          if (raw is! Map) continue;
          final stem = raw['stem'];
          if (stem is String && stem.trim().isNotEmpty) {
            existing[normalizeAnswerStem(stem)] = Map<String, Object?>.from(raw);
          }
        }
      }
    }
  } catch (_) {
    // A corrupt bank is replaced by the validated import below.
  }
  for (final question in incoming) {
    final stem = question['stem'];
    if (stem is String && stem.trim().isNotEmpty) {
      existing[normalizeAnswerStem(stem)] = question;
    }
  }
  await file.writeAsString(
    jsonEncode({
      'schema': 1,
      'questions': existing.values.toList(growable: false),
    }),
  );
  return incoming.length;
}

Future<int> importAnswerBankFromReply(String replyText) async {
  final questions = extractAnswerBankQuestions(replyText);
  if (questions.isEmpty) return 0;
  return mergeAnswerQuestionsIntoBank(questions);
}

String withoutAnswerBankMarkup(String text) {
  final open = text.indexOf('<answer-bank');
  if (open < 0) return text;
  final closeTag = '</answer-bank>';
  final close = text.indexOf(closeTag, open);
  if (close < 0) return text.substring(0, open).trimRight();
  return (text.substring(0, open) + text.substring(close + closeTag.length)).trim();
}
