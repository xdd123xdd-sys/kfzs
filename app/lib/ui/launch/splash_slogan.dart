import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme/theme.dart';

/// 启动页标语「绿色空分 数智未来」：逐字弹性落入，随后一道柔光扫过字面，完整呈现后
/// 停留一秒，再自身化成粒子向外飘散。
///
/// 逐字错开：每个字从下方弹落入位（[AppMotion.riseCurve] 只驱动位移与缩放），透明度
/// 单独走单调的 [AppMotion.enter]；落位后扫光一次；停留后沿字面像素采样出的粒子扩散，
/// 字面先淡出、粒子散尽才调用 [onDone]，交接时不会和首页叠字。系统「移除动画」时停在
/// 静止帧并立即调用 [onDone]，不挂计时器，也不驱动任何帧。
class SplashSlogan extends StatefulWidget {
  const SplashSlogan({super.key, this.text = defaultText, this.onDone});

  static const defaultText = '绿色空分 数智未来';

  final String text;

  /// 入场、扫光、停留与粒子消散完整走完一次（减少动画时为静止帧之后）。
  final VoidCallback? onDone;

  @override
  State<SplashSlogan> createState() => _SplashSloganState();
}

/// 消散时的一颗光点：从字面像素出发，向外飘散并淡出。
class _Particle {
  const _Particle({
    required this.origin,
    required this.drift,
    required this.lift,
    required this.delay,
    required this.size,
    required this.color,
  });

  final Offset origin;
  final Offset drift;
  final double lift;
  final double delay;
  final double size;
  final Color color;
}

class _SplashSloganState extends State<SplashSlogan> with SingleTickerProviderStateMixin {
  /// 相邻两字错开的时长。
  static const _stagger = Duration(milliseconds: 55);

  /// 单字淡入的窗口：弹性落位的同时亮起来。
  static const _fade = Duration(milliseconds: 180);

  /// 扫光一次走过的时长、完整呈现后的停留、消散的时长。
  static const _sweep = Duration(milliseconds: 900);
  static const _hold = Duration(milliseconds: 1000);
  static const _dissolve = Duration(milliseconds: 900);

  /// 落体位移（逻辑像素）：起点在下方，弹过零位后轻轻收回。
  static const _drop = 14.0;

  /// 字与字之间补的间距。
  static const _gap = 3.0;

  /// 标语字号（比正文大一号，启动页够醒目）。
  static const _fontSize = 26.0;

  /// 消散粒子数上限。
  static const _particleCount = 320;

  /// 单字弹性落位落定要多久：取弹簧曲线本身的时长。
  late final Duration _in = AppMotion.riseCurve.duration;

  /// 最后一字快要落位时开扫，别和入场抢。
  Duration get _sweepStart {
    final last = _stagger * (widget.text.split('').length - 1);
    final start = last + _in - const Duration(milliseconds: 150);
    return start.isNegative ? Duration.zero : start;
  }

  Duration get _dissolveStart => _sweepStart + _sweep + _hold;

  Duration get _total => _dissolveStart + _dissolve;

  late final AnimationController _play = AnimationController(vsync: this, duration: _total);

  final _rise = AppMotion.riseCurve;
  final _random = math.Random();

  bool? _running;
  bool _done = false;
  bool _static = false;

  TextStyle? _style;
  List<_Particle> _particles = const [];
  bool _sampling = false;

  @override
  void initState() {
    super.initState();
    _play.addStatusListener((status) {
      if (status == AnimationStatus.completed) _finish();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final theme = Theme.of(context);
    final style = AppType.wordmark(size: _fontSize, color: theme.colorScheme.primary).copyWith(letterSpacing: 0);
    if (_style != style) {
      _style = style;
      unawaited(_sampleParticles(style, theme, MediaQuery.textScalerOf(context)));
    }
    final run = !AppMotion.reduced(context);
    if (run == _running) return;
    _running = run;
    if (!run) {
      _static = true;
      _play.stop();
      _play.value = 1;
      _finish();
      return;
    }
    _static = false;
    _play.duration = _total;
    _play.forward(from: 0);
  }

  @override
  void dispose() {
    _play.dispose();
    super.dispose();
  }

  /// 播完一次；[onDone] 等这一帧画完再叫，免得在帧回调里改树。
  void _finish() {
    if (_done) return;
    _done = true;
    final done = widget.onDone;
    if (done == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => done());
  }

  /// 扫光进度：0..1 在扫，null 是还没开扫或已经扫完。
  double? _sweepAt(double t) {
    final now = Duration(microseconds: (t * _total.inMicroseconds).round());
    final elapsed = now - _sweepStart;
    if (elapsed.isNegative || elapsed > _sweep) return null;
    return elapsed.inMicroseconds / _sweep.inMicroseconds;
  }

  /// 消散进度：0 未开始，1 粒子散尽。
  double _dissolveAt(double t) {
    final now = Duration(microseconds: (t * _total.inMicroseconds).round());
    final elapsed = now - _dissolveStart;
    if (elapsed.isNegative) return 0;
    return math.min(1.0, elapsed.inMicroseconds / _dissolve.inMicroseconds);
  }

  ({Color deep, Color mid, Color pale, Color highlight, Color halo, bool dark}) _palette(ThemeData theme) {
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return (
      deep: Color.lerp(scheme.primary, scheme.onSurface, dark ? 0.18 : 0.42)!,
      mid: scheme.primary,
      pale: Color.lerp(scheme.primary, scheme.onSurface, dark ? 0.38 : 0.06)!,
      highlight: dark
          ? Color.lerp(scheme.primary, scheme.onSurface, 0.82)!
          : Color.lerp(scheme.primary, scheme.surface, 0.55)!,
      halo: dark
          ? Color.lerp(scheme.primary, scheme.onSurface, 0.45)!
          : Color.lerp(scheme.primary, scheme.surface, 0.35)!,
      dark: dark,
    );
  }

  /// 把字面画到离屏图里，按像素采样出一批粒子，作为消散的起点。
  Future<void> _sampleParticles(TextStyle style, ThemeData theme, TextScaler scaler) async {
    if (_sampling) return;
    _sampling = true;
    try {
      final palette = _palette(theme);
      final chars = widget.text.split('');
      final faces = <TextPainter>[];
      var width = 0.0;
      var height = 0.0;
      for (final ch in chars) {
        final painter = TextPainter(
          text: TextSpan(text: ch, style: style),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout();
        faces.add(painter);
        width += painter.width;
        height = math.max(height, painter.height);
      }
      width += _gap * (chars.length - 1);
      if (width <= 0 || height <= 0) return;
      // 2x 采样，笔画上的点更密。
      const scale = 2.0;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(scale);
      var x = 0.0;
      for (final painter in faces) {
        painter.paint(canvas, Offset(x, 0));
        x += painter.width + _gap;
        painter.dispose();
      }
      final pxW = (width * scale).ceil();
      final pxH = (height * scale).ceil();
      final image = await recorder.endRecording().toImage(pxW, pxH);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      if (data == null) return;
      final bytes = data.buffer.asUint8List();
      final hits = <Offset>[];
      for (var py = 0; py < pxH; py += 2) {
        for (var px = 0; px < pxW; px += 2) {
          if (bytes[(py * pxW + px) * 4 + 3] > 64) {
            hits.add(Offset(px / scale, py / scale));
          }
        }
      }
      if (hits.isEmpty) return;
      hits.shuffle(_random);
      final count = math.min(_particleCount, hits.length);
      final particles = <_Particle>[];
      for (var i = 0; i < count; i++) {
        final origin = hits[i];
        // 从中心向外扩散，再轻轻上浮。
        final fromCentre = (origin.dx - width / 2) / (width / 2);
        final drift = Offset(
          fromCentre * (8 + _random.nextDouble() * 26) + (_random.nextDouble() - 0.5) * 16,
          (_random.nextDouble() - 0.35) * 18,
        );
        final lift = 18 + _random.nextDouble() * 54;
        final delay = _random.nextDouble() * 0.35;
        final size = 0.9 + _random.nextDouble() * 1.7;
        var color = Color.lerp(palette.deep, palette.pale, (origin.dx / width).clamp(0.0, 1.0))!;
        if (_random.nextDouble() < 0.18) color = palette.highlight;
        particles.add(
          _Particle(origin: origin, drift: drift, lift: lift, delay: delay, size: size, color: color),
        );
      }
      if (!mounted) return;
      setState(() => _particles = List.unmodifiable(particles));
    } catch (_) {
      // 采样失败时退化为字面淡出，不影响后续进入软件。
    } finally {
      _sampling = false;
    }
  }

  Widget _letters(List<String> chars, TextStyle style, double t) {
    final now = t * _total.inMicroseconds;
    final stagger = _stagger.inMicroseconds;
    final enter = _in.inMicroseconds;
    final fade = _fade.inMicroseconds;
    final last = chars.length - 1;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var i = 0; i < chars.length; i++)
          _letter(
            chars[i],
            style,
            trailing: i == last ? 0 : _gap,
            raw: ((now - i * stagger) / enter).clamp(0.0, 1.0),
            fade: enter / fade,
          ),
      ],
    );
  }

  Widget _letter(String ch, TextStyle style, {required double trailing, required double raw, required double fade}) {
    // 位移/缩放走弹簧（允许微小过冲回弹），透明度必须单调，不能吃回弹曲线。
    final spring = _rise.transform(raw);
    final opacity = AppMotion.enter.transform((raw * fade).clamp(0.0, 1.0));
    return Padding(
      padding: EdgeInsets.only(right: trailing),
      child: Opacity(
        opacity: opacity,
        child: Transform.translate(
          offset: Offset(0, (1 - spring) * _drop),
          child: Transform.scale(
            scale: 0.92 + 0.08 * spring,
            alignment: Alignment.center,
            child: Text(ch, style: style),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = _palette(Theme.of(context));
    final style = AppType.wordmark(size: _fontSize, color: palette.mid).copyWith(letterSpacing: 0);
    final glowStyle = style.copyWith(color: palette.halo.withValues(alpha: palette.dark ? 0.55 : 0.42));
    final chars = widget.text.split('');

    return AnimatedBuilder(
      animation: _play,
      builder: (context, _) {
        final t = _play.value;
        final sweep = _sweepAt(t);
        final dissolve = _static ? 0.0 : _dissolveAt(t);
        // 消散前段字面先淡出，粒子接着把字带走；交接时不会留下字迹。
        final faceOpacity = _static ? 1.0 : 1 - Curves.easeIn.transform(math.min(1.0, dissolve / 0.35));
        return RepaintBoundary(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Opacity(
                    opacity: faceOpacity,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        ExcludeSemantics(
                          child: ImageFiltered(
                            imageFilter: ui.ImageFilter.blur(sigmaX: 8, sigmaY: 8, tileMode: ui.TileMode.decal),
                            child: _letters(chars, glowStyle, t),
                          ),
                        ),
                        ShaderMask(
                          blendMode: BlendMode.srcIn,
                          shaderCallback: (rect) => LinearGradient(
                            colors: [palette.deep, palette.mid, palette.pale],
                            stops: const [0, 0.5, 1],
                          ).createShader(rect),
                          child: _letters(chars, style, t),
                        ),
                        if (sweep != null)
                          ShaderMask(
                            blendMode: BlendMode.srcIn,
                            shaderCallback: (rect) {
                              final band = rect.width * 0.42;
                              final left = -band + (rect.width + band) * sweep;
                              return LinearGradient(
                                colors: [
                                  palette.highlight.withValues(alpha: 0),
                                  palette.highlight,
                                  palette.highlight.withValues(alpha: 0),
                                ],
                              ).createShader(Rect.fromLTWH(left, 0, band, rect.height));
                            },
                            child: _letters(chars, style, t),
                          ),
                      ],
                    ),
                  ),
                  if (dissolve > 0 && _particles.isNotEmpty)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          key: const ValueKey('splash-particles'),
                          painter: _DissolvePainter(particles: _particles, progress: dissolve),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 把文字化成光点飘散：每颗按自己的 delay 开始，向外扩散、上浮并渐隐。
class _DissolvePainter extends CustomPainter {
  const _DissolvePainter({required this.particles, required this.progress});

  final List<_Particle> particles;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    for (final particle in particles) {
      final local = math.min(1.0, math.max(0.0, (progress - particle.delay) / (1 - particle.delay)));
      if (local <= 0 || local >= 1) continue;
      final eased = Curves.easeOutCubic.transform(local);
      final position = particle.origin + particle.drift * eased + Offset(0, -particle.lift * eased);
      paint.color = particle.color.withValues(alpha: (1 - local) * (1 - local));
      canvas.drawCircle(position, particle.size * (1 - 0.35 * local), paint);
    }
  }

  @override
  bool shouldRepaint(_DissolvePainter old) => old.progress != progress || old.particles != particles;
}
