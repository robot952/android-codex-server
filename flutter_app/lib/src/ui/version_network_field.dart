import 'package:flutter/material.dart';

import '../agent/remote_version_catalog.dart';

class VersionNetworkField extends StatelessWidget {
  const VersionNetworkField({
    super.key,
    required this.network,
    required this.onChanged,
    this.helperText,
  });

  final VersionNetwork network;
  final ValueChanged<VersionNetwork>? onChanged;
  final String? helperText;

  @override
  Widget build(BuildContext context) {
    final desktop = Theme.of(context).platform == TargetPlatform.windows;
    return DropdownButtonFormField<VersionNetwork>(
      key: const ValueKey('version-network'),
      initialValue: network,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: '获取版本的网络',
        helperText: helperText,
        helperMaxLines: 3,
      ),
      items: [
        for (final (route, label) in [
          (VersionNetwork.server, '服务器直连'),
          (VersionNetwork.serverProxy, '服务器代理'),
          (VersionNetwork.device, desktop ? '本机直连' : '手机直连'),
        ])
          DropdownMenuItem(
            value: route,
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: onChanged == null
          ? null
          : (value) {
              if (value != null && value != network) onChanged!(value);
            },
    );
  }
}
