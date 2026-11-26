import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:flutter/material.dart';

/// 任务 / 审片模块的大字号规格（适老化）。
///
/// 只作用于这两个模块，**不改全局主题**——这样一次提交只影响任务页，
/// 出问题可以单独回退，不会连带相册、设备、设置页。
///
/// 依据见 `doc/任务/1125_任务界面UI设计/02_适老化与只动视觉_说明`：
/// 最小字号不低于 13.5，正文 15–16.5，主按钮 52，次按钮 46，可点区域 ≥48。
abstract final class TaskUi {
  // 字号
  static const double pageTitle = 31;
  static const double sectionTitle = 17;
  static const double cardTitle = 19;
  static const double numberLarge = 22;
  static const double body = 16.5;
  static const double bodySmall = 15;
  static const double caption = 13.5;

  // 间距
  static const double gutter = 18;
  static const double sectionGap = 26;
  static const double cardGap = 12;
  static const double cardPadding = 16;
  static const double cardRadius = 20;
  static const double tileRadius = 18;
  static const double rowMinHeight = 70;

  // 触控
  static const double minTouch = 48;
  static const double primaryButtonHeight = 52;
  static const double secondaryButtonHeight = 46;
  static const double buttonRadius = 14;

  // 对比度（比常规更深，户外看得清）
  static const Color bodyInk = Color(0xFF14341E);
  static const Color secondaryInk = Color(0xFF5C5952);
  static const Color tertiaryInk = Color(0xFF6B6760);
  static const Color cardBorder = Color(0xF2CFD6C4); // rgba(207,214,196,.95)

  static const TextStyle sectionLabel = TextStyle(
    fontSize: sectionTitle,
    fontWeight: FontWeight.w800,
    color: AppColors.forestDeep,
  );

  static const TextStyle headline = TextStyle(
    fontSize: cardTitle,
    fontWeight: FontWeight.w800,
    color: AppColors.forestDeep,
  );

  static const TextStyle bodyText = TextStyle(
    fontSize: body,
    color: bodyInk,
    height: 1.45,
  );

  static const TextStyle bodyTextSmall = TextStyle(
    fontSize: bodySmall,
    color: secondaryInk,
    height: 1.45,
  );

  static const TextStyle captionText = TextStyle(
    fontSize: caption,
    color: tertiaryInk,
    height: 1.45,
  );

  static const BoxDecoration cardDecoration = BoxDecoration(
    color: AppColors.surface,
    borderRadius: BorderRadius.all(Radius.circular(cardRadius)),
    border: Border.fromBorderSide(BorderSide(color: cardBorder, width: 1.5)),
    boxShadow: [
      BoxShadow(color: Color(0x0F0E351D), blurRadius: 16, offset: Offset(0, 5)),
    ],
  );
}
