import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:sylvakru/base/audio_handler.dart';
import 'package:sylvakru/base/my_audio_metadata.dart';
import 'package:sylvakru/base/services/color_manager.dart';
import 'package:sylvakru/base/services/interaction.dart';
import 'package:sylvakru/base/services/replay_gain.dart';
import 'package:sylvakru/base/services/usb_audio_preferences.dart';
import 'package:sylvakru/base/services/usb_audio_service.dart';
import 'package:sylvakru/base/widgets/lyric_list_view.dart';
import 'package:sylvakru/l10n/generated/app_localizations.dart';

String formatReplayGainStatus(
  ReplayGainPlaybackState state,
  AppLocalizations l10n,
) {
  final status = switch (state.phase) {
    ReplayGainApplyPhase.off => l10n.replayGainOff,
    ReplayGainApplyPhase.noTag => l10n.replayGainNoTag,
    ReplayGainApplyPhase.pending => l10n.replayGainApplying,
    ReplayGainApplyPhase.failed => l10n.replayGainNotApplied,
    ReplayGainApplyPhase.applied =>
      '${state.actualDb!.toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '')} dB',
  };
  return state.isFallback ? l10n.replayGainFallbackStatus(status) : status;
}

String formatSampleRate(int? sampleRate, AppLocalizations l10n) {
  if (sampleRate == null || sampleRate <= 0) {
    return l10n.unknown;
  }

  // DSD 速率显示为 DSD64/128/…，而不是 2822.4 kHz
  if (sampleRate >= 2822400 && sampleRate % 44100 == 0) {
    return 'DSD${sampleRate ~/ 44100}';
  }

  final khz = sampleRate / 1000.0;
  if (khz == khz.roundToDouble()) {
    return '${khz.round()} kHz';
  }
  return '${khz.toStringAsFixed(1)} kHz';
}

String formatOutputSampleRate(UsbAudioStatus status, AppLocalizations l10n) {
  final exclusive = usbExclusivePlaybackStateNotifier.value;
  if (exclusive.active && exclusive.sampleRate != null) {
    return formatSampleRate(exclusive.sampleRate, l10n);
  }

  return formatSampleRate(
    status.preferredSampleRate ?? status.outputSampleRate,
    l10n,
  );
}

String formatOutputDeviceName(UsbAudioStatus status, AppLocalizations l10n) {
  if (!status.supported) {
    final name = status.outputDeviceName?.toLowerCase();
    if (name == null) return l10n.outputNotMeasured;
    if (name.contains('speaker') || name.contains('扬声器')) {
      return l10n.speaker;
    }
    return status.outputDeviceName!;
  }
  final device = _activeUsbDevice(status);
  if (device != null) {
    return device.name;
  }
  return status.outputDeviceName ?? 'USB DAC';
}

String formatBitrate(int? bitrate, AppLocalizations l10n) {
  if (bitrate == null || bitrate <= 0) {
    return l10n.unknown;
  }
  final kbps = bitrate >= 100000 ? (bitrate / 1000).round() : bitrate;
  return '$kbps kbps';
}

String formatSourceFileName(String? path, AppLocalizations l10n) {
  if (path == null || path.isEmpty) {
    return l10n.unknown;
  }
  final normalized = path.replaceAll('\\', '/');
  final parts = normalized.split('/');
  return parts.isEmpty ? normalized : parts.last;
}

String formatOutputPortLabel(UsbAudioStatus status, AppLocalizations l10n) {
  if (!status.supported) {
    return formatOutputDeviceName(status, l10n);
  }
  final exclusive = usbExclusivePlaybackStateNotifier.value;
  if (exclusive.active) {
    return l10n.usbExclusive;
  }
  final name = _shortOutputName(status, l10n);
  return status.preferredApplied
      ? l10n.appliedPreference(name)
      : l10n.usbOutputLabel(name);
}

List<int?> buildSampleRateOptions(
  UsbAudioStatus status,
  int? sourceSampleRate,
) {
  final options = <int?>[null];
  final deviceId = status.bestAvailableDeviceId;
  UsbAudioDevice? activeDevice;

  for (final device in status.devices) {
    if (device.id == deviceId) {
      activeDevice = device;
      break;
    }
  }

  final preferredRates =
      activeDevice?.supportedMixerSampleRates.isNotEmpty == true
      ? activeDevice!.supportedMixerSampleRates
      : activeDevice?.sampleRates ?? const <int>[];
  final sortedRates = preferredRates.toSet().toList()..sort();

  options.addAll(sortedRates);
  if (sourceSampleRate != null &&
      sourceSampleRate > 0 &&
      UsbAudioPreferences.sampleRates.contains(sourceSampleRate) &&
      !options.contains(sourceSampleRate)) {
    options.add(sourceSampleRate);
  }
  return options;
}

int? preferredExclusiveSampleRate(
  UsbAudioStatus status,
  int? sourceSampleRate,
) {
  final matchedSourceRate = matchedSafeSampleRate(sourceSampleRate);
  final deviceRates = buildSampleRateOptions(status, null).whereType<int>();
  if (matchedSourceRate != null && deviceRates.contains(matchedSourceRate)) {
    return matchedSourceRate;
  }
  return bestExclusiveDeviceSampleRate(status);
}

int? bestExclusiveDeviceSampleRate(UsbAudioStatus status) {
  final rates = buildSampleRateOptions(status, null).whereType<int>().toList();
  if (rates.isEmpty) {
    return status.bestAvailableSampleRate;
  }
  rates.sort();
  return rates.last;
}

int? matchedSafeSampleRate(int? sourceSampleRate) {
  if (sourceSampleRate == null || sourceSampleRate <= 0) {
    return null;
  }

  final supportedRates = UsbAudioPreferences.sampleRates;
  if (supportedRates.contains(sourceSampleRate)) {
    return sourceSampleRate;
  }

  final sameFamilyRates =
      supportedRates.where((rate) => sourceSampleRate % rate == 0).toList()
        ..sort();
  if (sameFamilyRates.isNotEmpty) {
    return sameFamilyRates.last;
  }

  return supportedRates
      .where((rate) => rate <= sourceSampleRate)
      .fold<int?>(
        null,
        (best, rate) => best == null || rate > best ? rate : best,
      );
}

Future<UsbAudioStatus> applyExclusiveOutputForSong(
  UsbAudioStatus status,
  MyAudioMetadata? song,
) {
  return usbAudioService.applyPreferredOutput(
    deviceId: status.bestAvailableDeviceId,
    sampleRate: preferredExclusiveSampleRate(status, song?.samplerate),
    encoding: usbAudioPreferences.preferredEncoding(),
  );
}

({String rate, String depth})? sharedPlayerFormat(
  Map<String, Object?> playback,
  AppLocalizations l10n,
) {
  if (playback['loading'] == true || playback['playerError'] != null) {
    return null;
  }
  final rate = int.tryParse('${playback['audio-out-params/samplerate']}');
  final format = '${playback['audio-out-params/format']}'.replaceFirst(
    RegExp(r'p$'),
    '',
  );
  final bits = switch (format) {
    'u8' => 8,
    's16' => 16,
    's32' || 'float' => 32,
    's64' || 'double' => 64,
    _ => null,
  };
  if (playback['input'] == null ||
      playback['input'] == 'unavailable' ||
      playback['current-ao'] == null ||
      playback['current-ao'] == 'unavailable' ||
      rate == null ||
      rate <= 0 ||
      bits == null) {
    return null;
  }
  final depth = format == 'float' || format == 'double'
      ? l10n.pcmFloatContainer(bits)
      : l10n.pcmIntegerContainer(bits);
  return (rate: formatSampleRate(rate, l10n), depth: depth);
}

String formatSharedPlayerOutput(
  Map<String, Object?> playback,
  AppLocalizations l10n,
) {
  if (playback['loading'] == true) return l10n.audioOutputLoading;
  final format = sharedPlayerFormat(playback, l10n);
  if (format != null) return 'PCM · ${format.rate} · ${format.depth}';
  return playback['playerError'] != null
      ? l10n.playbackOpenFailed
      : l10n.unavailable;
}

String formatSharedOutputDevice(
  Map<String, Object?> outputInfo,
  AppLocalizations l10n,
) {
  final routes = outputInfo['mediaRoutes'];
  if (routes is! List || routes.isEmpty) return l10n.outputNotMeasured;
  return routes
      .whereType<Map>()
      .map((route) {
        if (route['type'] == 'builtin_speaker') return l10n.speaker;
        final name = route['name']?.toString();
        return name == null || name.isEmpty ? l10n.outputNotMeasured : name;
      })
      .join(' / ');
}

// 弹出面板与设置页共用读取周期；离开页面即停止，源文件只在切换时探测一次。
class SharedAudioOutputBuilder extends StatefulWidget {
  final bool active;
  final bool summaryOnly;
  final Widget Function(
    BuildContext context,
    Map<String, Object?> playback,
    Map<String, Object?> outputInfo,
  )
  builder;

  const SharedAudioOutputBuilder({
    super.key,
    this.active = true,
    this.summaryOnly = false,
    required this.builder,
  });

  @override
  State<SharedAudioOutputBuilder> createState() =>
      _SharedAudioOutputBuilderState();
}

class _SharedAudioOutputBuilderState extends State<SharedAudioOutputBuilder> {
  Map<String, Object?> _playback = {};
  Map<String, Object?> _outputInfo = {};
  MyAudioMetadata? _sourceSong;
  String? _sourcePath;
  bool _refreshing = false;
  bool _exclusiveActive = usbExclusivePlaybackStateNotifier.value.active;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    currentSongNotifier.addListener(_invalidate);
    usbExclusivePlaybackStateNotifier.addListener(_exclusiveChanged);
    _updateTimer();
  }

  @override
  void didUpdateWidget(SharedAudioOutputBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      _playback = {};
      _outputInfo = {};
      _sourceSong = null;
      _sourcePath = null;
      _updateTimer();
    }
  }

  void _updateTimer() {
    _timer?.cancel();
    if (widget.active) {
      _timer = Timer.periodic(
        Duration(seconds: widget.summaryOnly ? 3 : 1),
        (_) => _refresh(),
      );
      unawaited(_refresh());
    }
  }

  void _exclusiveChanged() {
    final active = usbExclusivePlaybackStateNotifier.value.active;
    if (active == _exclusiveActive) return;
    _exclusiveActive = active;
    _invalidate();
  }

  void _invalidate() {
    setState(() {
      _playback = {};
      _outputInfo = {};
      _sourceSong = null;
      _sourcePath = null;
    });
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (!widget.active || _refreshing || _exclusiveActive) return;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused ||
        (_timer?.tick != 0 &&
            !TickerMode.getValuesNotifier(context).value.enabled) ||
        (widget.summaryOnly && _audioOutputSheetShowing)) {
      return;
    }
    _refreshing = true;
    final song = currentSongNotifier.value;
    final path = song?.cacheExist == true ? song?.cachePath : song?.path;
    final probeSource =
        !widget.summaryOnly && (song != _sourceSong || path != _sourcePath);
    try {
      final outputInfo = await usbAudioService.getSharedAudioInfo(
        path: probeSource ? path : null,
        sourceFormat: probeSource ? song?.format : null,
      );
      if (!mounted ||
          !widget.active ||
          song != currentSongNotifier.value ||
          _exclusiveActive) {
        return;
      }
      // 胶囊不打开源文件，路由和播放状态未变时复用已读到的播放器格式。
      final l10n = AppLocalizations.of(context);
      if (widget.summaryOnly &&
          song == _sourceSong &&
          _playback['playing'] == isPlayingNotifier.value &&
          sharedPlayerFormat(_playback, l10n) != null &&
          formatSharedOutputDevice(outputInfo, l10n) ==
              formatSharedOutputDevice(_outputInfo, l10n)) {
        return;
      }
      final playback = song == null
          ? <String, Object?>{}
          : await audioHandler.collectSharedAudioDiagnostics();
      if (!mounted ||
          !widget.active ||
          song != currentSongNotifier.value ||
          _exclusiveActive) {
        return;
      }
      setState(() {
        _playback = playback;
        _outputInfo = {
          ...outputInfo,
          'source': probeSource ? outputInfo['source'] : _outputInfo['source'],
        };
        _sourceSong = song;
        _sourcePath = path;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _playback = {};
          _outputInfo = {};
        });
      }
    } finally {
      _refreshing = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    currentSongNotifier.removeListener(_invalidate);
    usbExclusivePlaybackStateNotifier.removeListener(_exclusiveChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _playback, _outputInfo);
}

class AudioOutputChip extends StatelessWidget {
  final MyAudioMetadata? song;
  final Color color;

  const AudioOutputChip({super.key, required this.song, required this.color});

  @override
  Widget build(BuildContext context) => SharedAudioOutputBuilder(
    active: song != null,
    summaryOnly: true,
    builder: _buildChip,
  );

  Widget _buildChip(
    BuildContext context,
    Map<String, Object?> playback,
    Map<String, Object?> outputInfo,
  ) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        usbAudioStatusNotifier,
        usbExclusivePlaybackStateNotifier,
        usbAudioPreferences.performanceModeNotifier,
      ]),
      builder: (context, child) {
        final l10n = AppLocalizations.of(context);
        final status = usbAudioStatusNotifier.value;
        final exclusive = usbExclusivePlaybackStateNotifier.value;
        final buffering =
            exclusive.active && exclusive.playing && exclusive.buffering;
        final indicator = _outputIndicatorColor(status, exclusive, color);
        final route = formatSharedOutputDevice(outputInfo, l10n);
        String device = route;
        if (exclusive.active) {
          final product = status.productName?.trim();
          device = product != null && product.isNotEmpty
              ? product
              : _activeUsbDevice(status)?.name ?? l10n.usbExclusive;
        } else if (route == l10n.outputNotMeasured) {
          device = status.androidSdk < 33 && status.outputDeviceName != null
              ? formatOutputDeviceName(status, l10n)
              : l10n.sharedOutputMode;
        }
        final shared = sharedPlayerFormat(playback, l10n);
        final depth = exclusive.decodedBitDepth ?? exclusive.bitDepth;
        final detail = !exclusive.active
            ? shared == null
                  ? ''
                  : '${shared.rate} · ${shared.depth}'
            : buffering
            ? l10n.usbStreamingBuffering
            : [
                if ((exclusive.sampleRate ?? 0) > 0)
                  formatSampleRate(exclusive.sampleRate, l10n),
                if (exclusive.bitDepth == 1)
                  _outputEncodingLabel(exclusive, compact: true)
                else if (depth != null && depth > 0)
                  l10n.pcmIntegerContainer(depth),
              ].join(' · ');

        return Center(
          child: Semantics(
            button: true,
            label: l10n.audioOutput,
            child: Material(
              color: _chipColor(color),
              shape: StadiumBorder(
                side: BorderSide(color: color.withAlpha(42)),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  tryVibrate();
                  showAudioOutputSheet(context);
                },
                child: Container(
                  constraints: const BoxConstraints(
                    maxWidth: 320,
                    minHeight: 36,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 15,
                    vertical: 7,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: indicator,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: indicator.withAlpha(140),
                              blurRadius: 12,
                              spreadRadius: 2,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          device,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: color,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (detail.isNotEmpty)
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 156),
                          child: Text(
                            '  ·  $detail',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: color.withAlpha(222),
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// showAudioOutputSheet 弹出前要 await refreshStatus，连点胶囊会在等待期间
// 各自排队再弹一层；面板打开期间同样置真，杜绝叠层
bool _audioOutputSheetShowing = false;

Future<void> showAudioOutputSheet(BuildContext context) async {
  if (_audioOutputSheetShowing) return;
  _audioOutputSheetShowing = true;
  try {
    await usbAudioService.refreshStatus();
    if (!context.mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: double.infinity),
      barrierColor: _barrierColor(),
      backgroundColor: Colors.transparent,
      builder: (context) => ListenableBuilder(
        listenable: Listenable.merge([
          currentSongNotifier,
          updateLyricsNotifier,
        ]),
        builder: (context, child) {
          final size = MediaQuery.sizeOf(context);
          final wide = size.width >= 600 && size.width > size.height;
          final panel = RepaintBoundary(
            child: _AudioOutputSheet(song: currentSongNotifier.value),
          );
          if (!wide) return SizedBox(width: 520, child: panel);
          return Stack(
            alignment: Alignment.centerRight,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => Navigator.pop(context),
                child: const SizedBox.expand(),
              ),
              Padding(
                padding: EdgeInsets.only(right: size.width * 0.025),
                child: SizedBox(
                  width: (size.width * 0.47).clamp(310.0, 480.0),
                  child: panel,
                ),
              ),
            ],
          );
        },
      ),
    );
  } finally {
    _audioOutputSheetShowing = false;
  }
}

Future<void> showUsbAudioDetectedSheet(
  BuildContext context,
  UsbAudioStatus status,
  MyAudioMetadata? song,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    barrierColor: _barrierColor(),
    backgroundColor: Colors.transparent,
    builder: (context) => RepaintBoundary(
      child: _UsbAudioDetectedSheet(
        parentContext: context,
        initialStatus: status,
        song: song,
      ),
    ),
  );
}

class _UsbAudioDetectedSheet extends StatefulWidget {
  final BuildContext parentContext;
  final UsbAudioStatus initialStatus;
  final MyAudioMetadata? song;

  const _UsbAudioDetectedSheet({
    required this.parentContext,
    required this.initialStatus,
    required this.song,
  });

  @override
  State<_UsbAudioDetectedSheet> createState() => _UsbAudioDetectedSheetState();
}

class _UsbAudioDetectedSheetState extends State<_UsbAudioDetectedSheet> {
  bool _applying = false;
  late UsbAudioStatus _status = widget.initialStatus;

  Future<void> _enableExclusive() async {
    setState(() {
      _applying = true;
    });

    final nextStatus = await applyExclusiveOutputForSong(_status, widget.song);
    if (!mounted) return;

    setState(() {
      _status = nextStatus;
      _applying = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final foreground = lyricsPageForegroundColor.value;
    final highlight = lyricsPageHighlightTextColor.value;
    final background = _panelBackgroundColor(foreground);
    final surface = _panelSurfaceColor(background, foreground);
    final border = foreground.withAlpha(28);
    final muted = foreground.withAlpha(150);
    final canRequestExclusive =
        _status.supported &&
        _status.androidSdk >= 34 &&
        _activeUsbDevice(_status)?.supportsBitPerfectMixer == true;

    return Padding(
      padding: EdgeInsets.only(
        left: 12,
        right: 12,
        bottom: MediaQuery.viewInsetsOf(context).bottom + 12,
      ),
      child: Material(
        color: background,
        borderRadius: BorderRadius.circular(28),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 44,
                  height: 4,
                  decoration: BoxDecoration(
                    color: foreground.withAlpha(45),
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  _OutputGlyph(active: true, accent: highlight),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.usbDacDetected,
                          style: TextStyle(
                            color: foreground,
                            fontSize: 22,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _exclusiveStatusLabel(_status, l10n),
                          style: TextStyle(color: muted, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _SignalSection(
                title: l10n.deviceLabel,
                accent: highlight,
                foreground: foreground,
                muted: muted,
                surface: surface,
                border: border,
                rows: [
                  _InfoRow(l10n.nameLabel, _shortOutputName(_status, l10n)),
                  _InfoRow(
                    l10n.outputSampleRate,
                    formatOutputSampleRate(_status, l10n),
                  ),
                  _InfoRow(
                    l10n.supportedSampleRate,
                    _supportedRatesLabel(_status, l10n),
                  ),
                  _InfoRow(
                    l10n.currentSong,
                    formatSampleRate(widget.song?.samplerate, l10n),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _SignalSection(
                title: l10n.exclusive,
                accent: canRequestExclusive ? highlight : muted,
                foreground: foreground,
                muted: muted,
                surface: surface,
                border: border,
                rows: [
                  _InfoRow('Android', 'API ${_status.androidSdk}'),
                  _InfoRow(
                    'Bit-perfect',
                    _bitPerfectSupportLabel(_status, l10n),
                  ),
                  _InfoRow(
                    l10n.requestSampleRate,
                    formatSampleRate(
                      preferredExclusiveSampleRate(
                        _status,
                        widget.song?.samplerate,
                      ),
                      l10n,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () {
                        Navigator.of(context).pop();
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (widget.parentContext.mounted) {
                            showAudioOutputSheet(widget.parentContext);
                          }
                        });
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: foreground,
                        side: BorderSide(color: foreground.withAlpha(90)),
                      ),
                      child: Text(l10n.viewLink),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: canRequestExclusive && !_applying
                          ? _enableExclusive
                          : null,
                      icon: _applying
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: foreground,
                              ),
                            )
                          : const Icon(Icons.lock_rounded, size: 18),
                      label: Text(
                        _applying ? l10n.requesting : l10n.enableExclusive,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AudioOutputSheet extends StatefulWidget {
  final MyAudioMetadata? song;

  const _AudioOutputSheet({required this.song});

  @override
  State<_AudioOutputSheet> createState() => _AudioOutputSheetState();
}

class _AudioOutputSheetState extends State<_AudioOutputSheet> {
  // 音量键调节时 hardwareVolumeSyncPending 每次写入都亚秒级翻转一轮，
  // “（同步中）”后缀随之闪现会让 Bit-perfect 行反复换行、整个面板高度抖动；
  // 只有挂起持续超过该阈值（如写后验证卡住）才值得上屏
  static const _syncPendingDisplayDelay = Duration(milliseconds: 400);
  Timer? _syncPendingTimer;
  bool _syncPendingDisplayed = false;

  @override
  void dispose() {
    _syncPendingTimer?.cancel();
    super.dispose();
  }

  // build 期间只改字段不 setState；到点后由计时器触发重建
  bool _debouncedSyncPending(bool pending) {
    if (!pending) {
      _syncPendingTimer?.cancel();
      _syncPendingTimer = null;
      _syncPendingDisplayed = false;
    } else if (!_syncPendingDisplayed && _syncPendingTimer == null) {
      _syncPendingTimer = Timer(_syncPendingDisplayDelay, () {
        _syncPendingTimer = null;
        if (mounted) {
          setState(() {
            _syncPendingDisplayed = true;
          });
        }
      });
    }
    return _syncPendingDisplayed;
  }

  @override
  Widget build(BuildContext context) =>
      SharedAudioOutputBuilder(builder: _buildOutput);

  Widget _buildOutput(
    BuildContext context,
    Map<String, Object?> playback,
    Map<String, Object?> outputInfo,
  ) {
    final l10n = AppLocalizations.of(context);
    final foreground = lyricsPageForegroundColor.value;
    final highlight = lyricsPageHighlightTextColor.value;
    final background = _panelBackgroundColor(foreground);
    final tint = _panelTintColor();
    final border = foreground.withAlpha(28);
    final muted = foreground.withAlpha(178);

    return ListenableBuilder(
      listenable: Listenable.merge([
        usbAudioStatusNotifier,
        usbExclusivePlaybackStateNotifier,
        replayGainPlaybackStateNotifier,
      ]),
      builder: (context, child) {
        final status = usbAudioStatusNotifier.value;
        final exclusive = usbExclusivePlaybackStateNotifier.value;
        final replayGain = replayGainPlaybackStateNotifier.value;
        final song = exclusive.active ? widget.song : currentSongNotifier.value;
        final source = outputInfo['source'] is Map
            ? outputInfo['source'] as Map
            : const {};
        final size = MediaQuery.sizeOf(context);
        final wide = size.width >= 600 && size.width > size.height;
        final device = exclusive.active
            ? formatOutputDeviceName(status, l10n)
            : formatSharedOutputDevice(outputInfo, l10n);
        final mode = exclusive.active
            ? l10n.usbExclusive
            : l10n.sharedOutputMode;
        final rate = source['sampleRate'] as int? ?? song?.samplerate;
        final depth = song?.isDsd == true
            ? 1
            : exclusive.active
            ? exclusive.sourceBitDepth
            : source['validBits'] as int?;
        final sourceFormat = [
          if (song?.format?.isNotEmpty == true) song!.format!.toUpperCase(),
          if (rate != null && rate > 0) formatSampleRate(rate, l10n),
          if (depth != null && depth > 1) l10n.pcmIntegerContainer(depth),
        ].join(' · ');
        final syncPending = _debouncedSyncPending(
          exclusive.active && exclusive.hardwareVolumeSyncPending,
        );
        final rows = [
          if (sourceFormat.isNotEmpty) _InfoRow(l10n.sourceFile, sourceFormat),
          if (!exclusive.active)
            _InfoRow(
              l10n.playerOutput,
              formatSharedPlayerOutput(playback, l10n),
            )
          else ...[
            if (exclusive.playing && exclusive.buffering)
              _InfoRow(l10n.bufferingLabel, l10n.usbStreamingBufferingDetail),
            _InfoRow(l10n.encoding, _outputEncodingLabel(exclusive)),
            if (exclusive.sampleRate != null)
              _InfoRow(
                l10n.outputSampleRate,
                formatSampleRate(exclusive.sampleRate, l10n),
              ),
            if (exclusive.bitDepth != 1 && exclusive.decodedBitDepth != null)
              _InfoRow(
                l10n.decodedBitDepth,
                formatUsbBitDepth(exclusive.decodedBitDepth, l10n),
              ),
            if (exclusive.bitDepth != 1 && exclusive.usbBitDepth != null)
              _InfoRow(
                l10n.usbSlotBitDepth,
                formatUsbBitDepth(exclusive.usbBitDepth, l10n),
              ),
            _InfoRow(
              l10n.volumeControl,
              _volumeStatusLabel(exclusive, l10n, syncPending),
            ),
            if (_exclusiveBitPerfect(exclusive))
              _InfoRow(l10n.processingChain, l10n.bitPerfectDirect),
          ],
          _InfoRow(l10n.replayGain, formatReplayGainStatus(replayGain, l10n)),
          if ((song?.bitrate ?? 0) > 0)
            _InfoRow(l10n.bitrate, formatBitrate(song?.bitrate, l10n)),
        ];
        final hasDevice = device.isNotEmpty && device != l10n.outputNotMeasured;
        return SafeArea(
          top: false,
          child: Padding(
            padding: wide
                ? const EdgeInsets.symmetric(vertical: 12)
                : const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: Material(
              color: background,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: BorderSide(color: border),
              ),
              clipBehavior: Clip.antiAlias,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color.alphaBlend(tint.withAlpha(62), background),
                      background,
                    ],
                  ),
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: size.height * (wide ? 0.94 : 0.82),
                  ),
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
                    children: [
                      if (!wide) ...[
                        Center(
                          child: Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: foreground.withAlpha(50),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                      ],
                      Row(
                        children: [
                          _OutputGlyph(
                            active: exclusive.active,
                            accent: highlight,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  hasDevice ? device : l10n.audioOutput,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: highlight,
                                    fontSize: 19,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                Text(
                                  mode,
                                  style: TextStyle(color: muted, fontSize: 13),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: MaterialLocalizations.of(
                              context,
                            ).closeButtonTooltip,
                            color: foreground,
                            icon: const Icon(Icons.close_rounded, size: 20),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ],
                      ),
                      Divider(height: 24, color: border),
                      for (final row in rows)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Text(
                                  row.label,
                                  style: TextStyle(color: muted, fontSize: 14),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                flex: 2,
                                child: Text(
                                  row.value,
                                  textAlign: TextAlign.end,
                                  style: TextStyle(
                                    color: foreground,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      Divider(height: 22, color: border),
                      Text(
                        _sourcePathLabel(song, l10n),
                        style: TextStyle(
                          color: foreground,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (!exclusive.active) ...[
                        const SizedBox(height: 6),
                        Text(
                          l10n.sharedOutputInfo,
                          style: TextStyle(
                            color: muted,
                            fontSize: 12,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SignalSection extends StatelessWidget {
  final String title;
  final Color accent;
  final Color foreground;
  final Color muted;
  final Color surface;
  final Color border;
  final List<_InfoRow> rows;

  const _SignalSection({
    required this.title,
    required this.accent,
    required this.foreground,
    required this.muted,
    required this.surface,
    required this.border,
    required this.rows,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              color: accent,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
          for (final row in rows)
            Padding(
              padding: const EdgeInsets.only(top: 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      row.label,
                      style: TextStyle(color: muted, fontSize: 14),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: Text(
                      row.value,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        color: foreground,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _OutputGlyph extends StatelessWidget {
  final bool active;
  final Color accent;

  const _OutputGlyph({required this.active, required this.accent});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 46,
      height: 46,
      decoration: BoxDecoration(
        color: active
            ? accent.withAlpha(45)
            : lyricsPageForegroundColor.value.withAlpha(18),
        shape: BoxShape.circle,
        border: Border.all(
          color: active
              ? accent
              : lyricsPageForegroundColor.value.withAlpha(62),
        ),
      ),
      child: Icon(
        active ? Icons.usb_rounded : Icons.graphic_eq_rounded,
        color: active ? accent : lyricsPageForegroundColor.value.withAlpha(180),
      ),
    );
  }
}

/// 普通共享输出跟随封面配色，独占和异常状态保留各自的提示色。
Color _outputIndicatorColor(
  UsbAudioStatus status,
  UsbExclusivePlaybackState exclusive,
  Color foreground,
) {
  if (exclusive.active) {
    // DoP/Native 的 DSD 是 1-bit 流，恒位完美，走蓝
    if (exclusive.bitDepth == 1) {
      return const Color(0xFF3B82F6); // DSD 蓝
    }
    // PCM 独占：原始数字电平旁路=位完美紫；位深被压窄(真丢数据)=橙警示；
    // 仅数字音量或无损槽位加宽=绿
    if (_exclusiveBitPerfect(exclusive)) {
      return const Color(0xFFAF52DE); // PCM 位完美 紫
    }
    return _exclusiveBitDepthNarrowed(exclusive)
        ? const Color(0xFFFF9500) // PCM 位深压窄 橙
        : const Color(0xFF34C759); // PCM 绿
  }
  // 非独占但系统 Preferred Mixer 真正以 bit-perfect 生效：单纯用 DAC 的无损系统输出。
  // 用 preferredBitPerfect 而非 preferredApplied——default behavior 只是普通重采样，不是无损，
  // 不该标黄（很多 DAC supportsBitPerfectMixer=false，系统层给不了 bit-perfect，只能靠真独占）。
  if (status.preferredBitPerfect) {
    return const Color(0xFFFFCC00); // 黄
  }
  if (usbAudioPreferences.performanceModeNotifier.value && status.supported) {
    // 已开独占且连着 DAC，独占与系统无损都没生效 = 失败/回退
    return const Color(0xFFFF3B30); // 红
  }
  return foreground;
}

/// 独占是否真正位完美：DSD/DoP 引擎强制旁路恒位完美；PCM 只有音量方式为
/// “原始数字电平”（旁路直通、不施加数字增益）时才位完美。
bool _exclusiveBitPerfect(UsbExclusivePlaybackState exclusive) {
  if (!exclusive.active) return false;
  if (exclusive.bitDepth == 1) return true;
  return exclusive.bitPerfect == true && !_exclusiveBitDepthNarrowed(exclusive);
}

/// 位深是否被压窄（真丢数据）：解码低于源位深（如 24-bit 源解成 16-bit）
/// 或 USB 槽位低于解码位深。槽位加宽（16-in-24/32）是补零无损，不算。
bool _exclusiveBitDepthNarrowed(UsbExclusivePlaybackState exclusive) {
  final source = exclusive.sourceBitDepth;
  final decoded = exclusive.decodedBitDepth;
  final usb = exclusive.usbBitDepth;
  if (source == null || decoded == null || usb == null) return false;
  return decoded < source || usb < decoded;
}

class _InfoRow {
  final String label;
  final String value;

  const _InfoRow(this.label, this.value);
}

String _shortOutputName(UsbAudioStatus status, AppLocalizations l10n) {
  final exclusive = usbExclusivePlaybackStateNotifier.value;
  if (exclusive.active) {
    return 'USB';
  }

  if (!status.supported) {
    return formatOutputDeviceName(status, l10n);
  }
  final device = _activeUsbDevice(status);
  if (device != null) return device.name;
  return status.outputDeviceName ?? 'USB DAC';
}

UsbAudioDevice? _activeUsbDevice(UsbAudioStatus status) {
  for (final device in status.devices) {
    if (device.id == status.bestAvailableDeviceId) {
      return device;
    }
  }
  return null;
}

String _supportedRatesLabel(UsbAudioStatus status, AppLocalizations l10n) {
  final device = _activeUsbDevice(status);
  final rates = device?.supportedMixerSampleRates.isNotEmpty == true
      ? device!.supportedMixerSampleRates
      : device?.sampleRates ?? const <int>[];
  if (rates.isEmpty) return l10n.unknown;
  return rates.map((rate) => formatSampleRate(rate, l10n)).join(' / ');
}

String _bitPerfectSupportLabel(UsbAudioStatus status, AppLocalizations l10n) {
  if (!status.supported) return l10n.unavailable;
  if (status.androidSdk < 34) return l10n.needAndroid14;
  final device = _activeUsbDevice(status);
  if (device?.supportsBitPerfectMixer == true) {
    return status.preferredBitPerfect ? l10n.requested : l10n.available;
  }
  return l10n.deviceNotDeclared;
}

String _exclusiveStatusLabel(UsbAudioStatus status, AppLocalizations l10n) {
  if (!status.supported) return l10n.noUsbAudioDevice;
  if (status.androidSdk < 34) return l10n.systemNoExclusive;
  if (status.preferredBitPerfect && status.preferredSampleRate != null) {
    return l10n.requestedExclusive;
  }
  if (_activeUsbDevice(status)?.supportsBitPerfectMixer == true) {
    return l10n.canEnableExclusive;
  }
  return l10n.connectedNotConfirmed;
}

String formatUsbBitDepth(int? bitDepth, AppLocalizations l10n) {
  return bitDepth == null ? l10n.unknown : '$bitDepth bits';
}

String _outputEncodingLabel(
  UsbExclusivePlaybackState exclusive, {
  bool compact = false,
}) {
  if (exclusive.bitDepth != 1) return 'PCM';
  final format = exclusive.format ?? '';
  if (format.contains('Native')) return compact ? 'Native' : 'DSD (Native)';
  if (format.contains('DoP')) return compact ? 'DoP' : 'DSD (DoP)';
  return 'DSD';
}

String _volumeStatusLabel(
  UsbExclusivePlaybackState exclusive,
  AppLocalizations l10n,
  bool showSyncPending,
) {
  var processing = exclusive.hardwareVolumeActive
      ? l10n.volumeControlDac
      : exclusive.digitalVolumeActive
      ? l10n.volumeControlDigital
      : l10n.volumeControlRaw;
  if (exclusive.hardwareVolumeFrozen) {
    processing = '$processing (${l10n.hardwareVolumeFrozen})';
  } else if (exclusive.hardwareVolumeSyncPending) {
    // 去抖窗口内（showSyncPending=false）不加任何瞬态后缀：写入在途时
    // “未验证”也必然短暂为真，落到下一分支同样会闪
    if (showSyncPending) {
      processing = '$processing (${l10n.hardwareVolumeSyncPending})';
    }
  } else if (exclusive.hardwareVolumeActive &&
      exclusive.hardwareVolumeUnverified) {
    processing = '$processing (${l10n.hardwareVolumeUnverified})';
  }
  // 只在位深真被压窄（丢数据）时提示；槽位无损加宽（16-in-24/32）不算，
  // 且不被数字音量状态遮蔽——两者是独立的信息。
  if (_exclusiveBitDepthNarrowed(exclusive)) {
    processing = '$processing · ${l10n.bitDepthConverted}';
  }
  return processing;
}

String _sourcePathLabel(MyAudioMetadata? song, AppLocalizations l10n) {
  return formatSourceFileName(song?.path ?? song?.cachePath, l10n);
}

Color _chipColor(Color foreground) {
  return _panelBackgroundColor(foreground).withAlpha(154);
}

Color _panelBackgroundColor(Color foreground) {
  final tint = _panelTintColor();
  final lightForeground = foreground.computeLuminance() > 0.45;
  // 明暗基底从主题色（封面/歌词页背景）派生：保证足够对比的同时带上主题色调，
  // 不再用中性灰硬编码
  final neutral = lightForeground
      ? Color.lerp(tint, Colors.black, 0.82)!
      : Color.lerp(tint, Colors.white, 0.86)!;
  return Color.alphaBlend(tint.withAlpha(lightForeground ? 96 : 136), neutral);
}

Color _panelSurfaceColor(Color background, Color foreground) {
  final lightForeground = foreground.computeLuminance() > 0.45;
  return Color.alphaBlend(
    foreground.withAlpha(lightForeground ? 18 : 14),
    background,
  );
}

Color _barrierColor() {
  final tint = _panelTintColor();
  return Color.alphaBlend(tint.withAlpha(30), Colors.black.withAlpha(70));
}

Color _panelTintColor() {
  final pageBackground = lyricsPageBackgroundColor.value;
  return pageBackground == Colors.transparent
      ? currentCoverArtColor
      : pageBackground;
}
