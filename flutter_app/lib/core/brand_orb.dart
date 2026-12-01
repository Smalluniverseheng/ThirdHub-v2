// 品牌星球（BrandOrb）—— 开屏 / 登录弹窗 / 未来的引导页共用同一个「3D 商标」。
//
// 为什么抽成独立组件（2026-11-27，4.81.116）：
//   开屏那版星球是写在 splash_page.dart 里的私有类，登录弹窗想用同一套观感只能复制，
//   而复制必然漂移（改一处漏一处）。这里把它做成可配置的公共件：
//     · size  —— 直径（开屏 168、弹窗 72）
//     · anim  —— 是否自转（跟随「开屏动画」设置 / 尊重系统减弱动态效果）
//     · label —— 是否显示球心的商标图（极小尺寸时关掉，避免糊成一团）
//
// 实现取向：**零 3D 引擎**。球体是「圆 + 径向明暗 + 纬线椭圆 + 相位平移的经线 + 高光
// + 倾斜轨道环」，全用 Canvas 画几十条路径。为一个小动效引入 three_dart 会带来
// 十几 MB 体积和 shader 编译等待，与「开屏 1–5 秒就要进主界面」的目标冲突。
library;

import 'dart:math';

import 'package:flutter/material.dart';

class BrandOrb extends StatefulWidget {
  const BrandOrb({
    super.key,
    this.size = 168,
    this.anim = true,
    this.showLogo = true,
    this.period = const Duration(seconds: 14),
  });

  /// 外框边长（球体直径约等于 size 的 84%）。
  final double size;

  /// 是否自转。
  final bool anim;

  /// 球心是否叠商标图。
  final bool showLogo;

  /// 自转一圈的时长。
  final Duration period;

  @override
  State<BrandOrb> createState() => _BrandOrbState();
}

class _BrandOrbState extends State<BrandOrb> with SingleTickerProviderStateMixin {
  late final AnimationController _spin =
      AnimationController(vsync: this, duration: widget.period);

  @override
  void initState() {
    super.initState();
    if (widget.anim) _spin.repeat();
  }

  @override
  void didUpdateWidget(BrandOrb old) {
    super.didUpdateWidget(old);
    // 设置里关掉开屏动画时不该继续耗电：包一层判断而不是直接忽略。
    if (widget.anim && !_spin.isAnimating) {
      _spin.repeat();
    } else if (!widget.anim && _spin.isAnimating) {
      _spin.stop();
    }
  }

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 系统开了「减少动态效果」就只画静态帧：眩晕敏感用户不该被强制转圈。
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final running = widget.anim && !reduce;
    final logo = widget.size * 0.57;

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _spin,
        builder: (_, __) => CustomPaint(
          painter: _OrbPainter(
            t: running ? _spin.value : 0.18,
            base: scheme.primary,
            dark: dark,
          ),
          child: widget.showLogo
              ? Center(
                  child: Container(
                    width: logo,
                    height: logo,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(logo * 0.27),
                      boxShadow: [
                        BoxShadow(
                          color: scheme.primary
                              .withValues(alpha: dark ? 0.45 : 0.28),
                          blurRadius: logo * 0.27,
                          spreadRadius: 2,
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(logo * 0.27),
                      child: Image.asset('assets/branding/logo-96.png',
                          width: logo, height: logo, fit: BoxFit.cover),
                    ),
                  ),
                )
              : null,
        ),
      ),
    );
  }
}

class _OrbPainter extends CustomPainter {
  _OrbPainter({required this.t, required this.base, required this.dark});
  final double t; // 0..1 自转相位
  final Color base;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width * 0.42;

    // ══════════════════════════════════════════════════════════════════
    // 4.81.123：真球体光照重写（用户：「本质还是 2D，只是多了个阴影」）
    //
    // 旧版只有「径向渐变 + 椭圆纬线」→ 读感是**贴图**，因为真实球体有四个
    // 二维贴图永远做不出来的特征：
    //   ① 明暗交界线（terminator）—— 光影翻转的那条硬边；
    //   ② 边缘光（rim light）—— 光绕过球体远侧镶出的一圈亮边；
    //   ③ 接触阴影（contact shadow）—— 球和"地面"之间的暗部，让球浮起来；
    //   ④ 镜面高光（specular）—— 小而亮的点，不是大块柔光。
    // 这四条 + 纬线透视一起，才有"被灯照着的实体"的读感。
    // 全部用渐变/椭圆，没有 blur、没有 3D 引擎，单帧开销可忽略。
    // ══════════════════════════════════════════════════════════════════

    // ① 接触阴影：球体下方一块扁椭圆，靠三次叠画模拟柔边（不用 MaskFilter.blur）
    for (var i = 3; i >= 1; i--) {
      final k = i / 3.0;
      canvas.drawOval(
        Rect.fromCenter(
            center: Offset(c.dx, c.dy + r * 0.92),
            width: r * (1.5 + k * 0.5),
            height: r * (0.20 + k * 0.10)),
        Paint()..color = Colors.black.withValues(alpha: (dark ? 0.22 : 0.10) * k),
      );
    }

    // ② 外层光晕（保留，弱化一档，避免和边缘光抢）
    canvas.drawCircle(
        c, r * 1.08, Paint()..color = base.withValues(alpha: dark ? 0.10 : 0.07));

    // ③ 球体本体：光从左上来，暗部推到右下；stops 在 0.58 附近收紧 → 出现明暗交界
    final body = Paint()
      ..shader = RadialGradient(
        center: const Alignment(-0.42, -0.46),
        radius: 1.18,
        colors: dark
            ? [
                const Color(0xFF4A5A8F),
                base.withValues(alpha: 0.75),
                const Color(0xFF141A2E),
                const Color(0xFF090C14),
              ]
            : [
                Colors.white,
                base.withValues(alpha: 0.62),
                base.withValues(alpha: 0.30),
                base.withValues(alpha: 0.52),
              ],
        stops: const [0.0, 0.42, 0.72, 1.0],
      ).createShader(Rect.fromCircle(center: c, radius: r));
    canvas.drawCircle(c, r, body);

    // ④ 明暗交界带：一条偏向右下的暗弧，压出"背光面"
    canvas.save();
    canvas.clipPath(Path()..addOval(Rect.fromCircle(center: c, radius: r)));
    final term = Paint()
      ..shader = RadialGradient(
        center: const Alignment(0.75, 0.80),
        radius: 0.95,
        colors: [
          (dark ? const Color(0xFF05070D) : base.withValues(alpha: 0.55))
              .withValues(alpha: dark ? 0.95 : 0.30),
          Colors.transparent,
        ],
        stops: const [0.0, 0.85],
      ).createShader(Rect.fromCircle(center: c, radius: r));
    canvas.drawCircle(c, r, term);
    canvas.restore();

    // ⑤ 边缘光：沿球缘一圈亮边，集中在右下（背光侧的"轮廓光"）——
    //    这是真实 3D 渲染最标志性的一笔，纯 2D 渐变做不出来
    canvas.drawCircle(
        c,
        r - 0.8,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..shader = SweepGradient(
            startAngle: -0.4,
            endAngle: pi * 1.5,
            colors: [
              Colors.transparent,
              Colors.white.withValues(alpha: dark ? 0.55 : 0.85),
              base.withValues(alpha: 0.25),
              Colors.transparent,
            ],
            stops: const [0.0, 0.28, 0.55, 1.0],
          ).createShader(Rect.fromCircle(center: c, radius: r)));

    // ⑥ 球缘细描边（压住边界，避免和背景糊在一起）
    canvas.drawCircle(
        c,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.8
          ..color = base.withValues(alpha: dark ? 0.42 : 0.22));

    // ⑦ 纬线 + 经线：越靠近暗部越淡（光照衰减），不是均匀线框
    canvas.save();
    canvas.clipPath(Path()..addOval(Rect.fromCircle(center: c, radius: r)));
    for (var i = -2; i <= 2; i++) {
      if (i == 0) continue;
      final ry = r * (0.20 + 0.17 * i.abs());
      final rect = Rect.fromCenter(
          center: c.translate(0, i * r * 0.205), width: r * 2, height: ry * 2);
      // 下半球的线更暗（背光），上半球更亮
      final lit = i < 0 ? 1.0 : 0.55;
      canvas.drawArc(
          rect,
          0,
          pi * 2,
          false,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8
            ..color = base.withValues(
                alpha: (dark ? 0.26 : 0.17) * lit));
    }
    // 经线：相位平移的竖椭圆。靠近边缘时线更淡（球面朝向侧棱）
    for (var k = 0; k < 6; k++) {
      final phase = (t + k / 6) % 1.0;
      final w = sin(phase * pi * 2).abs() * r * 2;
      if (w < 2) continue;
      final rect =
          Rect.fromCenter(center: c, width: w.clamp(2.0, r * 2), height: r * 2);
      canvas.drawOval(
          rect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.9
            ..color = base.withValues(
                alpha: (dark ? 0.30 : 0.20) * (1 - w / (r * 2.2))));
    }
    canvas.restore();

    // ⑧ 镜面高光：小而集中的点 + 一圈极淡的光晕（塑料/玻璃质感）
    final hi = c.translate(-r * 0.36, -r * 0.42);
    canvas.drawCircle(
        hi,
        r * 0.30,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: dark ? 0.18 : 0.42),
              Colors.transparent
            ],
          ).createShader(Rect.fromCircle(center: hi, radius: r * 0.30)));
    canvas.drawCircle(
        hi,
        r * 0.11,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: dark ? 0.75 : 0.98),
              Colors.white.withValues(alpha: 0),
            ],
          ).createShader(Rect.fromCircle(center: hi, radius: r * 0.11)));

    // ⑨ 底部反弹光：真实球体在暗部底缘会有一层环境反光，避免"死黑"
    final bounce = c.translate(r * 0.12, r * 0.62);
    canvas.save();
    canvas.clipPath(Path()..addOval(Rect.fromCircle(center: c, radius: r - 0.5)));
    canvas.drawCircle(
        bounce,
        r * 0.42,
        Paint()
          ..shader = RadialGradient(
            colors: [
              base.withValues(alpha: dark ? 0.22 : 0.16),
              Colors.transparent
            ],
          ).createShader(Rect.fromCircle(center: bounce, radius: r * 0.42)));
    canvas.restore();

    // ⑩ 倾斜轨道环 + 环上卫星（保留，这是"行星"语义）
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-0.42);
    final orbit = Rect.fromCenter(
        center: Offset.zero, width: r * 2.62, height: r * 0.86);
    canvas.drawOval(
        orbit,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2
          ..color = base.withValues(alpha: dark ? 0.55 : 0.35));
    final ang = t * pi * 2;
    final sx = cos(ang) * orbit.width / 2;
    final sy = sin(ang) * orbit.height / 2;
    // 卫星转到球体后面时画在球后（用透明度近似遮挡），到前面时最亮
    if (sin(ang) >= -0.15) {
      canvas.drawCircle(Offset(sx, sy), 3.2,
          Paint()..color = Colors.white.withValues(alpha: dark ? 0.9 : 0.95));
      canvas.drawCircle(
          Offset(sx, sy), 6.0, Paint()..color = base.withValues(alpha: 0.35));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OrbPainter old) =>
      old.t != t || old.base != base || old.dark != dark;
}
