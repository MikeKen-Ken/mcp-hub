import 'package:flutter/material.dart';

/// 标准化桌面圆角令牌（4 / 6 / 8 / 10 / 12）。
abstract final class AppRadius {
  static const double xs = 4;
  static const double sm = 6;
  static const double md = 8;
  static const double lg = 10;
  static const double xl = 12;
}

/// 等宽字体与等宽数字排版辅助。
abstract final class AppTypography {
  static const monoFontFamily = 'JetBrains Mono';
  static const monoFontFallback = <String>[
    'Cascadia Mono',
    'Consolas',
    'Noto Sans Mono CJK SC',
    'monospace',
  ];

  static const TextStyle mono = TextStyle(
    fontFamily: monoFontFamily,
    fontFamilyFallback: monoFontFallback,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static TextStyle monoOf(
    BuildContext context, {
    double fontSize = 12,
    double height = 1.45,
    FontWeight fontWeight = FontWeight.w400,
    Color? color,
    bool tabular = true,
  }) {
    return TextStyle(
      fontFamily: monoFontFamily,
      fontFamilyFallback: monoFontFallback,
      fontSize: fontSize,
      height: height,
      fontWeight: fontWeight,
      color: color ?? Theme.of(context).colorScheme.onSurface,
      fontFeatures: tabular ? const [FontFeature.tabularFigures()] : null,
    );
  }

  static TextStyle tabularFigures(TextStyle style) =>
      style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
}

/// 语义色板与 Diff 专用色彩 ThemeExtension，均通过 WCAG 2.1 AA 对比度验算。
@immutable
class AppSemanticColors extends ThemeExtension<AppSemanticColors> {
  const AppSemanticColors({
    required this.sidebarBg,
    required this.cardBg,
    required this.subtleBg,
    required this.hairline,
    required this.success,
    required this.successContainer,
    required this.onSuccessContainer,
    required this.warning,
    required this.warningContainer,
    required this.onWarningContainer,
    required this.diffAddBg,
    required this.diffAddGutterBg,
    required this.diffAddText,
    required this.diffDelBg,
    required this.diffDelGutterBg,
    required this.diffDelText,
    required this.diffHunkBg,
    required this.diffHunkText,
    required this.diffEmptyBg,
    required this.diffLineNumber,
  });

  final Color sidebarBg;
  final Color cardBg;
  final Color subtleBg;
  final Color hairline;
  final Color success;
  final Color successContainer;
  final Color onSuccessContainer;
  final Color warning;
  final Color warningContainer;
  final Color onWarningContainer;
  final Color diffAddBg;
  final Color diffAddGutterBg;
  final Color diffAddText;
  final Color diffDelBg;
  final Color diffDelGutterBg;
  final Color diffDelText;
  final Color diffHunkBg;
  final Color diffHunkText;
  final Color diffEmptyBg;
  final Color diffLineNumber;

  static const light = AppSemanticColors(
    sidebarBg: Color(0xFFF1F3F7),
    cardBg: Color(0xFFFFFFFF),
    subtleBg: Color(0xFFF2F4F8),
    hairline: Color(0xFFE2E6EE),
    success: Color(0xFF047857),
    successContainer: Color(0x1F047857),
    onSuccessContainer: Color(0xFF065F46),
    warning: Color(0xFF9A4409),
    warningContainer: Color(0x1F9A4409),
    onWarningContainer: Color(0xFF7C2D12),
    diffAddBg: Color(0xFFE8FBF1),
    diffAddGutterBg: Color(0xFFD1F7E3),
    diffAddText: Color(0xFF14532D),
    diffDelBg: Color(0xFFFDECEC),
    diffDelGutterBg: Color(0xFFFAD4D4),
    diffDelText: Color(0xFF7F1D1D),
    diffHunkBg: Color(0xFFEFF6FF),
    diffHunkText: Color(0xFF1D4ED8),
    diffEmptyBg: Color(0xFFEEF1F6),
    diffLineNumber: Color(0xFF526077),
  );

  static const dark = AppSemanticColors(
    sidebarBg: Color(0xFF12151B),
    cardBg: Color(0xFF161A22),
    subtleBg: Color(0xFF1D222D),
    hairline: Color(0xFF262C38),
    success: Color(0xFF34D399),
    successContainer: Color(0x2934D399),
    onSuccessContainer: Color(0xFF34D399),
    warning: Color(0xFFFBBF24),
    warningContainer: Color(0x29FBBF24),
    onWarningContainer: Color(0xFFFBBF24),
    diffAddBg: Color(0xFF132E24),
    diffAddGutterBg: Color(0xFF173D2E),
    diffAddText: Color(0xFF86EFAC),
    diffDelBg: Color(0xFF35191E),
    diffDelGutterBg: Color(0xFF472128),
    diffDelText: Color(0xFFFCA5A5),
    diffHunkBg: Color(0xFF192434),
    diffHunkText: Color(0xFF93C5FD),
    diffEmptyBg: Color(0xFF141820),
    diffLineNumber: Color(0xFF9AA6BC),
  );

  static AppSemanticColors of(BuildContext context) {
    final ext = Theme.of(context).extension<AppSemanticColors>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  @override
  AppSemanticColors copyWith({
    Color? sidebarBg,
    Color? cardBg,
    Color? subtleBg,
    Color? hairline,
    Color? success,
    Color? successContainer,
    Color? onSuccessContainer,
    Color? warning,
    Color? warningContainer,
    Color? onWarningContainer,
    Color? diffAddBg,
    Color? diffAddGutterBg,
    Color? diffAddText,
    Color? diffDelBg,
    Color? diffDelGutterBg,
    Color? diffDelText,
    Color? diffHunkBg,
    Color? diffHunkText,
    Color? diffEmptyBg,
    Color? diffLineNumber,
  }) {
    return AppSemanticColors(
      sidebarBg: sidebarBg ?? this.sidebarBg,
      cardBg: cardBg ?? this.cardBg,
      subtleBg: subtleBg ?? this.subtleBg,
      hairline: hairline ?? this.hairline,
      success: success ?? this.success,
      successContainer: successContainer ?? this.successContainer,
      onSuccessContainer: onSuccessContainer ?? this.onSuccessContainer,
      warning: warning ?? this.warning,
      warningContainer: warningContainer ?? this.warningContainer,
      onWarningContainer: onWarningContainer ?? this.onWarningContainer,
      diffAddBg: diffAddBg ?? this.diffAddBg,
      diffAddGutterBg: diffAddGutterBg ?? this.diffAddGutterBg,
      diffAddText: diffAddText ?? this.diffAddText,
      diffDelBg: diffDelBg ?? this.diffDelBg,
      diffDelGutterBg: diffDelGutterBg ?? this.diffDelGutterBg,
      diffDelText: diffDelText ?? this.diffDelText,
      diffHunkBg: diffHunkBg ?? this.diffHunkBg,
      diffHunkText: diffHunkText ?? this.diffHunkText,
      diffEmptyBg: diffEmptyBg ?? this.diffEmptyBg,
      diffLineNumber: diffLineNumber ?? this.diffLineNumber,
    );
  }

  @override
  AppSemanticColors lerp(
    covariant ThemeExtension<AppSemanticColors>? other,
    double t,
  ) {
    if (other is! AppSemanticColors) return this;
    return AppSemanticColors(
      sidebarBg: Color.lerp(sidebarBg, other.sidebarBg, t)!,
      cardBg: Color.lerp(cardBg, other.cardBg, t)!,
      subtleBg: Color.lerp(subtleBg, other.subtleBg, t)!,
      hairline: Color.lerp(hairline, other.hairline, t)!,
      success: Color.lerp(success, other.success, t)!,
      successContainer: Color.lerp(successContainer, other.successContainer, t)!,
      onSuccessContainer: Color.lerp(
        onSuccessContainer,
        other.onSuccessContainer,
        t,
      )!,
      warning: Color.lerp(warning, other.warning, t)!,
      warningContainer: Color.lerp(warningContainer, other.warningContainer, t)!,
      onWarningContainer: Color.lerp(
        onWarningContainer,
        other.onWarningContainer,
        t,
      )!,
      diffAddBg: Color.lerp(diffAddBg, other.diffAddBg, t)!,
      diffAddGutterBg: Color.lerp(diffAddGutterBg, other.diffAddGutterBg, t)!,
      diffAddText: Color.lerp(diffAddText, other.diffAddText, t)!,
      diffDelBg: Color.lerp(diffDelBg, other.diffDelBg, t)!,
      diffDelGutterBg: Color.lerp(diffDelGutterBg, other.diffDelGutterBg, t)!,
      diffDelText: Color.lerp(diffDelText, other.diffDelText, t)!,
      diffHunkBg: Color.lerp(diffHunkBg, other.diffHunkBg, t)!,
      diffHunkText: Color.lerp(diffHunkText, other.diffHunkText, t)!,
      diffEmptyBg: Color.lerp(diffEmptyBg, other.diffEmptyBg, t)!,
      diffLineNumber: Color.lerp(diffLineNumber, other.diffLineNumber, t)!,
    );
  }
}

/// Linear / Raycast 风格极简开发者工作台主题系统。
abstract final class AppTheme {
  static const fontFamily = 'Inter';
  static const fontFamilyFallback = <String>[
    'Noto Sans SC',
    'Noto Sans CJK SC',
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'PingFang SC',
    'WenQuanYi Micro Hei',
    'Segoe UI',
    'sans-serif',
  ];

  // Light palette (WCAG 2.1 AA verified)
  static const _lightScaffold = Color(0xFFF7F8FA);
  static const _lightBorder = Color(0xFF8695AA);
  static const _lightPrimary = Color(0xFF0F766E);
  static const _lightOnPrimary = Color(0xFFFFFFFF);
  static const _lightOnPrimaryContainer = Color(0xFF115E59);
  static const _lightOnSurface = Color(0xFF0F172A);
  static const _lightOnVariant = Color(0xFF526077);

  // Dark palette (WCAG 2.1 AA verified)
  static const _darkScaffold = Color(0xFF0D0F12);
  static const _darkBorder = Color(0xFF5E6B84);
  static const _darkPrimary = Color(0xFF2DD4BF);
  static const _darkOnPrimary = Color(0xFF042F2E);
  static const _darkOnPrimaryContainer = Color(0xFF2DD4BF);
  static const _darkOnSurface = Color(0xFFEDF2F7);
  static const _darkOnVariant = Color(0xFF8E9AB0);

  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color sidebarBg(BuildContext context) =>
      AppSemanticColors.of(context).sidebarBg;

  static Color cardBg(BuildContext context) =>
      AppSemanticColors.of(context).cardBg;

  static Color subtleBg(BuildContext context) =>
      AppSemanticColors.of(context).subtleBg;

  static Color hairline(BuildContext context) =>
      AppSemanticColors.of(context).hairline;

  static Color success(BuildContext context) =>
      AppSemanticColors.of(context).success;

  static Color warning(BuildContext context) =>
      AppSemanticColors.of(context).warning;

  /// 危险确认操作按钮统一样式（红底高对比白字 + hover/focus 状态）。
  static ButtonStyle destructiveButtonStyle(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ButtonStyle(
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return scheme.error.withValues(alpha: 0.38);
        }
        if (states.contains(WidgetState.pressed)) {
          return Color.lerp(scheme.error, scheme.onError, 0.14);
        }
        if (states.contains(WidgetState.hovered)) {
          return Color.lerp(scheme.error, scheme.onError, 0.08);
        }
        return scheme.error;
      }),
      foregroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return scheme.onError.withValues(alpha: 0.6);
        }
        return scheme.onError;
      }),
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.focused)) {
          return BorderSide(color: scheme.onSurface, width: 2);
        }
        return BorderSide.none;
      }),
    );
  }

  static ThemeData light() => _build(Brightness.light);

  static ThemeData dark() => _build(Brightness.dark);

  static ThemeData _build(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final semantic = dark ? AppSemanticColors.dark : AppSemanticColors.light;
    final scaffold = dark ? _darkScaffold : _lightScaffold;
    final card = semantic.cardBg;
    final subtle = semantic.subtleBg;
    final hairlineColor = semantic.hairline;
    final border = dark ? _darkBorder : _lightBorder;
    final primary = dark ? _darkPrimary : _lightPrimary;
    final onPrimary = dark ? _darkOnPrimary : _lightOnPrimary;
    final onPrimaryContainer = dark
        ? _darkOnPrimaryContainer
        : _lightOnPrimaryContainer;
    final onSurface = dark ? _darkOnSurface : _lightOnSurface;
    final onVariant = dark ? _darkOnVariant : _lightOnVariant;

    final seedScheme = ColorScheme.fromSeed(
      seedColor: primary,
      brightness: brightness,
    );
    final scheme = seedScheme.copyWith(
      primary: primary,
      onPrimary: onPrimary,
      primaryContainer: primary.withValues(alpha: dark ? 0.16 : 0.12),
      onPrimaryContainer: onPrimaryContainer,
      secondaryContainer: subtle,
      onSecondaryContainer: onSurface,
      surface: card,
      onSurface: onSurface,
      onSurfaceVariant: onVariant,
      surfaceContainerLowest: scaffold,
      surfaceContainerLow: semantic.sidebarBg,
      surfaceContainer: card,
      surfaceContainerHigh: subtle,
      surfaceContainerHighest: subtle,
      outline: border,
      outlineVariant: hairlineColor,
    );

    final base = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scaffold,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      hoverColor: primary.withValues(alpha: 0.06),
      focusColor: primary.withValues(alpha: 0.14),
    );

    final textTheme = _buildTextTheme(base.textTheme, onSurface, onVariant);
    const buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(AppRadius.md)),
    );
    final buttonText = textTheme.labelLarge;

    return base.copyWith(
      extensions: <ThemeExtension<dynamic>>[semantic],
      textTheme: textTheme,
      primaryTextTheme: textTheme,
      appBarTheme: AppBarTheme(
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 52,
        backgroundColor: scaffold,
        foregroundColor: onSurface,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: textTheme.titleLarge?.copyWith(color: onSurface),
        toolbarTextStyle: textTheme.bodyMedium?.copyWith(color: onSurface),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: card,
        surfaceTintColor: Colors.transparent,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: BorderSide(color: hairlineColor),
        ),
      ),
      dividerTheme: DividerThemeData(
        thickness: 1,
        space: 1,
        color: hairlineColor,
      ),
      listTileTheme: ListTileThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        titleTextStyle: textTheme.titleSmall,
        subtitleTextStyle: textTheme.bodySmall?.copyWith(color: onVariant),
        iconColor: onVariant,
        selectedColor: onPrimaryContainer,
        selectedTileColor: scheme.primaryContainer,
      ),
      expansionTileTheme: const ExpansionTileThemeData(
        shape: Border(),
        collapsedShape: Border(),
        tilePadding: EdgeInsets.zero,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          elevation: 0,
          minimumSize: const Size(0, 34),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          shape: buttonShape,
          textStyle: buttonText,
        ).copyWith(
          overlayColor: _buttonOverlay(primary, onSurface),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: onSurface, width: 2);
            }
            return BorderSide.none;
          }),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 34),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          shape: buttonShape,
          side: BorderSide(color: border),
          textStyle: buttonText,
        ).copyWith(
          overlayColor: _buttonOverlay(primary, onSurface),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: primary, width: 2);
            }
            if (states.contains(WidgetState.hovered)) {
              return BorderSide(color: primary.withValues(alpha: 0.7));
            }
            if (states.contains(WidgetState.disabled)) {
              return BorderSide(color: hairlineColor);
            }
            return BorderSide(color: border);
          }),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          shape: buttonShape,
          textStyle: buttonText,
        ).copyWith(
          overlayColor: _buttonOverlay(primary, onSurface),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: primary, width: 2);
            }
            return BorderSide.none;
          }),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          shape: const WidgetStatePropertyAll(buttonShape),
          overlayColor: _buttonOverlay(primary, onSurface),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: primary, width: 2);
            }
            return BorderSide.none;
          }),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          shape: const WidgetStatePropertyAll(buttonShape),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: primary, width: 2);
            }
            return BorderSide(color: border);
          }),
          textStyle: WidgetStatePropertyAll(textTheme.labelMedium),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: subtle,
        selectedColor: scheme.primaryContainer,
        disabledColor: subtle.withValues(alpha: 0.5),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        labelPadding: const EdgeInsets.symmetric(horizontal: 4),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(color: primary, width: 2);
          }
          if (states.contains(WidgetState.selected)) {
            return BorderSide(color: primary.withValues(alpha: 0.45));
          }
          if (states.contains(WidgetState.hovered)) {
            return BorderSide(color: border);
          }
          return BorderSide(color: hairlineColor);
        }),
        labelStyle: textTheme.labelMedium?.copyWith(color: onSurface),
        secondaryLabelStyle: textTheme.labelMedium?.copyWith(
          color: onPrimaryContainer,
        ),
        checkmarkColor: onPrimaryContainer,
        elevation: 0,
        pressElevation: 0,
      ),
      switchTheme: SwitchThemeData(
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.zero,
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return onVariant.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) {
            return onPrimary;
          }
          return onVariant;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return hairlineColor.withValues(alpha: 0.6);
          }
          if (states.contains(WidgetState.selected)) {
            return primary;
          }
          if (states.contains(WidgetState.hovered)) {
            return hairlineColor;
          }
          return subtle;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return primary;
          }
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          return border;
        }),
        trackOutlineWidth: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.focused) ? 2 : 1;
        }),
        overlayColor: _buttonOverlay(primary, onSurface),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.dragged)
              ? 8
              : 6;
        }),
        radius: const Radius.circular(AppRadius.xs),
        thumbVisibility: const WidgetStatePropertyAll(false),
        trackColor: const WidgetStatePropertyAll(Colors.transparent),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.dragged)) {
            return onVariant.withValues(alpha: 0.65);
          }
          return onVariant.withValues(alpha: 0.35);
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        width: 440,
        elevation: 2,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: scheme.onInverseSurface,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          side: BorderSide(color: hairlineColor),
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.xs),
        ),
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(color: primary, width: 2);
          }
          if (states.contains(WidgetState.selected)) {
            return BorderSide.none;
          }
          return BorderSide(color: border, width: 1.5);
        }),
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return onVariant.withValues(alpha: 0.35);
          }
          if (states.contains(WidgetState.selected)) {
            return primary;
          }
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(onPrimary),
        overlayColor: _buttonOverlay(primary, onSurface),
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 4,
        activeTrackColor: primary,
        inactiveTrackColor: hairlineColor,
        thumbColor: primary,
        overlayColor: primary.withValues(alpha: 0.14),
        valueIndicatorColor: primary,
        valueIndicatorTextStyle: textTheme.labelSmall?.copyWith(
          color: onPrimary,
        ),
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: subtle,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: hairlineColor),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: hairlineColor),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: primary, width: 1.6),
        ),
      ),
      dialogTheme: DialogThemeData(
        elevation: 0,
        backgroundColor: card,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.xl),
          side: BorderSide(color: hairlineColor),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: dark ? const Color(0xFF252B37) : const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        textStyle: textTheme.bodySmall?.copyWith(
          color: dark ? _darkOnSurface : _lightOnPrimary,
        ),
      ),
    );
  }

  static WidgetStateProperty<Color?> _buttonOverlay(
    Color primary,
    Color onSurface,
  ) {
    return WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.pressed)) {
        return primary.withValues(alpha: 0.14);
      }
      if (states.contains(WidgetState.focused)) {
        return primary.withValues(alpha: 0.12);
      }
      if (states.contains(WidgetState.hovered)) {
        return onSurface.withValues(alpha: 0.06);
      }
      return null;
    });
  }

  static TextTheme _buildTextTheme(
    TextTheme base,
    Color onSurface,
    Color onVariant,
  ) {
    return base.copyWith(
      headlineSmall: base.headlineSmall?.copyWith(
        fontSize: 22,
        fontWeight: FontWeight.w600,
        height: 1.35,
        letterSpacing: -0.2,
        color: onSurface,
      ),
      titleLarge: base.titleLarge?.copyWith(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        height: 1.35,
        letterSpacing: -0.2,
        color: onSurface,
      ),
      titleMedium: base.titleMedium?.copyWith(
        fontSize: 15,
        fontWeight: FontWeight.w600,
        height: 1.4,
        color: onSurface,
      ),
      titleSmall: base.titleSmall?.copyWith(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        height: 1.4,
        color: onSurface,
      ),
      bodyLarge: base.bodyLarge?.copyWith(
        fontSize: 15,
        fontWeight: FontWeight.w400,
        height: 1.5,
        color: onSurface,
      ),
      bodyMedium: base.bodyMedium?.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w400,
        height: 1.5,
        color: onSurface,
      ),
      bodySmall: base.bodySmall?.copyWith(
        fontSize: 12,
        fontWeight: FontWeight.w400,
        height: 1.45,
        color: onVariant,
      ),
      labelLarge: base.labelLarge?.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w500,
        height: 1.35,
      ),
      labelMedium: base.labelMedium?.copyWith(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        height: 1.35,
      ),
      labelSmall: base.labelSmall?.copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w500,
        height: 1.35,
        color: onVariant,
      ),
    );
  }
}
