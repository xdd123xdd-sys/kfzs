// First run on a phone with nothing installed: once the runtime is unpacked,
// 想让 空分助手 帮你做哪些事 and the permissions for it come before the
// connection — once, and again neither on a relaunch of a phone that is over it
// nor on an upgrade.

import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/onboarding_state.dart';
import 'package:dsh_app/ui/onboarding/access_step.dart';
import 'package:dsh_app/ui/onboarding/connect_page.dart';
import 'package:dsh_app/ui/onboarding/runtime_setup_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../access/support.dart';
import 'local_optional_support.dart';
import 'parallel_setup_support.dart';

const _seen = OnboardingPrefs(loaded: true, welcomeSeen: true, officialChannelsSeen: true);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('after the unpack: the permission walk, then 连接 DeepSeek', (tester) async {
    final rig = await pumpGate(tester, overrides: accessOverrides(FakeAccessDriver(offPhone)));
    // The unpack page on its own: no key asked while it runs.
    expect(find.byType(RuntimeSetupPage), findsOneWidget);
    expect(find.byType(AccessStepPage), findsNothing);
    expect(rig.runtime.calls, ['install']);

    rig.runtime.finish();
    await frames(tester, 20);
    expect(find.byType(AccessStepPage), findsOneWidget);
    expect(find.text('想让 空分助手 帮你做哪些事'), findsOneWidget);
    // Killed here, the next launch comes back to it.
    expect(rig.prefs.setupStep, SetupStep.access);

    await tester.tap(find.widgetWithText(TextButton, '跳过'));
    await frames(tester);
    expect(rig.prefs.accessSeen, isTrue);
    expect(rig.prefs.setupStep, SetupStep.connect);
    expect(find.byType(ConnectPage), findsOneWidget);
  });

  testWidgets('the app went away on it: back on it', (tester) async {
    final rig = await pumpGate(
      tester,
      runtime: const LocalRuntimeState(loaded: true, status: stoppedStatus),
      prefs: _seen.copyWith(setupStep: SetupStep.access),
      overrides: accessOverrides(FakeAccessDriver(offPhone)),
    );
    expect(find.byType(AccessStepPage), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '跳过'));
    await frames(tester);
    expect(rig.prefs.accessSeen, isTrue);
    expect(find.byType(ConnectPage), findsOneWidget);
  });

  testWidgets('already walked: the unpack goes on to the connection', (tester) async {
    final rig = await pumpGate(tester, prefs: _seen.copyWith(accessSeen: true));
    rig.runtime.finish();
    await frames(tester, 20);
    expect(find.byType(AccessStepPage), findsNothing);
    expect(find.byType(ConnectPage), findsOneWidget);
  });
}
