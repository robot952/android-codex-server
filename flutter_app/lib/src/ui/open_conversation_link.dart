import 'package:flutter/material.dart';

import '../app/app_controller.dart';
import '../domain/conversation_deep_link.dart';

Future<void> handleConversationDeepLink(
  BuildContext context,
  AppController controller,
  String rawLink,
) async {
  if (!context.mounted) return;
  final link = ConversationDeepLink.tryParse(rawLink);
  if (link == null) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('无效的会话链接')));
    return;
  }
  await controller.openConversationDeepLink(
    link,
    confirmConnection: (profile) async {
      if (!context.mounted) return false;
      return await showDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: const Text('连接服务器并打开会话？'),
              content: Text('将使用本机已保存的配置连接“${profile.name}”。'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: const Text('连接并打开'),
                ),
              ],
            ),
          ) ??
          false;
    },
  );
}
