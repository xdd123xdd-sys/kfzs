// Shared AI fallback for 答题: use the signed-in account / engine model first,
// and only fall back to the DeepSeek API key when the engine route is unavailable.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../companion/companion_light.dart';
import 'account_state.dart';
import 'connection_state.dart';
import 'sessions_state.dart' show localWorkspaceDir;
import 'settings_state.dart';

const _answerAiChannel = MethodChannel('dsh/answer_ai');

const _answerSystemPrompt =
    '你是答题助手。请根据题目给出答案和简要解析：选择题给出正确选项字母和内容，判断题回答对或错；不要编造，题目不清晰时请说明。';

class AnswerAiBridge {
  AnswerAiBridge._();

  static void install(ProviderContainer container) {
    _answerAiChannel.setMethodCallHandler((call) async {
      if (call.method != 'ask') {
        throw MissingPluginException('Unknown answer AI method ${call.method}');
      }
      final args = call.arguments;
      final text = args is Map ? args['text'] : null;
      if (text is! String || text.trim().isEmpty) {
        throw PlatformException(code: 'bad_args', message: '缺少题目内容');
      }
      return askAnswerQuestion(container, text);
    });
  }
}

/// Asks the current host/account model first, then a configured DeepSeek key.
Future<String> askAnswerQuestion(ProviderContainer container, String question) async {
  final input = question.trim();
  if (input.isEmpty) throw StateError('题目内容为空');
  Object? engineError;
  try {
    final answer = await _askViaEngine(container, input);
    if (answer.trim().isNotEmpty) return answer.trim();
  } catch (error) {
    engineError = error;
  }
  final settings = container.read(settingsProvider);
  final key = settings.apiKey.trim();
  if (key.isNotEmpty) {
    try {
      final answer = await _askViaKey(settings, input);
      if (answer.trim().isNotEmpty) return answer.trim();
      throw StateError('AI 没有返回内容');
    } catch (error) {
      throw StateError('AI 调用失败：${_brief(error)}');
    }
  }
  final signedIn = container.read(accountProvider).signedIn;
  if (signedIn) {
    throw StateError('账户 AI 暂不可用，请确认本地引擎正在运行（${engineError == null ? '无返回' : _brief(engineError)}）');
  }
  throw StateError('未检测到可用账户或 API Key，请先登录 DeepSeek 或填写 API Key');
}

String _brief(Object error) {
  final text = error.toString().replaceAll('\n', ' ').trim();
  return text.length > 120 ? '${text.substring(0, 120)}…' : text;
}

Future<String> _askViaEngine(ProviderContainer container, String question) async {
  final connection = container.read(activeConnectionProvider).value;
  if (connection == null) throw StateError('未连接到本地引擎');
  final client = connection.client;
  final cwd = connection.isLocal ? localWorkspaceDir : connection.workingDirectory;
  final created = await client
      .createSession(cwd: cwd)
      .timeout(const Duration(seconds: 10));
  final sessionId = created.sessionId;
  if (sessionId.isEmpty) throw StateError('无法创建临时答题会话');
  final transcript = ChatTranscript();
  final ready = Completer<void>();
  final done = Completer<void>();
  var sawRunning = false;
  var submitted = false;
  final sub = client.watch(sessionId).listen(
    (event) {
      transcript.apply(event);
      if (event is SessionSnapshotEvent && !ready.isCompleted) {
        ready.complete();
      }
      if (event is ApprovalRequestedEvent) {
        unawaited(
          client.respondApproval(event.request, ApprovalDecision.reject).then((_) {}, onError: (_) {}),
        );
      }
      if (transcript.running) sawRunning = true;
      final ended = event is TurnEndedEvent && submitted;
      if ((sawRunning && !transcript.running && submitted) || ended) {
        if (!ready.isCompleted) ready.complete();
        if (!done.isCompleted) done.complete();
      }
    },
    onError: (Object _) {
      if (!ready.isCompleted) ready.complete();
      if (!done.isCompleted) done.complete();
    },
    onDone: () {
      if (!ready.isCompleted) ready.complete();
      if (!done.isCompleted) done.complete();
    },
  );
  try {
    await ready.future.timeout(const Duration(seconds: 6), onTimeout: () {});
    submitted = true;
    await client
        .prompt(
          sessionId,
          '请解答下面这道题，只给出答案和简要解析，不要调用任何工具：\n$question',
        )
        .timeout(const Duration(seconds: 10));
    await done.future.timeout(const Duration(seconds: 75));
  } catch (_) {
    try {
      await client.cancel(sessionId).timeout(const Duration(seconds: 3));
    } catch (_) {}
    rethrow;
  } finally {
    await sub.cancel();
    unawaited(client.archiveSession(sessionId, stopActivity: true).then((_) {}, onError: (_) {}));
  }
  var answer = '';
  for (final item in transcript.items.whereType<AssistantChatItem>()) {
    if (!item.streaming && item.text.trim().isNotEmpty) answer = item.text.trim();
  }
  if (answer.isEmpty) throw StateError('AI 没有返回内容');
  return answer;
}

Future<String> _askViaKey(AppSettings settings, String question) async {
  final key = settings.apiKey.trim();
  final client = http.Client();
  final buffer = StringBuffer();
  try {
    await for (final delta in streamCompanionReply(
      client: client,
      model: settings.companionLightModel,
      apiKey: key,
      system: _answerSystemPrompt,
      lines: [CompanionLine.user('请解答下面这道题：\n$question')],
      maxTokens: 900,
    )) {
      buffer.write(delta);
    }
  } finally {
    client.close();
  }
  final answer = buffer.toString().trim();
  if (answer.isEmpty) throw StateError('AI 没有返回内容');
  return answer;
}
