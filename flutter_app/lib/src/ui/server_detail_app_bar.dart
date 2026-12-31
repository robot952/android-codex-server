import 'package:flutter/material.dart';

import 'theme.dart';

/// Common navigation and refresh controls for the foreground survey pages.
AppBar serverDetailAppBar(
  BuildContext context, {
  required String title,
  required IconData icon,
  required String hostName,
  required bool loading,
  required int intervalSeconds,
  required ValueChanged<int> onIntervalChanged,
  required Future<void> Function() onRefresh,
  required VoidCallback onBack,
  List<int> intervals = const [0, 10, 30, 60],
}) {
  final text = Theme.of(context).textTheme;
  return AppBar(
    leading: BackButton(onPressed: onBack),
    titleSpacing: 0,
    title: Row(
      spacing: 9,
      children: [
        Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: codexBlue.withValues(alpha: .14),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, size: 18, color: codexBlue),
        ),
        Expanded(
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.25,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(title, style: text.titleMedium),
                ),
                Text(
                  hostName,
                  style: text.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
      ],
    ),
    actions: [
      IconButton(
        tooltip: '刷新$title',
        onPressed: loading ? null : onRefresh,
        icon: loading
            ? const SizedBox.square(
                dimension: 19,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.refresh),
      ),
      PopupMenuButton<int>(
        tooltip: '自动刷新',
        icon: Icon(
          Icons.more_vert,
          color: intervalSeconds > 0 ? codexGreen : null,
        ),
        onSelected: onIntervalChanged,
        itemBuilder: (_) => [
          for (final seconds in intervals)
            CheckedPopupMenuItem(
              value: seconds,
              checked: intervalSeconds == seconds,
              child: Text(seconds == 0 ? '手动刷新' : '每 $seconds 秒刷新'),
            ),
        ],
      ),
    ],
  );
}
