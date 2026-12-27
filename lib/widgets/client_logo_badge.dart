import 'package:flutter/material.dart';

import '../common/agent_platform_id.dart';
import '../common/app_theme.dart';

/// 16px 极简矢量客户端平台微徽标（Antigravity / Cursor / Codex / OpenCode）。
class ClientLogoBadge extends StatelessWidget {
  const ClientLogoBadge({
    super.key,
    required this.platform,
    this.size = 16,
    this.color,
  });

  final AgentPlatformId platform;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final semantic = AppSemanticColors.of(context);
    final resolvedColor = color ?? switch (platform) {
      AgentPlatformId.antigravity => scheme.primary,
      AgentPlatformId.cursor => scheme.onSurface,
      AgentPlatformId.codex => semantic.success,
      AgentPlatformId.openCode => scheme.secondary,
    };

    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _ClientLogoPainter(
            platform: platform,
            color: resolvedColor,
          ),
        ),
      ),
    );
  }
}

class _ClientLogoPainter extends CustomPainter {
  const _ClientLogoPainter({
    required this.platform,
    required this.color,
  });

  final AgentPlatformId platform;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    switch (platform) {
      case AgentPlatformId.antigravity:
        _paintAntigravity(canvas, s);
      case AgentPlatformId.cursor:
        _paintCursor(canvas, s);
      case AgentPlatformId.codex:
        _paintCodex(canvas, s);
      case AgentPlatformId.openCode:
        _paintOpenCode(canvas, s);
    }
  }

  void _paintAntigravity(Canvas canvas, double s) {
    // Stylized Delta / Orbital peak representing Antigravity.
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = s * 0.12
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final path = Path()
      ..moveTo(s * 0.50, s * 0.14)
      ..lineTo(s * 0.84, s * 0.82)
      ..lineTo(s * 0.65, s * 0.82)
      ..lineTo(s * 0.50, s * 0.52)
      ..lineTo(s * 0.35, s * 0.82)
      ..lineTo(s * 0.16, s * 0.82)
      ..close();
    canvas.drawPath(path, stroke);

    final dot = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    canvas.drawCircle(Offset(s * 0.50, s * 0.30), s * 0.065, dot);
  }

  void _paintCursor(Canvas canvas, double s) {
    // Crisp isometric cube + directional cursor plane.
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = s * 0.11
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final hex = Path()
      ..moveTo(s * 0.50, s * 0.12)
      ..lineTo(s * 0.84, s * 0.31)
      ..lineTo(s * 0.84, s * 0.69)
      ..lineTo(s * 0.50, s * 0.88)
      ..lineTo(s * 0.16, s * 0.69)
      ..lineTo(s * 0.16, s * 0.31)
      ..close();
    canvas.drawPath(hex, stroke);

    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final pointer = Path()
      ..moveTo(s * 0.50, s * 0.25)
      ..lineTo(s * 0.74, s * 0.50)
      ..lineTo(s * 0.50, s * 0.75)
      ..lineTo(s * 0.42, s * 0.54)
      ..close();
    canvas.drawPath(pointer, fill);
  }

  void _paintCodex(Canvas canvas, double s) {
    // Rounded terminal badge with crisp >_ glyph.
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = s * 0.115
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final rect = RRect.fromRectAndRadius(
      Rect.fromLTWH(s * 0.12, s * 0.15, s * 0.76, s * 0.70),
      Radius.circular(s * 0.18),
    );
    canvas.drawRRect(rect, stroke);

    final chevron = Path()
      ..moveTo(s * 0.30, s * 0.39)
      ..lineTo(s * 0.46, s * 0.51)
      ..lineTo(s * 0.30, s * 0.63);
    canvas.drawPath(chevron, stroke);

    canvas.drawLine(
      Offset(s * 0.54, s * 0.62),
      Offset(s * 0.70, s * 0.62),
      stroke,
    );
  }

  void _paintOpenCode(Canvas canvas, double s) {
    // Twin nested code frame representing OpenCode.
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = s * 0.115
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final outer = RRect.fromRectAndRadius(
      Rect.fromLTWH(s * 0.14, s * 0.14, s * 0.72, s * 0.72),
      Radius.circular(s * 0.16),
    );
    canvas.drawRRect(outer, stroke);

    final innerFill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final inner = RRect.fromRectAndRadius(
      Rect.fromLTWH(s * 0.34, s * 0.34, s * 0.32, s * 0.32),
      Radius.circular(s * 0.06),
    );
    canvas.drawRRect(inner, innerFill);
  }

  @override
  bool shouldRepaint(covariant _ClientLogoPainter oldDelegate) =>
      oldDelegate.platform != platform || oldDelegate.color != color;
}
