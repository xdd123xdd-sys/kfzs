// Meeting minutes summary: use the signed-in account / engine model first,
// and only fall back to the configured DeepSeek API key when the engine route
// is unavailable (same order as 答题's AI fallback).

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../companion/companion_light.dart';
import 'account_state.dart';
import 'connection_state.dart';
import 'sessions_state.dart' show localWorkspaceDir;
import 'settings_state.dart';

const _meetingSystemPrompt =
    '你是会议纪要助手。请根据会议录音转写生成中文纪要，使用 Markdown 输出：\n'
    '## 会议主题\n## 核心结论\n## 讨论要点\n## 待办事项（负责人、截止时间，没有就写待定）\n'
    '只依据转写内容整理，不要编造；信息缺失时写「未提及」。';

/// Summarizes a meeting transcript with the current host/account model first,
/// then a configured DeepSeek key.
Future<String> summarizeMeetingMinutes(ProviderContainer container, String transcript) async {
  final input = transcript.trim();
  if (input.isEmpty) throw StateError('会议转写内容为空');
  Object? engineError;
  try {
    final summary = await _summarizeViaEngine(container, input);
    if (summary.trim().isNotEmpty) return summary.trim();
  } catch (error) {
    engineError = error;
  }
  final settings = container.read(settingsProvider);
  final key = settings.apiKey.trim();
  if (key.isNotEmpty) {
    try {
      final summary = await _summarizeViaKey(settings, input);
      if (summary.trim().isNotEmpty) return summary.trim();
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

Future<String> _summarizeViaEngine(ProviderContainer container, String transcript) async {
  final connection = container.read(activeConnectionProvider).value;
  if (connection == null) throw StateError('未连接到本地引擎');
  final client = connection.client;
  final cwd = connection.isLocal ? localWorkspaceDir : connection.workingDirectory;
  final created = await client.createSession(cwd: cwd).timeout(const Duration(seconds: 10));
  final sessionId = created.sessionId;
  if (sessionId.isEmpty) throw StateError('无法创建临时纪要会话');
  final chat = ChatTranscript();
  final ready = Completer<void>();
  final done = Completer<void>();
  var sawRunning = false;
  var submitted = false;
  final sub = client.watch(sessionId).listen(
    (event) {
      chat.apply(event);
      if (event is SessionSnapshotEvent && !ready.isCompleted) {
        ready.complete();
      }
      if (event is ApprovalRequestedEvent) {
        unawaited(client.respondApproval(event.request, ApprovalDecision.reject).then((_) {}, onError: (_) {}));
      }
      if (chat.running) sawRunning = true;
      final ended = event is TurnEndedEvent && submitted;
      if ((sawRunning && !chat.running && submitted) || ended) {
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
          '请根据以下会议录音转写生成会议纪要，只输出纪要，不要调用任何工具：\n$transcript',
        )
        .timeout(const Duration(seconds: 10));
    await done.future.timeout(const Duration(seconds: 150));
  } catch (_) {
    try {
      await client.cancel(sessionId).timeout(const Duration(seconds: 3));
    } catch (_) {}
    rethrow;
  } finally {
    await sub.cancel();
    unawaited(client.archiveSession(sessionId, stopActivity: true).then((_) {}, onError: (_) {}));
  }
  var summary = '';
  for (final item in chat.items.whereType<AssistantChatItem>()) {
    if (!item.streaming && item.text.trim().isNotEmpty) summary = item.text.trim();
  }
  if (summary.isEmpty) throw StateError('AI 没有返回内容');
  return summary;
}

Future<String> _summarizeViaKey(AppSettings settings, String transcript) async {
  final key = settings.apiKey.trim();
  final client = http.Client();
  final buffer = StringBuffer();
  try {
    await for (final delta in streamCompanionReply(
      client: client,
      model: settings.companionLightModel,
      apiKey: key,
      system: _meetingSystemPrompt,
      lines: [CompanionLine.user('以下是会议录音转写：\n$transcript')],
      maxTokens: 1800,
    )) {
      buffer.write(delta);
    }
  } finally {
    client.close();
  }
  final summary = buffer.toString().trim();
  if (summary.isEmpty) throw StateError('AI 没有返回内容');
  return summary;
}
