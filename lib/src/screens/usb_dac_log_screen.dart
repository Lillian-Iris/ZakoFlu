import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../services/usb_dac_service.dart';
import '../utils/snackbar_util.dart';
import '../widgets/settings_section.dart';

/// Shows the native USB DAC driver log (connection, stream start, underruns).
class UsbDacLogScreen extends StatefulWidget {
  const UsbDacLogScreen({super.key});

  @override
  State<UsbDacLogScreen> createState() => _UsbDacLogScreenState();
}

class _UsbDacLogScreenState extends State<UsbDacLogScreen> {
  String? _log;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);
    final text = await UsbDacService.instance.readLog();
    if (!mounted) return;
    setState(() {
      _log = text;
      _loading = false;
    });
  }

  Future<void> _clear() async {
    await UsbDacService.instance.clearLog();
    await _load();
    if (!mounted) return;
    SnackBarUtil.showSuccess(context, S.of(context).usbDacLogCleared);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = S.of(context);
    final text = _log?.trim() ?? '';
    return SettingsSubpageScaffold(
      title: l10n.usbDacLogTitle,
      actions: [
        IconButton(
          onPressed: _loading ? null : _load,
          tooltip: l10n.usbDacLogRefresh,
          icon: const Icon(Icons.refresh),
        ),
        IconButton(
          onPressed: _loading || text.isEmpty ? null : _clear,
          tooltip: l10n.usbDacLogClear,
          icon: const Icon(Icons.delete_outline),
        ),
      ],
      body: _loading && _log == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                SettingsSectionCard(
                  child: text.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(l10n.usbDacLogEmpty),
                        )
                      : SelectableText(
                          text,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                          ),
                        ),
                ),
              ],
            ),
    );
  }
}
