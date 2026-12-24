import 'package:dsh_app/ui/launch/splash_slogan.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_harness.dart';

void main() {
  testWidgets('启动页显示「绿色空分 数智未来」，移除动画时停在静止帧并立即播完', (tester) async {
    var done = 0;
    await tester.pumpWidget(
      goldenApp(
        home: Scaffold(body: Center(child: SplashSlogan(onDone: () => done++))),
        brightness: Brightness.light,
      ),
    );
    await tester.pump();
    // 字面 + 辉光两层，逐字各一份。
    expect(find.text('绿'), findsNWidgets(2));
    expect(find.text('未'), findsNWidgets(2));
    // 静止帧：没有扫光层，也没有在排帧。
    expect(find.byType(ShaderMask), findsOneWidget); // 只有字面的渐变
    expect(done, 1);
    await tester.pump(const Duration(seconds: 3));
    expect(done, 1);
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('正常动效下逐字入场、扫光、停留一秒后粒子消散，播完通知', (tester) async {
    var done = 0;
    await tester.pumpWidget(
      goldenApp(
        home: Scaffold(body: Center(child: SplashSlogan(onDone: () => done++))),
        brightness: Brightness.light,
        animations: true,
      ),
    );
    // 粒子采样要跑真实的图像解码，让引擎回调有一点时间。
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump();
    expect(done, 0);
    var sawSweep = false;
    var sawParticles = false;
    var holdTicks = 0;
    for (var i = 0; i < 60 && done == 0; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      final masks = find.byType(ShaderMask).evaluate().length;
      if (masks == 2) sawSweep = true;
      final particles = find.byKey(const ValueKey('splash-particles')).evaluate().isNotEmpty;
      if (particles) {
        sawParticles = true;
      } else if (sawSweep && !sawParticles && masks == 1) {
        holdTicks++;
      }
    }
    expect(sawSweep, isTrue);
    // 扫光之后、粒子消散之前，文字应完整停留约 1 秒。
    expect(holdTicks, greaterThanOrEqualTo(8));
    expect(sawParticles, isTrue);
    expect(done, 1);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('深色主题同样点亮', (tester) async {
    await tester.pumpWidget(
      goldenApp(
        home: const Scaffold(body: Center(child: SplashSlogan())),
        brightness: Brightness.dark,
      ),
    );
    await tester.pump();
    expect(find.text('绿'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
}
