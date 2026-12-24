import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../launch/launch_state.dart';
import '../../launch/startup_trace.dart';
import '../../runtime/local_footprint.dart';
import '../../diagnostics/diagnostics_publish.dart';
import '../../diagnostics/automatic_diagnostics.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../share_code/guest_fs.dart';
import '../../state/android_features.dart';
import '../../state/app_mode_state.dart';
import '../../state/engine_control.dart';
import '../../state/hosts_state.dart';
import '../../state/notify_state.dart';
import '../../state/ohos_linux_state.dart';
import '../../state/onboarding_state.dart';
import '../../state/settings_state.dart';
import '../../state/slim_mode_state.dart';
import '../../state/ui_mode_state.dart';
import '../../ui_config/ui_skill.dart';
import '../../usage/usage_stats.dart';
import '../common/usage_privacy_notice.dart';
import '../launch/splash_slogan.dart';
import '../onboarding/onboarding_flow.dart';
import '../onboarding/setup_progress.dart';
import '../remote/remote_screen.dart';
import '../theme/theme.dart';
import '../web/mode_home.dart';
import 'usage_upgrade_notice.dart';

/// Where a launch should start, given what is installed and configured.
///
/// - Truly fresh install (nothing installed, not declined, no resumed setup,
///   and welcome unseen) → welcome, followed by the official-channels notice.
/// - Official-channels notice unseen (fresh install after welcome, or an
///   existing install launching after upgrading to this release), unless an
///   unpack is already underway → official channels notice.
/// - First run on this phone, set up while the runtime unpacked
///   ([OnboardingPrefs.setupStep]) and not over yet → back to that page; the
///   connection page only while nothing is connected, the waiting page only
///   while the runtime is not there. On a phone with nothing older to upgrade
///   the permission walk ([OnboardingStep.access]) comes with the runtime in
///   place and before the connection, once ([OnboardingPrefs.accessSeen]).
/// - Runtime mid-install → setup, which carries on.
/// - The app runs without the runtime ([OnboardingPrefs.localDeclined]: a
///   remote host instead, or uninstalled) → home.
/// - Runtime outdated or missing → setup (asks 本机 or 远程主机 when nothing
///   older is installed).
/// - Runtime ready but nothing to talk to (no DeepSeek key, no custom provider
///   on the local engine), and the user never chose "稍后设置" → key entry.
/// - Otherwise → home (`null`).
OnboardingStep? initialOnboardingStep({
  required RuntimeStatus status,
  required bool hasApiKey,
  required OnboardingPrefs prefs,
  bool hasCustomProvider = false,
}) {
  final installedCurrent = status.installedVersion != null && status.installedVersion == status.bundledVersion;
  final needsRuntime = switch (status.phase) {
    RuntimePhase.notInstalled || RuntimePhase.installing => true,
    RuntimePhase.error => !installedCurrent,
    _ => false,
  };
  final freshWelcome =
      needsRuntime && !prefs.localDeclined && prefs.setupStep == null && runtimeStepAsks(status) && !prefs.welcomeSeen;
  if (freshWelcome) return OnboardingStep.welcome;
  // if (!prefs.officialChannelsSeen && status.phase != RuntimePhase.installing) {
  //   return OnboardingStep.officialChannels;
  // }
  // Only a first install (nothing older to upgrade) that was not given up for
  // a remote host.
  if (prefs.setupStep case final resume?
      when !prefs.localDeclined && (installedCurrent || status.installedVersion == null)) {
    final connected = hasApiKey || hasCustomProvider || prefs.keySkipped;
    return switch (resume) {
      SetupStep.slim => OnboardingStep.slim,
      SetupStep.appearance => OnboardingStep.appearance,
      SetupStep.access => OnboardingStep.access,
      SetupStep.connect when !connected => OnboardingStep.apiKey,
      _ => needsRuntime ? OnboardingStep.finishing : null,
    };
  }
  if (needsRuntime) {
    // An install that was running when the app went away carries on.
    if (status.phase == RuntimePhase.installing) return OnboardingStep.runtime;
    // Runs without it (also after leaving a failed upgrade for a remote host).
    if (prefs.localDeclined) return null;
    return OnboardingStep.runtime;
  }
  if (!hasApiKey && !hasCustomProvider && !prefs.keySkipped) return OnboardingStep.apiKey;
  return null;
}

/// Whether the setup step asks 本机 or 远程主机 first: nothing to upgrade and
/// no install underway.
// TODO: 临时跳过「想怎么用 空分助手？」选择页，默认走本机安装。恢复时删掉下面一行，取消注释原逻辑
bool runtimeStepAsks(RuntimeStatus status) => false;
// bool runtimeStepAsks(RuntimeStatus status) =>
//     status.installedVersion == null && status.phase != RuntimePhase.installing;

/// App root: waits for settings and the native runtime to report in, then shows
/// onboarding or the home shell, and auto-starts the local engine once per launch
/// (设置 › 引擎 › 打开 App 时自动启动).
class RootGate extends ConsumerStatefulWidget {
  const RootGate({super.key, this.home});

  /// Stands in for [ModeHome] (tests).
  @visibleForTesting
  final Widget? home;

  @override
  ConsumerState<RootGate> createState() => _RootGateState();
}

class _RootGateState extends ConsumerState<RootGate> {
  bool _decided = false;

  /// Published this engine run's diagnostics snapshot (the agent reads it on demand).
  bool _publishedDiagnostics = false;
  bool _launchReady = false;

  /// 启动页的标语动画已经完整播完一轮（减少动画时第一帧后即为真）。
  bool _splashDone = false;
  OnboardingStep? _step;
  bool _autoStartDone = false;
  void Function(UsageOutcome, {UsageOperation? actual})? _setupUsage;

  void _observeSetup(UsageOperation kind) {
    _setupUsage?.call(UsageOutcome.unknown);
    _setupUsage = ref.read(usageStatsProvider.notifier).beginOperation(kind);
  }

  /// The setup step asks 本机 or 远程主机 first ([runtimeStepAsks]).
  bool _chooseRuntime = false;

  /// The host list is open over the setup step.
  bool _pickingRemote = false;

  /// Nothing on this phone to upgrade when the gate made up its mind: a first
  /// install, whose permission walk comes once the runtime is there.
  bool _firstInstall = false;

  /// First run on this phone, setting up while the runtime unpacks.
  bool _beside = false;

  /// The engine was asked to start for it, once.
  bool _besideEngine = false;

  ProviderContainer get _container => ProviderScope.containerOf(context, listen: false);

  /// 标语动画播完：这时才切到软件主界面。
  void _finishSplash() {
    if (_splashDone || !mounted) return;
    setState(() => _splashDone = true);
  }

  void _goTo(OnboardingStep? step) {
    if (!mounted) return;
    if (step == null) {
      _setupUsage?.call(UsageOutcome.ready);
      _setupUsage = null;
    }
    setState(() => _step = step);
  }

  void _afterOfficialChannels() {
    unawaited(_prefs.markOfficialChannelsSeen());
    final settings = ref.read(settingsProvider);
    final status = ref.read(localRuntimeProvider).status;
    final prefs = ref.read(onboardingPrefsProvider).copyWith(officialChannelsSeen: true);
    _chooseRuntime = runtimeStepAsks(status);
    final next = initialOnboardingStep(
      status: status,
      hasApiKey: settings.hasApiKey,
      hasCustomProvider: settings.customProviderIds.isNotEmpty,
      prefs: prefs,
    );
    if (_chooseRuntime && next != null) ref.read(localFootprintProvider);
    if (next == null) {
      ref.read(launchNoticeShownProvider.notifier).set(true);
    }
    _goTo(next);
    if (prefs.setupStep != null) _resumeBeside(prefs.setupStep, status);
  }

  void _afterRuntime() {
    _autoStartDone = true;
    final settings = ref.read(settingsProvider);
    final prefs = ref.read(onboardingPrefsProvider);
    // First run on this phone: 想让 空分助手 帮你做哪些事 and the permissions it
    // takes, once, before the connection (the runtime is in place by now).
    if (_firstInstall && !prefs.localDeclined && !prefs.accessSeen) {
      unawaited(_prefs.setSetupStep(SetupStep.access));
      _goTo(OnboardingStep.access);
      return;
    }
    unawaited(EngineControl.ensureStarted(_container));
    _goTo(settings.hasModelAccess || prefs.keySkipped ? null : OnboardingStep.apiKey);
  }

  void _afterKey() {
    if (_beside) return _finishBeside();
    _startEngineBeside();
    unawaited(_prefs.setSetupStep(null));
    _goTo(null);
  }

  // ── Set up beside the unpack ──

  OnboardingPrefsController get _prefs => ref.read(onboardingPrefsProvider.notifier);

  /// The unpack, through the one entry (a second request is the first one).
  void _startUnpack() {
    // Time left is estimated from the first progress report on.
    ref.read(installEtaProvider);
    unawaited(ref.read(runtimeInstallProvider.notifier).install());
    // Android 13 asks about notifications once the channels exist: now, as the
    // unpack (and its notification) starts, not over a later step.
    unawaited(ref.read(notifyChannelProvider).status().then<void>((_) {}, onError: (_) {}));
  }

  /// The engine for the sign-in (and a custom provider's save), as soon as
  /// the runtime is there.
  void _startEngineBeside() {
    if (_besideEngine) return;
    _besideEngine = true;
    _autoStartDone = true;
    unawaited(EngineControl.ensureStarted(_container));
  }

  /// 「本机」: unpack in the background, set up meanwhile.
  void _chooseLocal() {
    _observeSetup(UsageOperation.onboardingLocal);
    _beside = true;
    // TODO: 临时跳过「要精简一点吗？」页，默认完整模式。恢复时删掉下面两行，改回 slim 步骤
    unawaited(ref.read(slimModeProvider.notifier).set(const {}));
    unawaited(_prefs.setSetupStep(SetupStep.appearance));
    _startUnpack();
    _goTo(OnboardingStep.appearance);
    unawaited(showUsagePrivacyNotice(context, platform: ref.read(operatingSystemProvider)));
  }

  /// Past 要精简一点吗: on with the setup beside the unpack, or home from a
  /// remote host.
  void _afterSlim() {
    if (!_beside) return _goTo(null);
    unawaited(_prefs.setSetupStep(SetupStep.appearance));
    _goTo(OnboardingStep.appearance);
  }

  void _afterAppearance() {
    unawaited(_prefs.setSetupStep(SetupStep.access));
    _goTo(OnboardingStep.access);
  }

  void _afterAccess() {
    unawaited(_prefs.markAccessSeen());
    // Not setting up beside an unpack: the engine gets going now.
    if (!_beside) _startEngineBeside();
    final connected = ref.read(settingsProvider).hasModelAccess || ref.read(onboardingPrefsProvider).keySkipped;
    if (connected) return _finishBeside();
    unawaited(_prefs.setSetupStep(SetupStep.connect));
    _goTo(OnboardingStep.apiKey);
  }

  /// Everything set: home if the runtime is there, else wait for it.
  void _finishBeside() {
    if (ref.read(setupRuntimeProvider) != SetupRuntime.ready) {
      unawaited(_prefs.setSetupStep(SetupStep.finishing));
      _goTo(OnboardingStep.finishing);
      return;
    }
    _startEngineBeside();
    _leaveBeside();
    _goTo(null);
  }

  /// The unpack the waiting page showed is done.
  void _afterFinishing() {
    _startEngineBeside();
    _leaveBeside();
    final settings = ref.read(settingsProvider);
    final prefs = ref.read(onboardingPrefsProvider);
    _goTo(settings.hasModelAccess || prefs.keySkipped ? null : OnboardingStep.apiKey);
  }

  void _leaveBeside() {
    _beside = false;
    unawaited(_prefs.setSetupStep(null));
  }

  /// 「远程主机」: the host list over the setup step. Picking a host there
  /// (it closes itself) finishes first run without the runtime; coming back
  /// without one returns to the choice.
  Future<void> _useRemote() async {
    if (_pickingRemote) return;
    // Picked on first run's choice: 要精简一点吗 follows, as it does for 本机.
    final fromChoice = _chooseRuntime && !_beside && _step == OnboardingStep.runtime;
    _pickingRemote = true;
    _observeSetup(UsageOperation.onboardingRemote);
    try {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RemoteScreen()));
    } finally {
      _pickingRemote = false;
    }
    if (!mounted || ref.read(activeHostProvider).isLocal) {
      _setupUsage?.call(UsageOutcome.cancelled);
      _setupUsage = null;
      return;
    }
    if (_beside) _leaveBeside();
    await ref.read(onboardingPrefsProvider.notifier).setLocalDeclined(true);
    // What installing does on the other path: Android 13 asks about
    // notifications once the channels exist, before the first reply lands.
    unawaited(ref.read(notifyChannelProvider).status().then<void>((_) {}, onError: (_) {}));
    _autoStartDone = true;
    // TODO: 临时跳过「要精简一点吗？」页，默认完整模式
    unawaited(ref.read(slimModeProvider.notifier).set(const {}));
    _goTo(fromChoice ? OnboardingStep.appearance : null);
  }

  /// 「和角色聊天」: 酒馆 talks to the model itself, so it needs neither the
  /// runtime nor a key before the first message (it asks then). The app runs
  /// without the runtime, as on a remote host, until 工作 installs it; every
  /// launch opens in 酒馆 until the person picks another mode.
  void _chooseTavern() {
    _observeSetup(UsageOperation.onboardingTavern);
    if (_beside) _leaveBeside();
    unawaited(ref.read(appModeProvider.notifier).setStartup(AppMode.tavern));
    unawaited(_prefs.setLocalDeclined(true));
    _autoStartDone = true;
    _goTo(null);
  }

  /// Writes the diagnostics snapshot once per engine run, after the frame that saw it.
  /// Widget tests have no rootfs and must not leave diagnostics timeouts behind.
  void _publishDiagnostics() {
    if (_publishedDiagnostics || Platform.environment.containsKey('FLUTTER_TEST')) return;
    _publishedDiagnostics = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(diagnosticsPublisherProvider).publish());
    });
  }

  void _maybeAutoStart() {
    if (_autoStartDone) return;
    _autoStartDone = true;
    final settings = ref.read(settingsProvider);
    if (!settings.autoStartLocal) return;
    final status = ref.read(localRuntimeProvider).status;
    // After repeated crashes with automatic safe mode off, the failure card
    // waits for the user instead of starting again.
    if (EngineControl.startsAtLaunch(status)) {
      unawaited(ref.read(localRuntimeProvider.notifier).start());
    }
  }

  /// Back to first run's set-up-beside-the-unpack after the app went away:
  /// an unpack that died with the process starts again (from scratch, as
  /// Android always does); one that is done gets the engine going.
  void _resumeBeside(SetupStep? saved, RuntimeStatus status) {
    if (saved == null) return;
    _beside = switch (_step) {
      OnboardingStep.slim ||
      OnboardingStep.appearance ||
      OnboardingStep.access ||
      OnboardingStep.apiKey ||
      OnboardingStep.finishing => true,
      _ => false,
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // First run is over (finished while away, or a remote host instead).
      if (!_beside) return unawaited(_prefs.setSetupStep(null));
      switch (setupRuntimeOf(status)) {
        case SetupRuntime.absent:
          _startUnpack();
        case SetupRuntime.ready when _step != OnboardingStep.finishing:
          _startEngineBeside();
        case _:
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(automaticDiagnosticsProvider);
    final settings = ref.watch(settingsProvider);
    final runtime = ref.watch(localRuntimeProvider.select((s) => (status: s.status, loaded: s.loaded)));
    final prefs = ref.watch(onboardingPrefsProvider);
    // Pre-warm the stored UI mode (native / web) alongside settings & runtime
    // so ModeHome does not flash an extra blank AppBackdrop after _Splash.
    final uiModeLoaded = widget.home != null || ref.watch(uiModeProvider.select((m) => m.loaded));
    // The last host comes back while the splash shows, so a phone without
    // the runtime doesn't open on 本机 for a frame before its remote host.
    ref.read(activeHostProvider);

    // "重置运行环境" sends the user back through setup; 「卸载运行环境」
    // (localDeclined) stays home.
    ref.listen(localRuntimeProvider.select((s) => s.status.phase), (prev, next) {
      if (_decided &&
          _step == null &&
          next == RuntimePhase.notInstalled &&
          prev != RuntimePhase.notInstalled &&
          !ref.read(onboardingPrefsProvider).localDeclined) {
        _chooseRuntime = false;
        _goTo(OnboardingStep.runtime);
      }
    });
    // Setting up beside the unpack: the engine starts the moment the runtime
    // is there (the waiting page goes on by itself and starts it then).
    ref.listen(setupRuntimeProvider, (prev, next) {
      if (_beside && next == SetupRuntime.ready && prev != SetupRuntime.ready && _step != OnboardingStep.finishing) {
        _startEngineBeside();
      }
    });
    // Each start of the on-device engine writes the bundled skills (dsh-go-ui,
    // dsh-go-plugin) into its skills folder, while they are still the app's.
    ref.listen(uiSkillAutoInstallProvider, (_, _) {});
    // The rootfs came or went: files read straight from it look again.
    ref.listen(localRuntimeProvider.select((s) => s.status.installedVersion), (prev, next) {
      if (prev != next) ref.invalidate(guestFsProvider);
    });
    // The engine is up: write this run's diagnostics where its agent can read them
    // (dsh-go-support does). A restart publishes the next snapshot.
    ref.listen(localRuntimeProvider.select((s) => s.status.phase), (_, next) {
      if (next == RuntimePhase.running) {
        _publishDiagnostics();
        // The engine forgets the Linux switch and proxy on every start.
        if (ref.read(operatingSystemProvider) == 'ohos') unawaited(ref.read(ohosLinuxProvider.notifier).restore());
      } else {
        _publishedDiagnostics = false;
      }
    });
    if (runtime.status.phase == RuntimePhase.running) _publishDiagnostics();

    final pendingStep = _decided
        ? _step
        : (settings.loaded && runtime.loaded && prefs.loaded
              ? initialOnboardingStep(
                  status: runtime.status,
                  hasApiKey: settings.hasApiKey,
                  hasCustomProvider: settings.customProviderIds.isNotEmpty,
                  prefs: prefs,
                )
              : null);
    final waitingUiMode = pendingStep == null && !uiModeLoaded;
    final loading = !settings.loaded || !runtime.loaded || !prefs.loaded || waitingUiMode;
    final Widget page;
    if (loading) {
      StartupTrace.mark(
        'waiting: settings ${settings.loaded}, engine ${runtime.loaded}, setup ${prefs.loaded}, uiMode $uiModeLoaded',
      );
      page = const SizedBox.shrink();
    } else {
      if (!_decided) {
        _decided = true;
        _step = pendingStep;
        _chooseRuntime = runtimeStepAsks(runtime.status);
        _firstInstall = runtime.status.installedVersion == null && !prefs.localDeclined;
        // The choice shows what installing costs: read it before it opens.
        if (_chooseRuntime && _step != null) ref.read(localFootprintProvider);
        if (_step != OnboardingStep.officialChannels) {
          _resumeBeside(prefs.setupStep, runtime.status);
        }
      }
      if (_step case final step?) {
        page = OnboardingFlow(
          step: step,
          chooseRuntime: _chooseRuntime,
          beside: _beside,
          onLocal: _chooseRuntime ? _chooseLocal : null,
          onTavern: _chooseRuntime ? _chooseTavern : null,
          onSlimDone: _afterSlim,
          onAppearanceDone: _afterAppearance,
          onAccessDone: _afterAccess,
          onFinished: _afterFinishing,
          onRemote: _useRemote,
          onWelcomeDone: () {
            unawaited(ref.read(onboardingPrefsProvider.notifier).markWelcomeSeen());
            _chooseRuntime = runtimeStepAsks(ref.read(localRuntimeProvider).status);
            // final seen = ref.read(onboardingPrefsProvider).officialChannelsSeen;
            // _goTo(seen ? OnboardingStep.runtime : OnboardingStep.officialChannels);
            _goTo(OnboardingStep.runtime);
          },
          onOfficialChannelsDone: _afterOfficialChannels,
          onRuntimeDone: _afterRuntime,
          onKeyDone: _afterKey,
        );
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _maybeAutoStart();
        });
        // The native shell or the web page, by 界面 (ui_mode_state.dart); an
        // install from before usage statistics is told about them there, once.
        page = UsageUpgradeNotice(child: widget.home ?? const ModeHome());
      }
    }
    // 启动页的标语动画完整播完一轮才进入软件；数据还没到时也停在启动页。
    final Widget child = loading || !_splashDone ? _Splash(onDone: _finishSplash) : page;
    if (child is! _Splash && !_launchReady) {
      // 启动画面: the first page is up. The launch screen goes once its motion has played its round.
      _launchReady = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        StartupTrace.mark('first page');
        final launch = LaunchController.active.value;
        if (launch == null) return StartupTrace.finished();
        launch.ready();
      });
    }
    return AnimatedSwitcher(
      duration: AppMotion.of(context, AppMotion.page),
      switchInCurve: AppMotion.enter,
      switchOutCurve: AppMotion.exit,
      child: KeyedSubtree(
        key: ValueKey(child is _Splash ? 'splash' : (_step == null ? 'home' : 'onboarding')),
        child: child,
      ),
    );
  }
}

/// Shown until settings and runtime status arrive and the slogan's motion has played its
/// round. Same colour as the Android launch window; the slogan starts moving on the first frame.
class _Splash extends StatelessWidget {
  const _Splash({required this.onDone});

  /// The slogan's motion has played through once.
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dshSystemOverlay(theme.brightness),
      child: AppBackdrop(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [SplashSlogan(onDone: onDone), const _ResetFinishing()],
          ),
        ),
      ),
    );
  }
}

/// HarmonyOS finishes a reset as the app opens, before the first status: a
/// reinstall can take a while under the slogan.
class _ResetFinishing extends ConsumerWidget {
  const _ResetFinishing();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(operatingSystemProvider) != 'ohos' ||
        ref.watch(localRuntimeProvider.select((s) => s.progress)) == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Text(context.l10n.harmonyResetFinishing, style: Theme.of(context).textTheme.bodySmall),
    );
  }
}

