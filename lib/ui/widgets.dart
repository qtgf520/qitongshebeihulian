import 'package:flutter/material.dart';

import '../core/theme.dart';

/// 通用小部件集合（卡片、信息行、状态点、空状态）。
class QtCard extends StatelessWidget {
  const QtCard({super.key, required this.child, this.padding});

  final Widget child;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: padding ?? const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: QtColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: QtColors.border),
      ),
      child: child,
    );
  }
}

/// 键值信息块。
class QtKv extends StatelessWidget {
  const QtKv({
    super.key,
    required this.label,
    required this.value,
    this.valueColor,
    this.monospace = false,
    this.onTap,
  });

  final String label;
  final String value;
  final Color? valueColor;
  final bool monospace;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: QtColors.surfaceAlt,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: const TextStyle(fontSize: 12, color: QtColors.textMuted),
            ),
            const SizedBox(height: 3),
            Text(
              value,
              style: TextStyle(
                fontSize: monospace ? 13 : 15,
                fontWeight: FontWeight.w600,
                color: valueColor ?? QtColors.text,
                fontFamily: monospace ? 'monospace' : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 状态指示点 + 文字。
class QtStatusDot extends StatelessWidget {
  const QtStatusDot({
    super.key,
    required this.online,
    this.label,
  });

  final bool online;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final color = online ? QtColors.success : QtColors.textMuted;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        if (label != null) ...[
          const SizedBox(width: 6),
          Text(
            label!,
            style: TextStyle(fontSize: 12, color: color),
          ),
        ],
      ],
    );
  }
}

/// 区块标题。
class QtSectionTitle extends StatelessWidget {
  const QtSectionTitle(this.text, {super.key, this.trailing});

  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 9),
      child: Row(
        children: [
          Text(
            text,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: QtColors.cyan,
              letterSpacing: 0.4,
            ),
          ),
          const Spacer(),
          if (trailing case final t?) t,
        ],
      ),
    );
  }
}

/// 空状态占位。
class QtEmpty extends StatelessWidget {
  const QtEmpty({super.key, required this.icon, required this.text, this.hint});

  final IconData icon;
  final String text;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 26),
      child: Column(
        children: [
          Icon(icon, size: 34, color: QtColors.border),
          const SizedBox(height: 10),
          Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13, color: QtColors.textMuted),
          ),
          if (hint != null) ...[
            const SizedBox(height: 5),
            Text(
              hint!,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, color: QtColors.border),
            ),
          ],
        ],
      ),
    );
  }
}

/// 统一的确认对话框。
Future<bool> qtConfirm(
  BuildContext context, {
  required String title,
  required String content,
  String okText = '确定',
  bool danger = false,
}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: QtColors.surface,
      title: Text(title, style: const TextStyle(fontSize: 17)),
      content: Text(content, style: const TextStyle(fontSize: 14)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: danger
              ? FilledButton.styleFrom(backgroundColor: QtColors.danger)
              : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(okText),
        ),
      ],
    ),
  );
  return r ?? false;
}

/// 顶部提示条（错误/成功统一）。
void qtToast(BuildContext context, String message, {bool error = false}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: error ? QtColors.danger : QtColors.surfaceAlt,
        duration: const Duration(seconds: 3),
      ),
    );
}