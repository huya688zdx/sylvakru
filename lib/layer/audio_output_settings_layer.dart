import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:sylvakru/base/app.dart';
import 'package:sylvakru/base/audio_handler.dart';
import 'package:sylvakru/base/data/setting.dart';
import 'package:sylvakru/base/my_audio_metadata.dart';
import 'package:sylvakru/base/services/color_manager.dart';
import 'package:sylvakru/base/services/interaction.dart';
import 'package:sylvakru/base/services/usb_audio_preferences.dart';
import 'package:sylvakru/base/services/usb_audio_service.dart';
import 'package:sylvakru/base/utils/media_query.dart';
import 'package:sylvakru/base/utils/zoom_page_route.dart';
import 'package:sylvakru/base/widgets/audio_output_panel.dart';
import 'package:sylvakru/base/widgets/my_sheet.dart';
import 'package:sylvakru/base/widgets/my_switch.dart';
import 'package:sylvakru/l10n/generated/app_localizations.dart';
import 'package:sylvakru/landscape_view/title_bar.dart';
import 'package:sylvakru/layer/layers_manager.dart';
import 'package:sylvakru/layer/settings_layer.dart';
import 'package:sylvakru/portrait_view/custom_appbar_leading.dart';

part '../portrait_view/pages/audio_output_settings_page.dart';
part '../landscape_view/panels/audio_output_settings_panel.dart';

final audioOutputVisibleNotifier = ValueNotifier(true);

enum AudioOutputSettingsPageKind {
  overview,
  dsdMode,
  replayGain,
}

void pushBigPictureAudioOutputSettings(
  BuildContext context, {
  AudioOutputSettingsPageKind pageKind = AudioOutputSettingsPageKind.overview,
}) {
  unawaited(
    Navigator.of(context).push<void>(
      ZoomPageRoute(
        builder: (context) => Scaffold(
          backgroundColor: panelColor.value,
          body: AudioOutputSettingsLayer(pageKind: pageKind),
        ),
      ),
    ),
  );
}

String _transportHealthLabel(UsbTransportHealth health, AppLocalizations l10n) {
  return switch (health) {
    UsbTransportHealth.idle => l10n.transportIdle,
    UsbTransportHealth.paused => l10n.transportPaused,
    UsbTransportHealth.stable => l10n.transportStable,
    UsbTransportHealth.low => l10n.transportLow,
    UsbTransportHealth.underrun => l10n.transportUnderrun,
  };
}

Color _transportHealthAccent(UsbTransportHealth health) {
  return switch (health) {
    UsbTransportHealth.stable => const Color(0xFF50D890),
    UsbTransportHealth.low => const Color(0xFFFFB454),
    UsbTransportHealth.underrun => const Color(0xFFFF6B6B),
    UsbTransportHealth.idle ||
    UsbTransportHealth.paused => highlightTextColor.value,
  };
}

class AudioOutputSettingsLayer extends StatefulWidget {
  final AudioOutputSettingsPageKind pageKind;

  const AudioOutputSettingsLayer({
    super.key,
    this.pageKind = AudioOutputSettingsPageKind.overview,
  });

  @override
  State<AudioOutputSettingsLayer> createState() =>
      _AudioOutputSettingsLayerState();
}

class _AudioOutputSettingsLayerState extends State<AudioOutputSettingsLayer> {
  bool _refreshingStatus = false;
  bool _generatingReport = false;

  AppLocalizations get _l10n => AppLocalizations.of(context);

  @override
  Widget build(BuildContext context) {
    if (viewModeNotifier.value == .bigPicture) {
      return panelView(context);
    }
    if (isTooNarrow(context)) {
      return pageView(context);
    }

    return ListenableBuilder(
      listenable: Listenable.merge([
        settingsVisibleNotifier,
        audioOutputVisibleNotifier,
      ]),
      builder: (context, _) {
        // overview 在 audioOutputVisibleNotifier 为真时显示；DSD/回放增益深层页压栈后
        // 该 notifier 置假，overview 隐藏、深层页显示，避免横屏底层残留。
        final visible =
            widget.pageKind == AudioOutputSettingsPageKind.overview
            ? !settingsVisibleNotifier.value && audioOutputVisibleNotifier.value
            : !settingsVisibleNotifier.value &&
                  !audioOutputVisibleNotifier.value;
        return Opacity(opacity: visible ? 1 : 0, child: panelView(context));
      },
    );
  }

  String get _title {
    return switch (widget.pageKind) {
      AudioOutputSettingsPageKind.overview => _l10n.usbOutputSettings,
      AudioOutputSettingsPageKind.dsdMode => _l10n.dsdMode,
      AudioOutputSettingsPageKind.replayGain => _l10n.replayGain,
    };
  }

  Widget _content() {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ValueListenableBuilder(
          valueListenable: mainPageThemeNotifier,
          builder: (context, value, child) {
            return Material(
              color: Colors.transparent,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 120),
                children: [
                  switch (widget.pageKind) {
                    AudioOutputSettingsPageKind.overview => _overview(),
                    AudioOutputSettingsPageKind.dsdMode => _dsdMode(),
                    AudioOutputSettingsPageKind.replayGain => _replayGain(),
                  },
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _overview() {
    final prefs = usbAudioPreferences;
    return ListenableBuilder(
      listenable: Listenable.merge([
        usbAudioStatusNotifier,
        prefs.dsdModeNotifier,
        prefs.performanceModeNotifier,
        prefs.keepAliveInBackgroundNotifier,
      ]),
      builder: (context, _) {
        final status = usbAudioStatusNotifier.value;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _settingsCard(
              children: [
                Column(
                  children: [
                    _formatSummaryTile(),
                    const SizedBox(height: 8),
                    _transportStatus(),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            _settingsCard(
              children: [
                _deviceStatusTile(status),
                if (status.hasConnectedUsbAudioDevice) _mediaVolumeTile(),
              ],
            ),
            const SizedBox(height: 12),
            _settingsCard(
              children: [
                _choiceTile<UsbVolumeControlMode>(
                  icon: Icons.volume_up_rounded,
                  title: _l10n.volumeControl,
                  notifier: prefs.volumeControlModeNotifier,
                  values: UsbVolumeControlMode.values,
                  label: _volumeControlLabel,
                  hint: _l10n.volumeControlDacFallbackHint,
                  footer: _switchTile(
                    title: _l10n.volumeSmoothHandoff,
                    subtitle: _l10n.volumeSmoothHandoffDesc,
                    notifier: prefs.volumeSmoothHandoffNotifier,
                  ),
                  confirmValue: (mode) async {
                    if (mode != UsbVolumeControlMode.raw) return true;
                    return showConfirmDialog(
                      context,
                      _l10n.volumeControlRawConfirm,
                    );
                  },
                ),
                ValueListenableBuilder<ReplayGainMode>(
                  valueListenable: prefs.replayGainModeNotifier,
                  builder: (context, mode, _) {
                    return _navTile(
                      icon: Icons.equalizer_rounded,
                      title: _l10n.replayGain,
                      value: _replayGainLabel(mode),
                      onTap: () {
                        if (viewModeNotifier.value == .bigPicture) {
                          pushBigPictureAudioOutputSettings(
                            context,
                            pageKind: AudioOutputSettingsPageKind.replayGain,
                          );
                          return;
                        }
                        layersManager.pushDetail('settings', 'usb_replay_gain');
                      },
                    );
                  },
                ),
                _choiceTile<UsbBitDepthMode>(
                  icon: Icons.graphic_eq_rounded,
                  title: _l10n.pcmBitDepth,
                  notifier: prefs.bitDepthModeNotifier,
                  values: UsbBitDepthMode.values,
                  label: _bitDepthModeLabel,
                ),
                _navTile(
                  icon: Icons.album_outlined,
                  title: _l10n.dsdMode,
                  value: _dsdModeLabel(prefs.dsdModeNotifier.value),
                  onTap: () {
                    if (viewModeNotifier.value == .bigPicture) {
                      pushBigPictureAudioOutputSettings(
                        context,
                        pageKind: AudioOutputSettingsPageKind.dsdMode,
                      );
                      return;
                    }
                    layersManager.pushDetail('settings', 'usb_dsd_mode');
                  },
                ),
              ],
            ),
            const SizedBox(height: 12),
            _settingsCard(
              children: [
                _expandableTile(
                  icon: Icons.tune_rounded,
                  title: _l10n.transportBuffer,
                  children: [
                    _bufferSlider(
                      title: _l10n.foregroundBuffer,
                      notifier: prefs.foregroundBufferMsNotifier,
                      min: 50,
                      max: 1000,
                      divisions: 19,
                    ),
                    _switchTile(
                      title: _l10n.keepBackgroundActive,
                      notifier: prefs.keepAliveInBackgroundNotifier,
                    ),
                    if (prefs.keepAliveInBackgroundNotifier.value)
                      _bufferSlider(
                        title: _l10n.backgroundBuffer,
                        notifier: prefs.backgroundBufferMsNotifier,
                        min: 50,
                        max: 1000,
                        divisions: 19,
                      ),
                    ListTile(
                      title: Text(_l10n.suggestDisableBatteryOpt),
                      subtitle: Text(_l10n.suggestDisableBatteryOptDesc),
                      trailing: const Icon(Icons.open_in_new_rounded),
                      onTap: openAppSettings,
                    ),
                  ],
                ),
                _expandableTile(
                  icon: Icons.build_outlined,
                  title: _l10n.supportSection,
                  children: [
                    if (status.vendorId != null && status.productId != null)
                      _formatMetricRow(_l10n.usbIdLabel, [_usbIdLabel(status)]),
                    ListTile(
                      title: Text(
                        _generatingReport
                            ? _l10n.generating
                            : _l10n.generateDiagnosticsReport,
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: _generatingReport
                          ? null
                          : _generateDiagnosticsReport,
                    ),
                    ListTile(
                      title: Text(_l10n.importQuirkConfig),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: _showImportQuirkSheet,
                    ),
                  ],
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _expandableTile({
    required IconData icon,
    required String title,
    required List<Widget> children,
  }) {
    return ExpansionTile(
      leading: Icon(icon, size: 21),
      minTileHeight: 52,
      title: Text(title, style: const TextStyle(fontSize: 15)),
      iconColor: iconColor.value,
      collapsedIconColor: iconColor.value,
      textColor: textColor.value,
      collapsedTextColor: textColor.value,
      shape: const Border(),
      collapsedShape: const Border(),
      children: children,
    );
  }

  Widget _deviceStatusTile(UsbAudioStatus status) {
    return ValueListenableBuilder<UsbExclusivePlaybackState>(
      valueListenable: usbExclusivePlaybackStateNotifier,
      builder: (context, exclusive, _) {
        final connected = exclusive.active || status.hasConnectedUsbAudioDevice;
        final name = {
          status.manufacturerName?.trim(),
          status.productName?.trim(),
        }.whereType<String>().where((part) => part.isNotEmpty).join(' ');
        final device = name.isNotEmpty ? name : _activeUsbDevice(status)?.name;
        final subtitle = !connected
            ? _l10n.notConnected
            : exclusive.active
            ? _l10n.exclusivePlayback
            : device ?? _l10n.connected;
        return ListTile(
          leading: const Icon(Icons.usb_rounded, size: 22),
          title: Text(
            _l10n.usbExclusiveMode,
            style: const TextStyle(fontSize: 15),
          ),
          subtitle: Text(
            subtitle,
            style: TextStyle(
              fontSize: 13,
              color: textColor.value.withAlpha(168),
            ),
          ),
          trailing: SizedBox(
            width: 45,
            child: MySwitch(
              valueNotifier: usbAudioPreferences.performanceModeNotifier,
              onToggleCallBack: setting.save,
            ),
          ),
        );
      },
    );
  }

  Widget _formatHeading(String device, String mode) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 4, 0),
      child: Row(
        children: [
          CircleAvatar(
            radius: 19,
            backgroundColor: buttonColor.value,
            foregroundColor: iconColor.value,
            child: const Icon(Icons.graphic_eq_rounded, size: 21),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device,
                  style: TextStyle(
                    color: highlightTextColor.value,
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  mode,
                  style: TextStyle(
                    color: textColor.value.withAlpha(168),
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: _l10n.refreshUsbStatus,
            onPressed: _refreshingStatus ? null : _refreshStatus,
            icon: _refreshingStatus
                ? SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: iconColor.value,
                    ),
                  )
                : const Icon(Icons.refresh_rounded, size: 21),
          ),
        ],
      ),
    );
  }

  Widget _transportStatus() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        usbExclusivePlaybackStateNotifier,
        usbTransportTelemetryNotifier,
      ]),
      builder: (context, _) {
        final exclusive = usbExclusivePlaybackStateNotifier.value;
        final telemetry = usbTransportTelemetryNotifier.value;
        final targetMs = telemetry.targetBuffer?.inMilliseconds ?? 0;
        if (!exclusive.active ||
            !telemetry.active ||
            targetMs <= 0 ||
            (telemetry.isoPacketCount == 0 &&
                telemetry.bufferLevel == Duration.zero &&
                !exclusive.buffering)) {
          return const SizedBox.shrink();
        }
        final levelMs = telemetry.bufferLevel.inMilliseconds;
        final minimumMs = telemetry.minimumBufferLevel?.inMilliseconds;
        final progress = levelMs.clamp(0, targetMs) / targetMs;
        final buffering = exclusive.playing && exclusive.buffering;
        final health = telemetry.health(
          playing: exclusive.playing,
          targetMs: targetMs,
        );
        final accent = buffering
            ? highlightTextColor.value
            : _transportHealthAccent(health);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: Text(_l10n.transportStatus)),
                  Text(
                    buffering
                        ? _l10n.usbStreamingBuffering
                        : _transportHealthLabel(health, _l10n),
                    style: TextStyle(color: accent),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: progress,
                color: accent,
                backgroundColor: textColor.value.withAlpha(28),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  Text('${_l10n.bufferLevel} $levelMs ms'),
                  Text(_l10n.targetMs(targetMs)),
                  Text(
                    minimumMs != null
                        ? _l10n.minimumMs(minimumMs)
                        : _l10n.minimumNone,
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _dsdMode() {
    final prefs = usbAudioPreferences;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionTitle(_l10n.dsdOutputStrategy),
        _settingsCard(
          children: [
            for (final mode in UsbDsdMode.values)
              ValueListenableBuilder<UsbDsdMode>(
                valueListenable: prefs.dsdModeNotifier,
                builder: (context, selectedMode, _) {
                  return _radioTile<UsbDsdMode>(
                    title: _dsdModeLabel(mode),
                    subtitle: _dsdModeHint(mode),
                    value: mode,
                    groupValue: selectedMode,
                    onTap: () {
                      prefs.dsdModeNotifier.value = mode;
                      setting.save();
                    },
                  );
                },
              ),
          ],
        ),
        ValueListenableBuilder<UsbDsdMode>(
          valueListenable: prefs.dsdModeNotifier,
          builder: (context, mode, _) {
            if (mode != UsbDsdMode.pcm) return const SizedBox.shrink();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 18),
                _sectionTitle(_l10n.dsdToPcmRates),
                _settingsCard(
                  children: [
                    _dsdPcmRateTile('DSD64', prefs.dsd64PcmRateNotifier),
                    _dsdPcmRateTile('DSD128', prefs.dsd128PcmRateNotifier),
                    _dsdPcmRateTile('DSD256', prefs.dsd256PcmRateNotifier),
                    _dsdPcmRateTile('DSD512', prefs.dsd512PcmRateNotifier),
                  ],
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 18),
        _settingsCard(
          children: [
            ValueListenableBuilder<UsbExclusivePlaybackState>(
              valueListenable: usbExclusivePlaybackStateNotifier,
              builder: (context, exclusive, _) {
                final available =
                    exclusive.active &&
                    exclusive.bitDepth == 1 &&
                    exclusive.hardwareVolumeActive &&
                    canAdjustUsbVolume(exclusive) &&
                    !exclusive.hardwareVolumeFrozen;
                return _choiceTile<int>(
                  title: _l10n.dsdGainCompensation,
                  subtitle: available
                      ? _l10n.dsdGainCompensationAvailable
                      : _l10n.dsdGainCompensationUnavailable,
                  hint: _l10n.dsdGainCompensationDesc,
                  notifier: prefs.dsdGainCompensationNotifier,
                  values: const [-12, -9, -6, -3, 0, 3, 6],
                  label: (value) => '$value dB',
                );
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _replayGain() {
    final prefs = usbAudioPreferences;
    return ValueListenableBuilder<ReplayGainMode>(
      valueListenable: prefs.replayGainModeNotifier,
      builder: (context, selectedMode, _) {
        return _settingsCard(
          children: [
            for (final mode in ReplayGainMode.values)
              _radioTile<ReplayGainMode>(
                title: _replayGainLabel(mode),
                subtitle: _replayGainHint(mode),
                value: mode,
                groupValue: selectedMode,
                onTap: () {
                  prefs.replayGainModeNotifier.value = mode;
                  setting.save();
                },
              ),
            if (selectedMode != ReplayGainMode.off)
              _choiceTile<int>(
                title: _l10n.replayGainFallback,
                hint: _l10n.replayGainFallbackDesc,
                notifier: prefs.replayGainFallbackDbNotifier,
                values: UsbAudioPreferences.replayGainFallbackDbOptions,
                label: (value) => '$value dB',
              ),
          ],
        );
      },
    );
  }

  Widget _dsdPcmRateTile(String title, ValueNotifier<int> notifier) {
    return _choiceTile<int>(
      title: title,
      notifier: notifier,
      values: UsbAudioPreferences.sampleRates,
      label: (value) => '${formatSampleRate(value, _l10n)} PCM',
    );
  }

  Widget _settingsCard({required List<Widget> children}) {
    // 用同色同圆角的 Material 承载，让内部 ListTile 的水波纹画在卡片本身上，
    // 避免带色 DecoratedBox 盖住 ink 触发框架断言。
    return Material(
      color: menuColor.value,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (var index = 0; index < children.length; index++) ...[
            children[index],
            if (index != children.length - 1) _divider(),
          ],
        ],
      ),
    );
  }

  Widget _sectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          title,
          style: TextStyle(
            color: textColor.value.withAlpha(150),
            fontSize: 13,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }

  Widget _switchTile({
    required String title,
    String? subtitle,
    required ValueNotifier<bool> notifier,
  }) {
    return ListTile(
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      trailing: SizedBox(
        width: 50,
        child: MySwitch(
          valueNotifier: notifier,
          onToggleCallBack: setting.save,
        ),
      ),
    );
  }

  Widget _navTile({
    IconData? icon,
    required String title,
    String? subtitle,
    required String value,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: icon == null ? null : Icon(icon, size: 21),
      minTileHeight: 52,
      title: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10,
        children: [
          Text(title, style: const TextStyle(fontSize: 15)),
          Text(
            value,
            style: TextStyle(
              color: textColor.value.withAlpha(170),
              fontSize: 14,
            ),
          ),
        ],
      ),
      subtitle: subtitle == null ? null : Text(subtitle),
      trailing: Icon(
        Icons.chevron_right_rounded,
        size: 19,
        color: iconColor.value.withAlpha(135),
      ),
      onTap: onTap,
    );
  }

  Widget _formatSummaryTile() {
    return ValueListenableBuilder<MyAudioMetadata?>(
      valueListenable: currentSongNotifier,
      builder: (context, song, _) {
        return ValueListenableBuilder<UsbExclusivePlaybackState>(
          valueListenable: usbExclusivePlaybackStateNotifier,
          builder: (context, exclusive, _) {
            if (!exclusive.active) {
              return SharedAudioOutputBuilder(
                active:
                    viewModeNotifier.value == .bigPicture ||
                    isTooNarrow(context) ||
                    (!settingsVisibleNotifier.value &&
                        audioOutputVisibleNotifier.value),
                builder: (context, playback, outputInfo) {
                  final source = outputInfo['source'] is Map
                      ? (outputInfo['source'] as Map).cast<String, Object?>()
                      : const <String, Object?>{};
                  final sourceSampleRate = source['sampleRate'] is num
                      ? (source['sampleRate'] as num).toInt()
                      : song?.samplerate;
                  final sourceChannels = source['channels'] is num
                      ? (source['channels'] as num).toInt()
                      : null;
                  final sourceBits = source['validBits'] is num
                      ? (source['validBits'] as num).toInt()
                      : null;
                  final output = sharedPlayerFormat(playback, _l10n);
                  final outputChannels = int.tryParse(
                    '${playback['audio-out-params/channel-count']}',
                  );
                  final channels =
                      sourceChannels != null || outputChannels != null;
                  final device = formatSharedOutputDevice(outputInfo, _l10n);
                  return Column(
                    children: [
                      _formatHeading(
                        device == _l10n.outputNotMeasured
                            ? _l10n.outputFormat
                            : device,
                        _l10n.sharedOutputMode,
                      ),
                      const SizedBox(height: 6),
                      _divider(),
                      const SizedBox(height: 4),
                      if (song != null)
                        _formatMetricRow(_l10n.sourceFile, [
                          _sourceFormatLabel(song),
                          sourceSampleRate != null && sourceSampleRate > 0
                              ? formatSampleRate(sourceSampleRate, _l10n)
                              : '—',
                          song.isDsd
                              ? '1-bit'
                              : (sourceBits ?? 0) > 0
                              ? '$sourceBits-bit'
                              : '—',
                          if (channels)
                            sourceChannels == null ? '—' : '$sourceChannels ch',
                        ]),
                      _formatMetricRow(
                        _l10n.playerOutput,
                        output == null
                            ? [formatSharedPlayerOutput(playback, _l10n)]
                            : [
                                'PCM',
                                output.rate,
                                output.depth,
                                if (channels)
                                  outputChannels == null
                                      ? '—'
                                      : '$outputChannels ch',
                              ],
                      ),
                    ],
                  );
                },
              );
            }
            // 引擎上报 DSD 源速率，每个 DoP 帧承载 16 位 DSD 数据和 8 位标记。
            final dop = exclusive.format?.contains('(DoP)') == true;
            final native = exclusive.format?.contains('(Native)') == true;
            final rate = exclusive.sampleRate;
            final sourceRate = dop || native ? rate : song?.samplerate ?? rate;
            final sourceDepth = exclusive.sourceBitDepth;
            final outputDepth = dop
                ? 24
                : native
                ? 1
                : exclusive.usbBitDepth;
            return Column(
              children: [
                _formatHeading(
                  formatOutputDeviceName(usbAudioStatusNotifier.value, _l10n),
                  _l10n.usbExclusive,
                ),
                const SizedBox(height: 6),
                _divider(),
                const SizedBox(height: 4),
                _formatMetricRow(_l10n.sourceFile, [
                  _sourceFormatLabel(song),
                  formatSampleRate(sourceRate, _l10n),
                  (sourceDepth ?? 0) > 0 ? '$sourceDepth-bit' : '—',
                ]),
                _formatMetricRow(_l10n.dacEndpoint, [
                  native
                      ? 'Native'
                      : dop
                      ? 'DoP'
                      : 'PCM',
                  formatSampleRate(
                    dop && rate != null ? rate ~/ 16 : rate,
                    _l10n,
                  ),
                  (outputDepth ?? 0) > 0 ? '$outputDepth-bit' : '—',
                ]),
              ],
            );
          },
        );
      },
    );
  }

  Widget _formatMetricRow(String label, List<String> values) {
    final title = Text(
      label,
      style: TextStyle(color: textColor.value.withAlpha(170), fontSize: 13),
    );
    final fields = Row(
      children: [
        for (var i = 0; i < values.length; i++)
          Expanded(
            flex: const [16, 24, 20, 13][i],
            child: Text(
              values[i],
              textAlign: TextAlign.end,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (values.length > 1 &&
              constraints.maxWidth <
                  MediaQuery.textScalerOf(context).scale(305)) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [title, const SizedBox(height: 4), fields],
            );
          }
          return Row(
            children: [
              Expanded(flex: 27, child: title),
              Expanded(flex: 73, child: fields),
            ],
          );
        },
      ),
    );
  }

  Widget _mediaVolumeTile() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        usbAudioStatusNotifier,
        usbExclusiveVolumeNotifier,
        usbExclusivePlaybackStateNotifier,
        usbAudioPreferences.volumeControlModeNotifier,
      ]),
      builder: (context, _) {
        final volume = usbExclusiveVolumeNotifier.value;
        final exclusive = usbExclusivePlaybackStateNotifier.value;
        final enabled = exclusive.active
            ? canAdjustUsbVolume(exclusive) && !exclusive.hardwareVolumeFrozen
            : usbAudioStatusNotifier.value.hasConnectedUsbAudioDevice &&
                  usbAudioPreferences.volumeControlModeNotifier.value !=
                      UsbVolumeControlMode.raw;
        final percent = (volume.clamp(0.0, 1.0) * 100).round();
        final sliderValue = volume.clamp(0.0, 1.0);
        return Opacity(
          opacity: enabled ? 1 : 0.45,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _l10n.mediaVolume,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    Text(
                      enabled ? '$percent%' : _l10n.unavailable,
                      style: TextStyle(
                        color: textColor.value.withAlpha(180),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                SliderTheme(
                  data: _sliderThemeData(context),
                  child: Slider(
                    value: sliderValue,
                    min: 0,
                    max: 1,
                    divisions: 100,
                    label: '$percent%',
                    onChanged: enabled ? _setUsbExclusiveVolumeIfReady : null,
                    onChangeEnd: enabled ? (_) => setting.save() : null,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _setUsbExclusiveVolumeIfReady(double volume) {
    try {
      audioHandler.setUsbExclusiveVolume(volume);
    } on Error catch (error) {
      if (!error.toString().contains('LateInitializationError')) rethrow;
    }
  }

  Widget _bufferSlider({
    required String title,
    required ValueNotifier<int> notifier,
    required double min,
    required double max,
    required int divisions,
  }) {
    return ValueListenableBuilder<int>(
      valueListenable: notifier,
      builder: (context, value, _) {
        final sliderValue = value.toDouble().clamp(min, max);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                  Text(
                    '${sliderValue.round()} ms',
                    style: TextStyle(
                      color: textColor.value.withAlpha(180),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              SliderTheme(
                data: _sliderThemeData(context),
                child: Slider(
                  value: sliderValue,
                  min: min,
                  max: max,
                  divisions: divisions,
                  label: '${sliderValue.round()} ms',
                  onChanged: (next) {
                    final rounded = next.round();
                    notifier.value = rounded;
                    final background = _usesBackgroundExclusiveBuffer();
                    final activeBuffer = background
                        ? usbAudioPreferences.backgroundBufferMsNotifier
                        : usbAudioPreferences.foregroundBufferMsNotifier;
                    if (notifier == activeBuffer &&
                        usbExclusivePlaybackStateNotifier.value.active) {
                      unawaited(
                        usbAudioService.setExclusiveTargetBufferMs(rounded),
                      );
                    }
                  },
                  onChangeEnd: (_) => setting.save(),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  SliderThemeData _sliderThemeData(BuildContext context) {
    final accent = iconColor.value;
    return SliderTheme.of(context).copyWith(
      activeTrackColor: accent,
      inactiveTrackColor: accent.withAlpha(40),
      thumbColor: accent,
      overlayColor: accent.withAlpha(30),
      valueIndicatorColor: accent,
      valueIndicatorTextStyle: TextStyle(color: menuColor.value),
    );
  }

  Widget _radioTile<T>({
    required String title,
    String? subtitle,
    required T value,
    required T? groupValue,
    required VoidCallback onTap,
  }) {
    return ListTile(
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      trailing: groupValue == value
          ? Icon(Icons.check_rounded, color: highlightTextColor.value)
          : Icon(Icons.circle_outlined, color: textColor.value.withAlpha(120)),
      onTap: onTap,
    );
  }

  Widget _choiceTile<T>({
    IconData? icon,
    String? subtitle,
    String? hint,
    Widget? footer,
    required String title,
    required ValueNotifier<T> notifier,
    required List<T> values,
    required String Function(T value) label,
    Future<bool> Function(T value)? confirmValue,
  }) {
    return ValueListenableBuilder<T>(
      valueListenable: notifier,
      builder: (context, value, _) {
        return _navTile(
          icon: icon,
          title: title,
          subtitle: subtitle,
          value: label(value),
          onTap: () => _showChoiceSheet<T>(
            title: title,
            notifier: notifier,
            values: values,
            label: label,
            hint: hint,
            footer: footer,
            confirmValue: confirmValue,
          ),
        );
      },
    );
  }

  void _showChoiceSheet<T>({
    String? hint,
    Widget? footer,
    required String title,
    required ValueNotifier<T> notifier,
    required List<T> values,
    required String Function(T value) label,
    Future<bool> Function(T value)? confirmValue,
  }) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return MySheet(
          ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 18),
            children: [
              ListTile(
                title: Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
                subtitle: hint == null ? null : Text(hint),
              ),
              for (final value in values)
                ValueListenableBuilder<T>(
                  valueListenable: notifier,
                  builder: (context, currentValue, _) {
                    return ListTile(
                      title: Text(label(value)),
                      trailing: currentValue == value
                          ? Icon(
                              Icons.check_rounded,
                              color: highlightTextColor.value,
                            )
                          : null,
                      onTap: () async {
                        if (confirmValue != null &&
                            value != notifier.value &&
                            !await confirmValue(value)) {
                          return;
                        }
                        notifier.value = value;
                        setting.save();
                        if (context.mounted) {
                          Navigator.pop(context);
                        }
                      },
                    );
                  },
                ),
              if (footer != null) ...[_divider(), footer],
            ],
          ),
        );
      },
    );
  }

  Widget _divider() {
    return Divider(
      height: 1,
      indent: 16,
      endIndent: 16,
      color: textColor.value.withAlpha(22),
    );
  }

  bool _usesBackgroundExclusiveBuffer() {
    if (!usbAudioPreferences.keepAliveInBackgroundNotifier.value) {
      return false;
    }
    return switch (WidgetsBinding.instance.lifecycleState) {
      AppLifecycleState.resumed || null => false,
      AppLifecycleState.inactive ||
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => true,
    };
  }

  Future<void> _refreshStatus() async {
    setState(() {
      _refreshingStatus = true;
    });
    await usbAudioService.refreshStatus();
    if (!mounted) return;
    setState(() {
      _refreshingStatus = false;
    });
  }

  Future<void> _generateDiagnosticsReport() async {
    setState(() {
      _generatingReport = true;
    });

    String report;
    try {
      report = await usbAudioService.getDiagnosticsReport(
        sharedPlayback: await audioHandler.collectSharedAudioDiagnostics(),
      );
    } catch (error) {
      report = 'Sylvakru USB Diagnostics Report v1\n\nGeneration failed: $error';
    }

    if (!mounted) return;
    setState(() {
      _generatingReport = false;
    });
    _showDiagnosticsReportSheet(report);
  }

  void _showDiagnosticsReportSheet(String report) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      builder: (sheetContext) {
        return MySheet(
          height: MediaQuery.heightOf(sheetContext) * 0.85,
          Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
                child: Text(
                  _l10n.usbDiagnosticsReport,
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  _l10n.usbDiagnosticsReportPrivacy,
                  style: TextStyle(
                    color: textColor.value.withAlpha(150),
                    fontSize: 12,
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: textColor.value.withAlpha(12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(12),
                      child: SelectableText(
                        report,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _copyReport(report),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: textColor.value,
                          side: BorderSide(color: textColor.value.withAlpha(60)),
                        ),
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        label: Text(_l10n.copyToClipboard),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => _exportReport(report),
                        style: FilledButton.styleFrom(
                          backgroundColor: highlightTextColor.value,
                          foregroundColor: menuColor.value,
                        ),
                        icon: const Icon(Icons.save_alt_rounded, size: 18),
                        label: Text(_l10n.exportToFile),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showImportQuirkSheet() {
    final controller = TextEditingController();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      builder: (sheetContext) {
        return MySheet(
          height: MediaQuery.heightOf(sheetContext) * 0.85,
          Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
                child: Text(
                  _l10n.importQuirkConfig,
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  _l10n.importQuirkConfigDesc,
                  style: TextStyle(
                    color: textColor.value.withAlpha(150),
                    fontSize: 12,
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: textColor.value.withAlpha(12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: TextField(
                      controller: controller,
                      maxLines: null,
                      expands: true,
                      cursorColor: highlightTextColor.value,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        height: 1.4,
                      ),
                      decoration: InputDecoration(
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.all(12),
                        hintText: '{"version": 1, "devices": [...]}',
                        hintStyle: TextStyle(
                          color: textColor.value.withAlpha(100),
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: () => _importQuirks(sheetContext, controller.text),
                    style: FilledButton.styleFrom(
                      backgroundColor: highlightTextColor.value,
                      foregroundColor: menuColor.value,
                    ),
                    icon: const Icon(Icons.file_download_done_rounded, size: 18),
                    label: Text(_l10n.importAction),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    ).then((_) => controller.dispose());
  }

  Future<void> _importQuirks(BuildContext sheetContext, String json) async {
    final error = await usbAudioService.importDacQuirks(json.trim());
    if (error == null && sheetContext.mounted) {
      Navigator.of(sheetContext).pop();
    }
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          error == null
              ? _l10n.importQuirkSuccess
              : '${_l10n.importQuirkFailed}: $error',
        ),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _copyReport(String report) async {
    await Clipboard.setData(ClipboardData(text: report));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(_l10n.copiedForFeedback),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _exportReport(String report) async {
    String two(int n) => n.toString().padLeft(2, '0');
    final now = DateTime.now();
    final timestamp =
        '${now.year}${two(now.month)}${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final fileName = 'usb_diag_$timestamp.txt';

    final l10n = _l10n;
    String message;
    try {
      if (Platform.isAndroid) {
        final saved = await FilePicker.saveFile(
          fileName: fileName,
          bytes: utf8.encode(report),
          mimeType: 'text/plain',
        );
        if (saved == null) return;
        message = l10n.savedSuccessfully;
      } else {
        final directory = Directory(p.join(appDocsDir.path, 'logs'));
        await directory.create(recursive: true);
        final file = File(p.join(directory.path, fileName));
        await file.writeAsString(report);
        message = l10n.exportedTo(file.path);
      }
    } on Exception {
      message = l10n.exportReportFailed;
    }
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  String _sourceFormatLabel(MyAudioMetadata? song) {
    final format = song?.format;
    if (format == null || format.isEmpty) return _l10n.unknown;
    return format.toUpperCase();
  }

  String _usbIdLabel(UsbAudioStatus status) {
    final vendorId = status.vendorId;
    final productId = status.productId;
    if (vendorId == null || productId == null) return _l10n.unknown;
    return '${vendorId.toRadixString(16).padLeft(4, '0')}:'
        '${productId.toRadixString(16).padLeft(4, '0')}';
  }

  String _dsdModeLabel(UsbDsdMode mode) {
    return switch (mode) {
      UsbDsdMode.pcm => 'PCM',
      UsbDsdMode.dop => 'DoP',
      UsbDsdMode.native => 'Native',
    };
  }

  String _dsdModeHint(UsbDsdMode mode) {
    return switch (mode) {
      UsbDsdMode.pcm => _l10n.dsdToPcm,
      UsbDsdMode.dop => _l10n.dsdToPcmDesc,
      UsbDsdMode.native => _l10n.dsdNativeDesc,
    };
  }

  String _volumeControlLabel(UsbVolumeControlMode mode) {
    return switch (mode) {
      UsbVolumeControlMode.auto => _l10n.usbAuto,
      UsbVolumeControlMode.dac => _l10n.volumeControlDac,
      UsbVolumeControlMode.digital => _l10n.volumeControlDigital,
      UsbVolumeControlMode.raw => _l10n.volumeControlRaw,
    };
  }

  String _replayGainLabel(ReplayGainMode mode) {
    return switch (mode) {
      ReplayGainMode.track => _l10n.replayGainTrack,
      ReplayGainMode.album => _l10n.replayGainAlbum,
      ReplayGainMode.off => _l10n.replayGainOff,
    };
  }

  String _replayGainHint(ReplayGainMode mode) {
    return switch (mode) {
      ReplayGainMode.track => _l10n.replayGainTrackDesc,
      ReplayGainMode.album => _l10n.replayGainAlbumDesc,
      ReplayGainMode.off => _l10n.replayGainOffDesc,
    };
  }

  String _bitDepthModeLabel(UsbBitDepthMode mode) {
    return switch (mode) {
      UsbBitDepthMode.auto => _l10n.usbAuto,
      UsbBitDepthMode.pcm16 => '16 bits',
      UsbBitDepthMode.pcm24 => '24 bits',
      UsbBitDepthMode.pcm32 => '32 bits',
    };
  }
}

UsbAudioDevice? _activeUsbDevice(UsbAudioStatus status) {
  for (final device in status.devices) {
    if (device.id == status.bestAvailableDeviceId) {
      return device;
    }
  }
  return null;
}
