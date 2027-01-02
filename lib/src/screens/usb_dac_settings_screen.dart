import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/usb_dac_provider.dart';
import '../services/usb_dac_service.dart';
import 'usb_dac_log_screen.dart';
import '../utils/snackbar_util.dart';
import '../utils/ui_tokens.dart';
import '../widgets/settings_section.dart';

/// Separate settings page for Android USB DAC exclusive output.
///
/// Shows device information, output parameters and the active output chain
/// (system AudioTrack vs. libusb USB Audio Class path).
class UsbDacSettingsScreen extends ConsumerStatefulWidget {
  const UsbDacSettingsScreen({super.key});

  @override
  ConsumerState<UsbDacSettingsScreen> createState() =>
      _UsbDacSettingsScreenState();
}

class _UsbDacSettingsScreenState extends ConsumerState<UsbDacSettingsScreen>
    with WidgetsBindingObserver {
  Timer? _refreshTimer;
  bool _pendingEnableAfterSettings = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ref.read(usbDacProvider).isSupported) {
        ref.read(usbDacProvider.notifier).refresh();
      }
    });
    // Keep the live counters (frames / underruns / errors) fresh while the
    // page is open. Native state only changes on open/close/error, so without
    // polling the frame counter would stay at the value captured when the
    // device was opened.
    _refreshTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted) return;
      final state = ref.read(usbDacProvider);
      if (state.isSupported && (state.enabled || state.opened)) {
        ref.read(usbDacProvider.notifier).refresh();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refreshTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state != AppLifecycleState.resumed || !_pendingEnableAfterSettings) {
      return;
    }
    _pendingEnableAfterSettings = false;
    unawaited(_enableUsbIfPermitted(showDialogIfDenied: false));
  }

  Future<void> _enableUsbIfPermitted({bool showDialogIfDenied = true}) async {
    if (!mounted) return;
    final allowed = await UsbDacService.instance.isBackgroundUnrestricted();
    if (!mounted) return;
    if (!allowed) {
      if (showDialogIfDenied) await _showBackgroundPermissionDialog();
      return;
    }
    final notifier = ref.read(usbDacProvider.notifier);
    final enabled = await notifier.setEnabled(true);
    if (enabled && mounted) {
      SnackBarUtil.showSuccess(context, S.of(context).usbDacBackgroundEnabled);
    }
  }

  Future<void> _showBackgroundPermissionDialog() async {
    final l10n = S.of(context);
    final open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.usbDacBackgroundPermissionTitle),
        content: Text(l10n.usbDacBackgroundPermissionBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(S.of(dialogContext).cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.usbDacBackgroundPermissionOpen),
          ),
        ],
      ),
    );
    if (open != true || !mounted) return;
    _pendingEnableAfterSettings = true;
    await UsbDacService.instance.openBackgroundSettings();
  }

  String _statusLabel(S l10n, UsbDacState usb) {
    if (!usb.isSupported) return l10n.usbDacUnsupported;
    if (!usb.enabled) return l10n.usbDacOff;
    if (usb.error != null && usb.error!.isNotEmpty) return usb.error!;
    if (usb.streaming) return l10n.usbDacStreaming;
    if (usb.opened) return l10n.usbDacReady;
    if (usb.devicePresent) return l10n.usbDacWaitingPermission;
    return l10n.usbDacWaitingDevice;
  }

  String _hexId(int? value) {
    if (value == null) return '';
    return '0x${value.toRadixString(16).padLeft(4, '0').toUpperCase()}';
  }

  String _vendorProduct(UsbDacState usb, UsbDacStatusInfo? info) {
    final vendor = usb.vendorId ?? info?.usbVendorId;
    final product = usb.productId ?? info?.usbProductId;
    if (vendor == null && product == null) return '';
    return '${_hexId(vendor)} / ${_hexId(product)}';
  }

  String _sourceFormat(UsbDacStatusInfo? info) {
    if (info == null || info.sampleRate == null) return '';
    final bits = info.sourceBits != null ? '${info.sourceBits} bit' : '? bit';
    final channels = info.sourceChannels != null
        ? '${info.sourceChannels} ch'
        : '? ch';
    final floatSuffix = info.sourceFloat ? ' (float)' : '';
    return '${info.sampleRate} Hz / $bits / $channels$floatSuffix';
  }

  String _dacFormat(UsbDacStatusInfo? info) {
    if (info == null || info.dacBits == null) return '';
    final channels = info.dacChannels != null
        ? '${info.dacChannels} ch'
        : '? ch';
    return '${info.dacBits} bit / $channels';
  }

  String _chainText(S l10n, UsbDacState usb, UsbDacStatusInfo? info) {
    final error = usb.error ?? '';
    if (!usb.isSupported ||
        !usb.enabled ||
        !usb.opened ||
        !usb.streaming ||
        error.contains('回退') ||
        usb.fatal) {
      return 'ExoPlayer → AudioTrack → ${l10n.usbDacSystemOutput}';
    }
    final source = _sourceFormat(info);
    final dac = _dacFormat(info);
    final uac = info?.uacVersion != null
        ? 'UAC${info!.uacVersion} iso'
        : 'USB Audio';
    final parts = <String>[
      'ExoPlayer',
      if (source.isNotEmpty) source else 'PCM',
      'libusb · $uac',
      if (dac.isNotEmpty) dac else 'DAC',
    ];
    return parts.join(' → ');
  }

  String _outputMode(S l10n, UsbDacState usb) {
    if (!usb.isSupported) return l10n.usbDacUnsupported;
    final error = usb.error ?? '';
    if (error.contains('回退') || usb.fatal) {
      return l10n.usbDacFallbackActive;
    }
    if (usb.enabled && usb.opened && usb.streaming) return l10n.usbDacUsbOutput;
    return l10n.usbDacSystemOutput;
  }

  Future<void> _rescan() async {
    final notifier = ref.read(usbDacProvider.notifier);
    await notifier.refresh();
    if (!mounted) return;
    SnackBarUtil.showInfo(context, S.of(context).usbDacRescanRequested);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = S.of(context);
    final usb = ref.watch(usbDacProvider);
    final notifier = ref.read(usbDacProvider.notifier);
    final info = usb.statusInfo;
    final unknown = l10n.usbDacUnknown;
    final statusLabel = _statusLabel(l10n, usb);
    final deviceName = usb.deviceName.isNotEmpty
        ? usb.deviceName
        : (usb.devicePresent ? unknown : l10n.usbDacNotConnected);
    final vendorProduct = _vendorProduct(usb, info);
    final sourceFormat = _sourceFormat(info);
    final dacFormat = _dacFormat(info);

    return SettingsSubpageScaffold(
      title: l10n.usbDacExclusiveName,
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SettingsInfoCard(
            icon: Icons.warning_amber_rounded,
            iconColor: Theme.of(context).colorScheme.error,
            title: l10n.usbDacExperimentalTitle,
            child: Text(
              l10n.usbDacExperimentalWarning,
              style: const TextStyle(fontSize: 13),
            ),
          ),
          const SizedBox(height: 24),
          SettingsInfoCard(
            icon: usb.streaming ? Icons.graphic_eq : Icons.usb,
            title: statusLabel,
            child: Text(
              usb.error != null && usb.error!.isNotEmpty
                  ? usb.error!
                  : l10n.usbDacExclusiveSubtitle,
              style: const TextStyle(fontSize: 13),
            ),
          ),
          const SizedBox(height: 24),

          Text(
            l10n.usbDacSettingsSectionTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          SettingsSectionCard(
            child: Column(
              children: [
                SettingsSwitchTile(
                  icon: Icons.usb,
                  title: l10n.usbDacExclusiveName,
                  subtitle: l10n.usbDacExclusiveSubtitle,
                  value: usb.enabled,
                  enabled: usb.isSupported,
                  onChanged: usb.isSupported
                      ? (value) async {
                          if (!value) {
                            await notifier.setEnabled(false);
                            return;
                          }
                          await _enableUsbIfPermitted();
                        }
                      : null,
                ),
                const SettingsDivider(),
                SettingsListTile(
                  icon: Icons.refresh,
                  title: l10n.usbDacRefresh,
                  subtitle: l10n.usbDacRefreshSubtitle,
                  enabled: usb.isSupported,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _rescan,
                ),
                const SettingsDivider(),
                SettingsListTile(
                  icon: Icons.article_outlined,
                  title: l10n.usbDacLogTitle,
                  subtitle: l10n.usbDacLogSubtitle,
                  enabled: usb.isSupported,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => const UsbDacLogScreen(),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          Text(
            l10n.usbDacDeviceInfo,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          SettingsSectionCard(
            child: Column(
              children: [
                _InfoRow(label: l10n.usbDacExclusiveName, value: statusLabel),
                const SettingsDivider(),
                _InfoRow(label: l10n.usbDacDeviceName, value: deviceName),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacManufacturer,
                  value: usb.manufacturer.isNotEmpty
                      ? usb.manufacturer
                      : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacDeviceNode,
                  value: usb.devicePath.isNotEmpty ? usb.devicePath : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacVendorProduct,
                  value: vendorProduct.isNotEmpty ? vendorProduct : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacUsbAudioClass,
                  value: info?.uacVersion != null
                      ? 'UAC ${info!.uacVersion}'
                      : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacAltSetting,
                  value: info?.altSetting != null
                      ? '${info!.altSetting}'
                      : unknown,
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          Text(
            l10n.usbDacOutputChain,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          SettingsSectionCard(
            child: Column(
              children: [
                _InfoRow(label: l10n.usbDacDecoder, value: 'Media3 ExoPlayer'),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacOutputMode,
                  value: _outputMode(l10n, usb),
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacPath,
                  value: _chainText(l10n, usb, info),
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacSourceFormat,
                  value: sourceFormat.isNotEmpty ? sourceFormat : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacDacFormat,
                  value: dacFormat.isNotEmpty ? dacFormat : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacFrames,
                  value: info?.frames != null ? '${info!.frames}' : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacUnderruns,
                  value: info?.underruns != null
                      ? '${info!.underruns}'
                      : unknown,
                ),
                const SettingsDivider(),
                _InfoRow(
                  label: l10n.usbDacTransferErrors,
                  value: info?.transferErrors != null
                      ? '${info!.transferErrors}'
                      : unknown,
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          SettingsInfoCard(
            icon: Icons.info_outline,
            title: l10n.usbDacNotes,
            child: Text(
              l10n.usbDacNotesBody,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: UiSpacing.large,
        vertical: 10,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          SelectableText(value, style: const TextStyle(fontSize: 14)),
        ],
      ),
    );
  }
}
