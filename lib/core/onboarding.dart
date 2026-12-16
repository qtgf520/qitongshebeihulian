import 'dart:io';

import 'local_store.dart';

/// 首启标记：写在 App 私有目录根下的 `.onboarded` 文件。
///
/// 为什么不引入 shared_preferences 包：
/// 本项目刻意保持依赖极简（只有一个 cupertino_icons），单文件标记完全够用，
/// 也避免为了一次读取去拉一个插件、加一个平台通道。
class Onboarding {
  Onboarding._();

  static File get _marker =>
      File('${LocalStore.instance.sharedDir.parent.path}/.onboarded');

  /// 是否已完成首启引导。
  static Future<bool> isDone() async {
    try {
      return await _marker.exists();
    } catch (_) {
      return false;
    }
  }

  /// 标记首启引导已完成（调用方：权限引导页「进入」按钮）。
  static Future<void> markDone() async {
    try {
      await _marker.writeAsString(DateTime.now().toIso8601String());
    } catch (_) {}
  }

  /// 重置首启标记（调试 / 用户想重看引导时用）。
  static Future<void> reset() async {
    try {
      if (await _marker.exists()) await _marker.delete();
    } catch (_) {}
  }
}