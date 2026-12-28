import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:sylvakru/base/data/loader.dart';
import 'package:sylvakru/base/data/playlist.dart';
import 'package:sylvakru/base/data/setting.dart';
import 'package:sylvakru/base/services/background_task_service.dart';
import 'package:sylvakru/base/services/home_widget_service.dart';
import 'package:sylvakru/base/services/my_window_listener.dart';
import 'package:sylvakru/base/services/picture_service.dart';
import 'package:sylvakru/base/services/play_queue_logic.dart';
import 'package:sylvakru/base/services/super_lyric.dart';
import 'package:sylvakru/base/services/stream_relay.dart';
import 'package:sylvakru/base/services/stream_client.dart';
import 'package:sylvakru/base/services/feiniu_client.dart';
import 'package:sylvakru/base/services/taskbar_service.dart';
import 'package:sylvakru/base/services/webdav_client.dart';
import 'package:sylvakru/base/services/color_manager.dart';
import 'package:sylvakru/base/app.dart';
import 'package:sylvakru/base/services/logger.dart';
import 'package:sylvakru/base/services/lyric.dart';
import 'package:sylvakru/base/utils/dynamic_lyrics_page_route.dart';
import 'package:sylvakru/base/utils/path.dart';
import 'package:sylvakru/base/widgets/equalizer.dart';
import 'package:sylvakru/base/widgets/lyric_list_view.dart';
import 'package:sylvakru/base/data/history.dart';
import 'package:sylvakru/layer/layers_manager.dart';
import 'package:sylvakru/base/utils/contrast_color_generator.dart';
import 'package:sylvakru/base/data/library.dart';
import 'package:sylvakru/base/my_audio_metadata.dart';
import 'package:sylvakru/base/services/replay_gain.dart';
import 'package:sylvakru/base/services/usb_audio_preferences.dart';
import 'package:sylvakru/base/services/usb_audio_service.dart';
import 'package:sylvakru/base/utils/metadata_utils.dart';
import 'package:sylvakru/layer/lyrics_page_layer.dart';

import 'dart:async';

import 'package:sylvakru/portrait_view/sleep_timer.dart';

late AudioSession _session;

late MyAudioHandler audioHandler;

List<MyAudioMetadata> playQueue = [];

final ValueNotifier<MyAudioMetadata?> currentSongNotifier = ValueNotifier(null);
final isPlayingNotifier = ValueNotifier(false);
final playModeNotifier = ValueNotifier(0);
final volumeNotifier = ValueNotifier(0.3);
final usbExclusiveVolumeNotifier = ValueNotifier(
  UsbAudioPreferences.defaultExclusiveVolume,
);

const _safeUsbVolumeIncreaseDb = 1.0;
const _phoneUsbVolumeStep = 0.02;

double dbToUsbVolumeRatio(double db) => math.pow(10, db / 30).toDouble();

double nextSafeUsbVolume(double applied, double requested) {
  final current = applied.clamp(0.0, 1.0).toDouble();
  final target = requested.clamp(0.0, 1.0).toDouble();
  if (target <= current) {
    return target;
  }
  final nextGain = limitedOutputGainIncrease(
    appliedGain: usbExclusiveDigitalVolumeGain(current),
    targetGain: usbExclusiveDigitalVolumeGain(target),
    maxIncreaseDb: _safeUsbVolumeIncreaseDb,
  );
  return math.pow(nextGain, 2 / 3).toDouble().clamp(0.0, 1.0);
}

double adjustedRemoteVolume(double current, AndroidVolumeDirection direction) {
  final applied = current.clamp(0.0, 1.0).toDouble();
  if (identical(direction, AndroidVolumeDirection.raise)) {
    return nextSafeUsbVolume(applied, applied + _phoneUsbVolumeStep);
  }
  if (identical(direction, AndroidVolumeDirection.lower)) {
    return (applied - _phoneUsbVolumeStep).clamp(0.0, 1.0).toDouble();
  }
  return applied;
}

double outputUserVolume({required bool active, required double requested}) {
  if (!active) return 1;
  return requested.clamp(0.0, 1.0).toDouble();
}

AndroidVolumeDirection? usbExclusiveVolumeKeyDirection({
  required int delta,
  required bool active,
}) {
  if (delta == 0 || !active) return null;
  return delta > 0
      ? AndroidVolumeDirection.raise
      : AndroidVolumeDirection.lower;
}

bool canAdjustUsbVolume(UsbExclusivePlaybackState state) =>
    state.active &&
    (state.hardwareVolumeActive
        ? state.hardwareVolumeReadbackVerified && !state.hardwareVolumeWriteOnly
        : state.digitalVolumeActive && state.bitDepth != 1);

AndroidPlaybackInfo androidPlaybackInfoFor(
  UsbExclusivePlaybackState state,
  double volume,
) {
  if (!canAdjustUsbVolume(state)) return LocalAndroidPlaybackInfo();
  // 只向系统报告独占音量。系统媒体音量和绝对索引都不能作为 DAC 的目标。
  return RemoteAndroidPlaybackInfo(
    volumeControlType: AndroidVolumeControlType.relative,
    maxVolume: 100,
    volume: (volume.clamp(0.0, 1.0) * 100).round(),
  );
}

final autoPlayOnStartupNotifier = ValueNotifier(false);

int? restoredPlaybackIndex(int currentIndex, int queueLength) {
  if (currentIndex < 0 || queueLength <= 0) {
    return null;
  }
  return currentIndex < queueLength ? currentIndex : 0;
}

final currentLyricsIndexNotifier = ValueNotifier(-1);

/// Indices of the simultaneously active lyric lines, updated alongside
/// [currentLyricsIndexNotifier] but only when the set actually changes (a
/// line boundary), so the rows don't rebuild on every position tick.
final lyricsActiveIndicesNotifier = ValueNotifier<List<int>>(const []);

final controlCenterLyricsNotifier = ValueNotifier(false);

bool loadingSong = false;

Future<void> initAudioService() async {
  MediaKit.ensureInitialized();
  audioHandler = await AudioService.init(
    builder: () => MyAudioHandler(),

    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.afalphy.sylvakru',
      androidNotificationChannelName: 'Sylvakru',
      androidNotificationOngoing: true,
    ),
  );
  _session = await AudioSession.instance;
  await _session.configure(AudioSessionConfiguration.music());

  await _session.setActive(true);

  final usbAudioStatus = await usbAudioService.refreshStatus();
  if (usbAudioStatus.supported) {
    logger.output("usb audio:${usbAudioStatus.message}");
  }

  _session.becomingNoisyEventStream.listen((_) {
    debugPrint(
      "audio session becoming noisy; usbExclusiveActive=${audioHandler._usbExclusiveActive}",
    );
    if (audioHandler._usbExclusiveActive) {
      return;
    }
    audioHandler.pause();
  });

  // 只恢复确实由本应用因中断暂停的播放：中断期间用户手动暂停时，中断
  // 结束不得强行 play；USB 独占不走系统 audio session 的常规焦点链路，
  // begin/end 事件都不驱动它的暂停与恢复。
  var interruptionPausedByUs = false;
  _session.interruptionEventStream.listen((event) {
    debugPrint(
      "audio session interruption begin=${event.begin}; usbExclusiveActive=${audioHandler._usbExclusiveActive}",
    );
    if (event.begin) {
      if (audioHandler._usbExclusiveActive) {
        return;
      }
      if (isPlayingNotifier.value) {
        interruptionPausedByUs = true;
        audioHandler.pause();
      }
    } else if (interruptionPausedByUs) {
      interruptionPausedByUs = false;
      audioHandler.play();
    }
  });

  if (Platform.isIOS) {
    const channel = MethodChannel('com.afalphy.audio_control');

    channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'toggleFavorite':
          if (currentSongNotifier.value != null) {
            // iOS only: hold background runtime so the command is not cut off
            // when the widget tap woke the app in the background.
            await audioHandler.beginWidgetCommandGrace();
            toggleFavoriteState(currentSongNotifier.value!);
          }
        case 'skipToPrevious':
          audioHandler.skipToPrevious();
        case 'togglePlay':
          await audioHandler.beginWidgetCommandGrace();
          audioHandler.togglePlay();
        case 'skipToNext':
          audioHandler.skipToNext();
        default:
      }
    });
  }
}

class MyAudioHandler extends BaseAudioHandler with WidgetsBindingObserver {
  final _player = Player();
  final _superLyric = SuperLyric();
  Timer? _backgroundLyricTimer;
  bool _started = false;
  int currentIndex = -1;
  List<MyAudioMetadata> _playQueueTmp = [];
  int _tmpPlayMode = 0;
  DateTime? _playLastSyncTime;
  Duration _playedDuration = Duration.zero;
  Duration _usbExclusivePosition = Duration.zero;
  bool _usbExclusiveActive = false;
  // 主动停止独占（切歌/停止播放）时置真，避免独占状态监听把主动停当成意外中断而误触发回退续播
  bool _intentionalExclusiveStop = false;
  bool _suppressPlayerCompleted = false;
  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  ReplayGainResult _currentReplayGain = const ReplayGainResult(0, null, null);
  double _sharedUserVolume = 1;
  double _appliedUserVolume = volumeNotifier.value;
  double _volumeRampTarget = volumeNotifier.value;
  Timer? _volumeRampTimer;
  double? _appliedOutputGain;
  double _outputGainRampStepDb = _safeUsbVolumeIncreaseDb;
  Timer? _outputGainRampTimer;
  String? _usbVolumeDeviceKey;
  int? _usbAudioDeviceId;
  bool _usbOutputHandoffInProgress = false;
  int? _usbOutputHandoffGeneration;
  int _replayGainApplyGeneration = 0;

  // Last active-line set pushed to the iOS widget ('-1' = none), so the
  // widget only reloads when the simultaneous-lyric set actually changes.
  String _lastWidgetLyricsActive = '-1';

  File? _playQueueState;
  late File _playState;
  late File _equalizerState;
  late File _positionState;

  Timer? _positionTimer;

  // load 的代次号：云端下载/权限弹窗等慢路径期间用户再切歌时，旧的 load 凭它自行作废
  int _loadGeneration = 0;
  String? _sharedPlaybackError;
  bool _sharedPlaybackOpenFailed = false;

  // iOS background-execution grace for the current load (see _beginLoadGrace).
  StreamSubscription<bool>? _loadGraceSub;
  int? _loadGraceToken;
  bool _loadGraceSawBuffering = false;

  // iOS background-execution grace for widget-button commands.
  int? _widgetCommandToken;
  Timer? _widgetCommandTimer;
  StreamSubscription<Duration>? _widgetCommandSub;

  // iOS background-execution grace held while mpv is buffering, including
  // mid-song stalls on weak network.
  int? _stallGraceToken;
  bool _stallGraceArming = false;

  MyAudioHandler() {
    _publishAndroidPlaybackInfo();
    // avoid reading .lrc files
    (_player.platform as NativePlayer).setProperty('sub-auto', 'no');

    if (Platform.isIOS) {
      (_player.platform as NativePlayer).setProperty('audio-exclusive', 'yes');
    }

    _player.stream.error.listen((onData) {
      _sharedPlaybackError = onData;
      logger.output("player error:$onData");
    });

    _player.stream.completed.listen((completed) async {
      if (_suppressPlayerCompleted || _usbExclusiveActive || loadingSong) {
        return;
      }
      if (completed) {
        final position = _player.state.position;
        final duration = _player.state.duration;

        // fake completed
        if ((duration - position).inSeconds > 2) {
          await pause();
          return;
        }

        if (Loader.busy) {
          await pause();
          return;
        }

        if (needPause) {
          await pause();
        }

        if (playModeNotifier.value == 2) {
          // repeat
          await load();
        } else {
          await skipToNext(); // automatically go to next song
        }
      }
    });

    currentSongNotifier.addListener(() {
      needPause = false;
      if (viewModeNotifier.value == .bigPicture) {
        if (useCurrentSongForBg) {
          colorManager.updateBigPictureRelatedColors(
            currentSongNotifier.value?.picture,
          );
        }
        return;
      }
      layersManager.updateBackground();
    });

    _player.stream.position.listen((position) {
      // 非独占播放时，播放器位置直接驱动进度流。
      if (_usbExclusiveActive) return;
      _positionController.add(position);
    });
    _positionController.stream.listen((position) {
      _updateCurrentLyricIndex(position);
      if (loadingSong || Loader.busy) {
        return;
      }
      if (!isPlayingNotifier.value) {
        return;
      }
      unawaited(_superLyric.publishAt(position));
    });
    _player.stream.duration.listen((duration) {
      if (!_usbExclusiveActive) _durationController.add(duration);
    });

    usbExclusivePlaybackStateNotifier.addListener(_handleUsbExclusiveState);
    usbExclusiveVolumeKeyNotifier.addListener(_handleUsbExclusiveVolumeKey);
    usbHardwareVolumeNotifier.addListener(_handleUsbHardwareVolume);
    usbAudioStatusNotifier.addListener(_handleUsbAudioStatus);
    usbAudioEventNotifier.addListener(_handleUsbAudioEvent);
    _handleUsbAudioStatus();
    // 切换音量控制方式后立即按新方式重下发（原始数字电平旁路、其余数字音量）。
    usbAudioPreferences.volumeControlModeNotifier.addListener(() {
      _applyUsbExclusiveVolume(
        usbExclusiveDigitalVolumeGain(volumeNotifier.value),
      );
    });
    usbAudioPreferences.dsdGainCompensationNotifier.addListener(() {
      _applyUsbExclusiveVolume(
        usbExclusiveDigitalVolumeGain(volumeNotifier.value),
      );
    });
    usbAudioPreferences.volumeSmoothHandoffNotifier.addListener(() {
      _applyUsbExclusiveVolume(
        usbExclusiveDigitalVolumeGain(volumeNotifier.value),
      );
    });
    usbAudioPreferences.replayGainModeNotifier.addListener(
      _handleReplayGainModeChanged,
    );
    usbAudioPreferences.replayGainFallbackDbNotifier.addListener(
      _handleReplayGainModeChanged,
    );
    if (Platform.isAndroid) {
      WidgetsBinding.instance.addObserver(this);
    }

    // iOS: hold a background task for the whole buffering phase (including
    // mid-song stalls on weak network) so the process is not suspended before
    // buffering completes. core-idle also reports true on stop/pause, so only
    // arm while a song is actually playing or loading.
    _player.stream.buffering.listen((buffering) {
      if (buffering) {
        _beginStallGrace();
      } else {
        _endStallGrace();
      }
    });
  }

  void _handleReplayGainMetadataChanged() {
    final event = library.replayGainMetadataChangedNotifier.value;
    if (event == null) {
      return;
    }
    final refreshed = replayGainForMetadataUpdate(
      currentSong: currentSongNotifier.value,
      updatedSongId: event.songId,
      mode: usbAudioPreferences.replayGainModeNotifier.value,
      fallbackDb: usbAudioPreferences.replayGainFallbackDbNotifier.value
          .toDouble(),
    );
    if (refreshed != null) {
      _updateCurrentReplayGain(refreshed);
    }
  }

  void _handleReplayGainModeChanged() {
    final song = currentSongNotifier.value;
    _updateCurrentReplayGain(
      song == null
          ? const ReplayGainResult(0, null, null)
          : replayGainFor(
              song,
              usbAudioPreferences.replayGainModeNotifier.value,
              fallbackDb: usbAudioPreferences.replayGainFallbackDbNotifier.value
                  .toDouble(),
            ),
    );
  }

  ReplayGainPlaybackState _pendingReplayGainState(
    ReplayGainOutputPath path,
    int generation,
  ) {
    final mode = usbAudioPreferences.replayGainModeNotifier.value;
    if (mode == ReplayGainMode.off) return ReplayGainPlaybackState.off();
    // 无标签但配置了回退增益时衰减真实生效，按正常应用流程显示实际 dB
    if (_currentReplayGain.source == null && _currentReplayGain.gainDb == 0) {
      return ReplayGainPlaybackState.noTag();
    }
    return ReplayGainPlaybackState.pending(
      selectedDb: _currentReplayGain.gainDb,
      path: path,
      generation: generation,
      isFallback: _currentReplayGain.source == null,
    );
  }

  void _updateCurrentReplayGain(ReplayGainResult replayGain) {
    _currentReplayGain = replayGain;
    if (_usbExclusiveActive) {
      _applyUsbExclusiveVolume(
        usbExclusiveDigitalVolumeGain(volumeNotifier.value),
        maxIncreaseDb: _safeUsbVolumeIncreaseDb,
      );
    } else {
      unawaited(
        _applySharedReplayGain(
          outputUserVolume(active: false, requested: volumeNotifier.value),
          maxIncreaseDb: _safeUsbVolumeIncreaseDb,
        ),
      );
    }
  }

  void _handleUsbAudioStatus() {
    final status = usbAudioStatusNotifier.value;
    if (status.activeDeviceId != null) {
      _usbAudioDeviceId = status.activeDeviceId;
    }
    final deviceKey = usbExclusiveVolumeDeviceKey(
      status.vendorId,
      status.productId,
    );
    if (deviceKey != null) {
      _usbVolumeDeviceKey = deviceKey;
    }
    if (!_usbExclusiveActive &&
        status.hasConnectedUsbAudioDevice &&
        _usbVolumeDeviceKey != null) {
      usbExclusiveVolumeNotifier.value = usbAudioPreferences.volumeForDevice(
        _usbVolumeDeviceKey,
      );
    }
  }

  void _handleUsbAudioEvent() {
    final event = usbAudioEventNotifier.value;
    if (event == null || event.type != UsbAudioDeviceEventType.removed) return;
    // 等待云端数据时旧独占会话可能已经停下，拔出后不能自动从扬声器起播。
    if (loadingSong && !event.status.hasConnectedUsbAudioDevice) {
      updateIsPlaying(false);
    }
    if (event.deviceId != _usbAudioDeviceId || !_usbExclusiveActive) return;
    final position = _usbExclusivePosition;
    updateIsPlaying(false);
    updatePlaybackState(postion: position);
    usbAudioService.markExclusiveDeviceRemoved(position: position);
  }

  void _prepareUsbExclusiveVolume() {
    _handleUsbAudioStatus();
    final volume = usbAudioPreferences.volumeForDevice(_usbVolumeDeviceKey);
    _cancelVolumeRamp();
    _appliedUserVolume = volume;
    _volumeRampTarget = volume;
    usbExclusiveVolumeNotifier.value = volume;
    volumeNotifier.value = volume;
    _player.setVolume(_perceptualVolumeGain(volume) * 100);
  }

  void _restoreSharedVolume() {
    _cancelVolumeRamp();
    final volume = outputUserVolume(
      active: false,
      requested: _sharedUserVolume,
    );
    _sharedUserVolume = volume;
    _appliedUserVolume = volume;
    _volumeRampTarget = volume;
    volumeNotifier.value = volume;
    _player.setVolume(_perceptualVolumeGain(volume) * 100);
  }

  void _rememberUsbExclusiveVolume(double volume) {
    final next = volume.clamp(0.0, 1.0).toDouble();
    usbExclusiveVolumeNotifier.value = next;
    usbAudioPreferences.setVolumeForDevice(_usbVolumeDeviceKey, next);
    setting.save();
  }

  void _updateCurrentLyricIndex(Duration position) {
    final currentSong = currentSongNotifier.value;
    if (currentSong == null ||
        loadingSong ||
        position < Duration.zero ||
        currentSongNotifier.value!.parsedLyrics == null) {
      return;
    }
    int tmp = currentLyricsIndexNotifier.value;
    final lines = currentSong.parsedLyrics!.lines;
    if (lines.isEmpty) return;

    position += Duration(milliseconds: currentSong.lyricsTimeOffset);

    // The rows and the iOS widget both highlight every simultaneously
    // active line (duet), so track that set independently of the primary
    // index — with overlapping lines its boundaries differ from the index's.
    // Computed before the fast path below so a set change is never swallowed
    // by it, and pushed only when it actually changes (line boundaries),
    // never on every position tick.
    final active = activeLyricIndices(lines, position);
    if (!listEquals(active, lyricsActiveIndicesNotifier.value)) {
      lyricsActiveIndicesNotifier.value = active;
    }
    final widgetActive = active.isEmpty ? '-1' : active.join(',');
    final widgetActiveChanged = widgetActive != _lastWidgetLyricsActive;
    _lastWidgetLyricsActive = widgetActive;

    if (tmp >= 0 &&
        tmp + 1 < lines.length &&
        position >= lines[tmp].start &&
        position <= lines[tmp + 1].start &&
        !widgetActiveChanged) {
      return;
    }

    int current = -1;
    if (position >= lines.last.start) {
      current = lines.length - 1;
    } else {
      for (int i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (position < line.start) {
          break;
        }
        if (current == -1 || line.start > lines[current].start) {
          current = i;
        }
      }
    }

    final indexChanged = current != currentLyricsIndexNotifier.value;
    if (indexChanged) {
      currentLyricsIndexNotifier.value = current;

      if (controlCenterLyricsNotifier.value) {
        updateServiceMediaItem(
          currentSong,
          lyric: current < 0 ? null : lines[current].text,
        );
        updatePlaybackState();
      }
    }

    if ((indexChanged || widgetActiveChanged) && Platform.isIOS) {
      HomeWidgetService.updateLyricsIndex(active);
    }
  }

  Future<void> updateIsPlaying(bool isPlaying) async {
    if (isPlaying) {
      _playLastSyncTime = DateTime.now();
    } else if (_playLastSyncTime != null) {
      _playedDuration += DateTime.now().difference(_playLastSyncTime!);
      _playLastSyncTime = null;
    }
    needPause = false;
    isPlayingNotifier.value = isPlaying;
    if (Platform.isWindows) {
      if (!windowIsClosed) {
        setupTaskbar();
      }
    } else if (Platform.isIOS) {
      await HomeWidgetService.updateIsPlaying();
    }
  }

  void updatePlaybackState({Duration? postion, bool stop = false}) {
    final position =
        postion ??
        (_usbExclusiveActive ? _usbExclusivePosition : _player.state.position);
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          isPlayingNotifier.value ? MediaControl.pause : MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: {MediaAction.seek},
        playing: isPlayingNotifier.value,
        processingState: stop ? .idle : .ready,
        speed: _usbExclusiveActive ? 1.0 : _player.state.rate,
        updatePosition: position,
      ),
    );
  }

  void _handleUsbExclusiveState() {
    final state = usbExclusivePlaybackStateNotifier.value;
    final previousTrack = loadingSong && state.playbackId != 'load-$_loadGeneration';
    if (previousTrack && state.active) return;
    final wasActive = _usbExclusiveActive;
    final interruptedPosition = trustedUsbExclusivePosition(
      current: _usbExclusivePosition,
      reported: state.position,
      stateActive: state.active,
    );
    _usbExclusivePosition = interruptedPosition;
    _usbExclusiveActive = state.active;
    _durationController.add(getCurrentDuration());
    if (wasActive && !state.active) {
      _cancelVolumeRamp();
      _cancelOutputGainRamp();
      _restoreSharedVolume();
    }
    _publishAndroidPlaybackInfo();

    if (state.active) {
      if (!wasActive &&
          state.hardwareVolumeActive &&
          state.hardwareVolumeReadbackVerified &&
          state.hardwareVolumeGainQ16 != null) {
        _syncUsbHardwareVolume(
          gainQ16: state.hardwareVolumeGainQ16!,
          replayGainDb: state.replayGainMilliDb / 1000,
          isDsd: currentSongNotifier.value?.isDsd == true,
          dsdGainCompensationDb:
              usbAudioPreferences.dsdGainCompensationNotifier.value,
          showOverlay: false,
        );
      }
      // 起播请求已经带上安全起始增益；激活后按固定节奏继续渐升。
      if (!wasActive) {
        _scheduleOutputGainRamp();
      }
      // 独占播放时，位置由独占链路上报，驱动进度流。
      _positionController.add(state.position);
      if (isPlayingNotifier.value != state.playing) {
        updateIsPlaying(state.playing);
      }
      updatePlaybackState(postion: state.position);
      return;
    }

    // 切歌中旧曲的结束或中断不能再次跳歌，或把新曲切回共享输出。
    if (previousTrack) return;
    if (wasActive && state.message?.contains('completed') == true) {
      logger.output("usb exclusive completed -> auto advance");
      debugPrint("usb exclusive completed -> auto advance");
      // 对齐共享路径 completed 分支的语义：单曲循环重载当前曲、睡眠定时器播完暂停
      final needPauseTmp = needPause;
      final generation = _loadGeneration;
      unawaited(() async {
        while (Loader.busy) {
          await Future.delayed(Duration(milliseconds: 50));
        }
        if (generation != _loadGeneration) return;
        if (playModeNotifier.value == 2) {
          // repeat
          await load();
        } else {
          await skipToNext();
        }
        if (needPauseTmp) {
          await pause();
        }
      }());
    } else if (shouldStartUsbOutputHandoff(
      wasActive: wasActive,
      intentionalStop: _intentionalExclusiveStop,
      handoffInProgress: _usbOutputHandoffInProgress,
      completed: false,
    )) {
      logger.output(
        "usb exclusive interrupted -> safe system output handoff:${state.message}",
      );
      debugPrint(
        "usb exclusive interrupted -> safe system output handoff:${state.message}",
      );
      unawaited(
        _handoffToSystemOutputAfterExclusiveInterrupt(interruptedPosition),
      );
    }
  }

  Future<void> _stopPlayerForUsbExclusive() async {
    _suppressPlayerCompleted = true;
    try {
      await _player.stop();
    } finally {
      scheduleMicrotask(() {
        _suppressPlayerCompleted = false;
      });
    }
  }

  /// 主动停止独占（切歌/停止播放）时置标志，避免独占状态监听把这次失活
  /// 误判成意外中断而触发回退续播。
  Future<void> _stopExclusiveIntentionally() async {
    _intentionalExclusiveStop = true;
    try {
      await usbAudioService.stopExclusivePlayback();
    } finally {
      _intentionalExclusiveStop = false;
    }
  }

  /// 面板或诊断只读 mpv 当前格式，不改变播放器属性或输出策略。
  Future<Map<String, Object?>> collectSharedAudioDiagnostics() async {
    final generation = _loadGeneration;
    final snapshot = <String, Object?>{
      'capturedAtMs': DateTime.now().millisecondsSinceEpoch,
      'exclusiveActive': _usbExclusiveActive,
      'playing': _player.state.playing,
      'loading': loadingSong,
      if (_sharedPlaybackError != null) 'playerError': _sharedPlaybackError,
    };
    if (_usbExclusiveActive || loadingSong || _sharedPlaybackOpenFailed) {
      return snapshot;
    }
    final player = _player.platform as NativePlayer;
    try {
      final path = await player.getProperty('path');
      snapshot['input'] = path.isEmpty
          ? 'unavailable'
          : path.startsWith('sylvakru-flac://')
          ? 'libFLAC RF64 stream'
          : 'ordinary mpv input';
      for (final property in const [
        'current-ao',
        'audio-codec-name',
        'audio-params/format',
        'audio-params/samplerate',
        'audio-params/channel-count',
        'audio-out-params/format',
        'audio-out-params/samplerate',
        'audio-out-params/channel-count',
      ]) {
        final value = await player.getProperty(property);
        snapshot[property] = value.isEmpty ? 'unavailable' : value;
      }
    } catch (error) {
      snapshot['error'] = error.toString();
    }
    if (generation != _loadGeneration ||
        _usbExclusiveActive ||
        loadingSong ||
        _sharedPlaybackOpenFailed) {
      return {
        'error': 'Playback changed during capture; export again.',
        if (_sharedPlaybackOpenFailed) 'playerError': _sharedPlaybackError,
      };
    }
    return snapshot;
  }

  /// 用系统输出（media_kit）打开歌曲并按当前播放状态起播。
  /// 供 load() 非独占分支与独占意外中断回退续播复用。
  Future<void> _openPlayerMedia(
    MyAudioMetadata currentSong, {
    Duration? start,
  }) async {
    final generation = _loadGeneration;
    _sharedPlaybackError = null;
    _sharedPlaybackOpenFailed = false;
    if (currentSong.cacheExist) {
      final resource = await usbAudioService.prepareSharedFlacPlayback(
        playerHandle: await _player.handle,
        path: currentSong.cachePath!,
        sourceFormat: currentSong.format,
      );
      if (generation != _loadGeneration) return;
      await _player.open(Media(resource, start: start), play: false);
      await _applySharedReplayGain(
        outputUserVolume(active: false, requested: volumeNotifier.value),
        establishBaseline: true,
      );
      if (generation == _loadGeneration && isPlayingNotifier.value) {
        await _player.play();
      }
      return;
    }
    String? resource;
    bool needHeader = false;
    switch (sourceType) {
      case .webdav:
        final tmpPath = await covertToRedirectPathIfNeed(currentSong.path!);
        if (tmpPath == null) {
          needHeader = true;
        } else {
          resource = tmpPath;
        }
        break;
      case .navidrome:
      case .emby:
        await streamClient?.ping();
        if (generation != _loadGeneration) return;
        resource = streamClient?.getStreamUrl(currentSong.id);
        break;
      case .feiniu:
        final client = streamClient;
        final authenticated = client is FeiniuClient && await client.ping();
        if (generation != _loadGeneration) return;
        if (!authenticated) {
          throw StateError('Feiniu music authentication failed');
        }
        resource = client.getStreamUrl(currentSong.id);
        break;
      default:
        break;
    }
    resource ??= currentSong.path!;
    // libmpv's bundled ffmpeg does TLS with macOS Secure Transport, which
    // cannot negotiate TLS 1.3 - servers requiring it kill the handshake
    // regardless of any proxy setting. Dart's HttpClient handles TLS 1.3
    // and the system proxy, so remote streams are re-served to mpv over
    // plain localhost HTTP (see StreamRelay).
    final remoteUri = Uri.tryParse(resource);
    final isRemoteStream =
        remoteUri != null &&
        (remoteUri.scheme == 'https' || remoteUri.scheme == 'http') &&
        remoteUri.host != '127.0.0.1' &&
        remoteUri.host != 'localhost' &&
        remoteUri.host != '::1';
    if (isRemoteStream) {
      resource = await streamRelay.register(
        resource,
        isStreamSource
            ? streamClient?.headers
            : needHeader
            ? webdavClient?.headers
            : null,
      );
    }
    resource = await usbAudioService.prepareSharedFlacPlayback(
      playerHandle: await _player.handle,
      path: resource,
      sourceFormat: currentSong.format,
    );
    if (generation != _loadGeneration) return;
    await _player.open(
      Media(
        resource,
        httpHeaders: isRemoteStream
            ? null
            : isStreamSource
            ? streamClient?.headers
            : needHeader
            ? webdavClient?.headers
            : null,
        start: start,
      ),
      play: false,
    );
    await _applySharedReplayGain(
      outputUserVolume(active: false, requested: volumeNotifier.value),
      establishBaseline: true,
    );
    if (generation == _loadGeneration && isPlayingNotifier.value) {
      await _player.play();
    }
  }

  /// 独占播放中途意外中断时切换到共享输出并恢复位置，但保持暂停。
  Future<void> _handoffToSystemOutputAfterExclusiveInterrupt(
    Duration position,
  ) async {
    if (_usbOutputHandoffInProgress) return;
    final currentSong = currentSongNotifier.value;
    if (currentSong == null) {
      return;
    }
    final generation = _loadGeneration;
    _usbOutputHandoffInProgress = true;
    _usbOutputHandoffGeneration = generation;
    updateIsPlaying(false);
    updatePlaybackState(postion: position);
    try {
      await _applyUsbOutputForSong(currentSong);
      if (generation != _loadGeneration) return;
      await _openPlayerMedia(currentSong);
      if (generation != _loadGeneration) return;
      if (position > Duration.zero) {
        // 流式媒体 open 后未就绪时 mpv 会丢弃 seek（进度直接回零），
        // 等 duration 出来再定位；超时就放弃定位，不卡住回退。
        if (_player.state.duration <= Duration.zero) {
          await _player.stream.duration
              .firstWhere((duration) => duration > Duration.zero)
              .timeout(
                const Duration(seconds: 5),
                onTimeout: () => Duration.zero,
              );
        }
        if (generation != _loadGeneration) return;
        await _player.seek(position);
      }
      _positionController.add(position);
      updatePlaybackState(postion: position);
    } catch (error) {
      logger.output("usb exclusive interrupt handoff failed:$error");
      debugPrint("usb exclusive interrupt handoff failed:$error");
    } finally {
      if (_usbOutputHandoffGeneration == generation) {
        _usbOutputHandoffInProgress = false;
        _usbOutputHandoffGeneration = null;
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _backgroundLyricTimer?.cancel();
    if (Platform.isAndroid && state == AppLifecycleState.paused) {
      // 桌面接管状态栏后重发当前行，不必等到下一句。
      _backgroundLyricTimer = Timer(const Duration(milliseconds: 300), () {
        if (loadingSong || Loader.busy || !isPlayingNotifier.value) return;
        _superLyric.reset();
        unawaited(_superLyric.publishAt(getPosition()));
      });
    }
    if (!_usbExclusiveActive) {
      return;
    }
    final targetBufferMs = _exclusiveTargetBufferMsForLifecycle(state);
    debugPrint("usb exclusive lifecycle=$state targetBufferMs=$targetBufferMs");
    unawaited(usbAudioService.setExclusiveTargetBufferMs(targetBufferMs));
  }

  int _exclusiveTargetBufferMsForLifecycle(AppLifecycleState? state) {
    return preferredUsbExclusiveTargetBufferMs(
      background: switch (state) {
        AppLifecycleState.resumed => false,
        AppLifecycleState.inactive ||
        AppLifecycleState.hidden ||
        AppLifecycleState.paused ||
        AppLifecycleState.detached => true,
        null => false,
      },
    );
  }

  void _prepare() {
    final sourceDir = Directory('${appSupportDir.path}/${sourceType.name}');
    sourceDir.createSync(recursive: true);
    for (final name in [
      'play_state.json',
      'position_state.json',
      'play_queue_state.json',
    ]) {
      final target = File('${sourceDir.path}/$name');
      final legacy = File('${appSupportDir.path}/$name');
      if (!target.existsSync() && legacy.existsSync()) {
        legacy.copySync(target.path);
      }
    }
    _playQueueState = File(
      "${appSupportDir.path}/${sourceType.name}/play_queue_state.json",
    );
    if (!(_playQueueState!.existsSync())) {
      _playQueueState!.createSync(recursive: true);
      _savePlayQueueState();
    }

    _playState = File(
      "${appSupportDir.path}/${sourceType.name}/play_state.json",
    );
    if (!(_playState.existsSync())) {
      _playState.createSync(recursive: true);
      savePlayState();
    }
    _equalizerState = File("${appSupportDir.path}/equalizer_state.json");
    if (!(_equalizerState.existsSync())) {
      saveEqualizerState();
    }

    _positionState = File(
      "${appSupportDir.path}/${sourceType.name}/position_state.json",
    );
    if (!(_positionState.existsSync())) {
      _positionState.createSync(recursive: true);
      _positionState.writeAsString(Duration.zero.inMilliseconds.toString());
    }
  }

  List<MyAudioMetadata> _restoreQueue(List<dynamic>? rawList) {
    final result = <MyAudioMetadata>[];

    for (final id in rawList ?? []) {
      final song = library.id2Song[id];
      if (song != null) result.add(song);
    }

    return result;
  }

  Future<void> loadStates() async {
    library.replayGainMetadataChangedNotifier.removeListener(
      _handleReplayGainMetadataChanged,
    );
    library.replayGainMetadataChangedNotifier.addListener(
      _handleReplayGainMetadataChanged,
    );
    _prepare();
    await _loadPlayState();
    await _loadPlayQueueState();
    await _loadEqualizerState();
    await _tryPlay();
  }

  Future<void> _loadPlayQueueState() async {
    final content = await _playQueueState!.readAsString();

    final json = jsonDecode(content) as Map<String, dynamic>;

    if (sourceType == .feiniu &&
        (json['server'] != streamClient?.baseUrl ||
            json['username'] != streamClient?.username)) {
      return;
    }
    _playQueueTmp.addAll(_restoreQueue(json['playQueueTmp']));
    playQueue.addAll(_restoreQueue(json['playQueue']));

    // 首次升级时将旧远端队列保存到本地，保留远端歌单作为备份。
    if ((sourceType == .navidrome || sourceType == .emby) &&
        !File(getSyncedFilePath(sourceType)).existsSync()) {
      final playlists = await streamClient?.getPlaylists();
      for (final playlist in playlists ?? []) {
        if (playlist.name != '_sylvakru_play_queue_' || playlist.id == null) {
          continue;
        }
        final songs = await streamClient?.getPlaylistSongs(playlist.id!);
        if (songs == null) break;
        playQueue
          ..clear()
          ..addAll(_restoreQueue(songs.map((song) => song.id).toList()));
        _playQueueTmp
          ..clear()
          ..addAll(playQueue);
        await _savePlayQueueState();
        break;
      }
    }
  }

  Future<void> _savePlayQueueState() async {
    _playQueueState!.writeAsStringSync(
      jsonEncode({
        if (sourceType == .feiniu) ...{
          'server': streamClient?.baseUrl,
          'username': streamClient?.username,
        },
        'playQueueTmp': _playQueueTmp.map((e) => e.id).toList(),
        'playQueue': playQueue.map((e) => e.id).toList(),
      }),
    );
  }

  Future<void> _tryPlay() async {
    if (!_started && autoPlayOnStartupNotifier.value) {
      if (playQueue.isEmpty) {
        currentIndex = 0;
        playQueue = List.from(library.songList);
      }
      if (playQueue.isNotEmpty) {
        isPlayingNotifier.value = true;
      } else {
        currentIndex = -1;
      }
    }

    if (playQueue.isNotEmpty) {
      // reload may make some songs not in the library to be removed
      if (currentIndex == -1 || currentIndex >= playQueue.length) {
        currentIndex = 0;
      }

      final positionMs = await _positionState.readAsString();

      await load(start: Duration(milliseconds: int.tryParse(positionMs) ?? 0));

      if (isPlayingNotifier.value) {
        _startPositionTimer();
      }
    }

    if (!_started) {
      _started = true;
      if (autoPlayOnStartupNotifier.value) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (currentSongNotifier.value != null) {
            globalNavigatorKey.currentState?.push(
              DynamicLyricsPageRoute(
                pageBuilder: (_, _, _) => LyricsPageLayer(),
              ),
            );
          }
        });
      }
    }
  }

  Future<void> _loadPlayState() async {
    final content = await _playState.readAsString();
    final Map<String, dynamic> json =
        jsonDecode(content) as Map<String, dynamic>;

    currentIndex = json['currentIndex'] as int? ?? -1;
    playModeNotifier.value = json['playMode'] as int? ?? 0;
    _tmpPlayMode = json['tmpPlayMode'] as int? ?? 0;

    _handleUsbAudioStatus();
    final restoredVolume = outputUserVolume(
      active: false,
      requested: (json['volume'] as double? ?? 1),
    );
    _sharedUserVolume = restoredVolume;
    _appliedUserVolume = restoredVolume;
    _volumeRampTarget = restoredVolume;
    volumeNotifier.value = restoredVolume;
    _applyUserVolume(restoredVolume);
  }

  void _startPositionTimer() {
    _positionTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      _positionState.writeAsString(getPosition().inMilliseconds.toString());
    });
  }

  void savePlayState() {
    _playState.writeAsStringSync(
      jsonEncode({
        'currentIndex': currentIndex,
        'playMode': playModeNotifier.value,
        'tmpPlayMode': _tmpPlayMode,
        'volume': _sharedUserVolume,
      }),
    );
  }

  Future<void> _loadEqualizerState() async {
    if (!isPremiumNotifier.value) {
      return;
    }
    final content = await _equalizerState.readAsString();
    gains = (jsonDecode(content) as List<dynamic>).cast();
    await applyEqualizer();
  }

  void saveEqualizerState() {
    _equalizerState.writeAsStringSync(jsonEncode(gains));
  }

  void saveAllStates() async {
    await audioHandler._savePlayQueueState();
    audioHandler.savePlayState();
  }

  bool insert2Next(MyAudioMetadata song) {
    final result = PlayQueueLogic.insert2Next(playQueue, currentIndex, song);
    if (result == null) {
      return false;
    }
    currentIndex = result.currentIndex;
    if (result.wasNewlyInserted &&
        (playModeNotifier.value == 1 ||
            (playModeNotifier.value == 2 && audioHandler._tmpPlayMode == 1))) {
      _playQueueTmp.add(song);
    }
    return true;
  }

  bool add2Last(MyAudioMetadata song) {
    final result = PlayQueueLogic.add2Last(playQueue, currentIndex, song);
    if (result == null) {
      return false;
    }
    currentIndex = result.currentIndex;
    if (result.wasNewlyInserted &&
        (playModeNotifier.value == 1 ||
            (playModeNotifier.value == 2 && audioHandler._tmpPlayMode == 1))) {
      _playQueueTmp.add(song);
    }
    return true;
  }

  void singlePlay(MyAudioMetadata song) async {
    if (insert2Next(song)) {
      currentIndex = (currentIndex + 1) % playQueue.length;
      await load(playWhenReady: true);
    } else {
      await play();
    }
  }

  Future<void> setPlayQueue(
    List<MyAudioMetadata> source,
    int playMode, {
    int? targetIndex,
  }) async {
    if (targetIndex != null) {
      currentIndex = targetIndex;
    } else {
      currentIndex = playMode == 0 ? 0 : math.Random().nextInt(source.length);
      playModeNotifier.value = playMode;
    }
    playQueue = List.from(source);
    if (playModeNotifier.value == 1 ||
        (playModeNotifier.value == 2 && audioHandler._tmpPlayMode == 1)) {
      shuffle();
    }
    await load(playWhenReady: true);

    saveAllStates();
  }

  void reversePlayQueue() {
    if (playQueue.isEmpty) {
      return;
    }
    playQueue = playQueue.reversed.toList();
    currentIndex = playQueue.indexOf(currentSongNotifier.value!);
    saveAllStates();
  }

  void shuffle() {
    if (playQueue.isEmpty) {
      return;
    }
    _playQueueTmp = List.from(playQueue);
    final others = List.of(playQueue)..removeAt(currentIndex);
    others.shuffle();
    playQueue = [playQueue[currentIndex], ...others];
    currentIndex = 0;
  }

  void changePlayMode(int newPlayMode) async {
    if (newPlayMode == playModeNotifier.value) {
      return;
    }

    switch (newPlayMode) {
      case 0:
        if (_playQueueTmp.isNotEmpty) {
          playQueue = List.from(_playQueueTmp);
          _playQueueTmp = [];
          currentIndex = playQueue.indexOf(currentSongNotifier.value!);
        }
        break;
      case 1:
        if (_playQueueTmp.isEmpty) {
          shuffle();
        }
        break;
      default:
        break;
    }
    playModeNotifier.value = newPlayMode;
    if (newPlayMode != 2) {
      await _savePlayQueueState();
    }

    savePlayState();
  }

  void toggleRepeat() {
    if (playModeNotifier.value != 2) {
      _tmpPlayMode = playModeNotifier.value;
      playModeNotifier.value = 2;
    } else {
      playModeNotifier.value = _tmpPlayMode;
    }
    savePlayState();
  }

  void delete(int index) {
    MyAudioMetadata tmp = playQueue[index];
    if (_playQueueTmp.isNotEmpty) {
      _playQueueTmp.remove(tmp);
    }
    playQueue.removeAt(index);
  }

  Future<void> clear() async {
    stop();
    playQueue = [];
    _playQueueTmp = [];
    currentIndex = -1;
    currentSongNotifier.value = null;
    currentCoverArtColor = Colors.grey;
    saveAllStates();

    if (Platform.isIOS) {
      HomeWidgetService.updateNowPlayingWidget();
      HomeWidgetService.reloadPlaylistsWidget();
    }
  }

  Future<void> justClear() async {
    _endLoadGrace();
    _endStallGrace();
    library.replayGainMetadataChangedNotifier.removeListener(
      _handleReplayGainMetadataChanged,
    );
    ++_loadGeneration;
    loadingSong = false;
    if (_usbExclusiveActive) {
      await _stopExclusiveIntentionally();
      _usbExclusiveActive = false;
      _usbExclusivePosition = Duration.zero;
    }
    _cancelVolumeRamp();
    _cancelOutputGainRamp();
    await _player.stop();
    await _superLyric.sendStop();
    _superLyric.reset();
    updateIsPlaying(false);
    updatePlaybackState(stop: true);
    _positionTimer?.cancel();
    _positionTimer = null;

    playQueue = [];
    _playQueueTmp = [];
    currentIndex = -1;
    currentSongNotifier.value = null;
    currentCoverArtColor = Colors.grey;

    if (Platform.isIOS) {
      HomeWidgetService.updateNowPlayingWidget();
      HomeWidgetService.reloadPlaylistsWidget();
    }
  }

  List<MyAudioMetadata> getNewQueue(List<MyAudioMetadata> oldQueue) {
    final List<MyAudioMetadata> newPlayQueue = [];
    for (final song in oldQueue) {
      final newSong = library.id2Song[song.id];
      if (newSong != null) {
        newPlayQueue.add(newSong);
      }
    }
    return newPlayQueue;
  }

  Future<void> sync() async {
    playQueue = getNewQueue(playQueue);
    _playQueueTmp = getNewQueue(_playQueueTmp);
    final currentSong = currentSongNotifier.value;
    if (currentSong != null) {
      final tmpCurrentSong = library.id2Song[currentSong.id];
      if (tmpCurrentSong != null) {
        final generation = _loadGeneration;
        await setParsedLyrics(tmpCurrentSong);
        final color = await computeColor(tmpCurrentSong.picture);
        if (generation != _loadGeneration) return;
        _applyCoverColor(color);
        _superLyric.updateLines(tmpCurrentSong.parsedLyrics!.lines);
        currentSongNotifier.value = tmpCurrentSong;
        currentIndex = playQueue.indexOf(tmpCurrentSong);
        updateServiceMediaItem(tmpCurrentSong);
      } else {
        currentSongNotifier.value = null;
        currentIndex = -1;
        if (playQueue.isNotEmpty) {
          await skipToNext();
        } else {
          await stop();
        }
      }
    }
    saveAllStates();
  }

  void _applyCoverColor(Color coverArtColor) {
    currentCoverArtColor = coverArtColor;
    updateHoverFocusColor();
    contrastColorTheme = ContrastColorGenerator.generate(currentCoverArtColor);
    if (lyricsPageThemeNotifier.value == .vivid) {
      colorManager.updateLyricsPageColors();
    }

    if (viewModeNotifier.value == .mini) {
      colorManager.updateMiniViewColors();
    }
  }

  // iOS: keeps the app running while a song loads in the background. The
  // grace ends when buffering settles after MPV_EVENT_START_FILE; the player
  // reset before that event also emits buffering=false, so only a false
  // following a true counts as loaded.
  Future<void> _beginLoadGrace() async {
    await _endLoadGrace();
    _loadGraceToken = await BackgroundTaskService.begin();
    if (_loadGraceToken == null) {
      return;
    }
    _loadGraceSawBuffering = false;
    _loadGraceSub = _player.stream.buffering.listen((buffering) async {
      if (buffering) {
        _loadGraceSawBuffering = true;
      } else if (_loadGraceSawBuffering) {
        _endLoadGrace();
      }
    });
  }

  Future<void> _endLoadGrace() async {
    _loadGraceSub?.cancel();
    _loadGraceSub = null;
    final token = _loadGraceToken;
    _loadGraceToken = null;
    await BackgroundTaskService.end(token);
  }

  // iOS: a widget tap wakes the app in the background with only a few seconds
  // of runtime, which can suspend it before playback becomes audible (Dart
  // ran, but no sound). Holds a background task until the first position tick
  // (audio flowing) or the timeout, whichever comes first.
  Future<void> beginWidgetCommandGrace() async {
    await endWidgetCommandGrace();
    _widgetCommandToken = await BackgroundTaskService.begin();
    if (_widgetCommandToken == null) {
      return;
    }

    _widgetCommandTimer = Timer(Duration(seconds: 15), endWidgetCommandGrace);
  }

  Future<void> endWidgetCommandGrace() async {
    _widgetCommandSub?.cancel();
    _widgetCommandSub = null;
    _widgetCommandTimer?.cancel();
    _widgetCommandTimer = null;
    final token = _widgetCommandToken;
    _widgetCommandToken = null;
    await BackgroundTaskService.end(token);
  }

  Future<void> _beginStallGrace() async {
    if (!Platform.isIOS || _stallGraceArming || _stallGraceToken != null) {
      return;
    }
    if (!loadingSong && !isPlayingNotifier.value) {
      return;
    }
    _stallGraceArming = true;
    _stallGraceToken = await BackgroundTaskService.begin();
    _stallGraceArming = false;
  }

  Future<void> _endStallGrace() async {
    final token = _stallGraceToken;
    _stallGraceToken = null;
    await BackgroundTaskService.end(token);
  }

  Future<void> load({Duration? start, bool playWhenReady = false}) async {
    final generation = ++_loadGeneration;
    // iOS only: request background execution time for the lyrics fetch,
    // stream ping, player open and buffering below.
    await _beginLoadGrace();
    if (generation != _loadGeneration || playQueue.isEmpty) return;

    _cancelVolumeRamp();
    _cancelOutputGainRamp();
    final previousSong = currentSongNotifier.value;
    final previousNext = previousSong == null
        ? null
        : playQueue[(playQueue.indexOf(previousSong) + 1) % playQueue.length];
    if (previousSong != null) {
      if (_playLastSyncTime != null) {
        _playedDuration += DateTime.now().difference(_playLastSyncTime!);
      }
      if (_player.state.duration.inSeconds > 0) {
        double times =
            _playedDuration.inSeconds / _player.state.duration.inSeconds;
        if (times > 0.5) {
          library.tryAddCache(previousSong);
          history.addSongTimes(previousSong, times.round());
        }
      }
    }
    _playLastSyncTime = null;
    _playedDuration = Duration.zero;

    // save currentIndex
    savePlayState();

    final currentSong = playQueue[currentIndex];

    loadingSong = true;
    if (playWhenReady) unawaited(updateIsPlaying(true));

    unawaited(library.supplementReplayGainForPlayback(currentSong));
    // 取色不等待网络歌词。命中缓存时在切换曲目之前就应用对应配色。
    final lyricsReady = setParsedLyrics(currentSong);
    final lyricsPending = currentSong.parsedLyrics!.lines.isEmpty;
    final picture = currentSong.picture;
    _applyCoverColor(picture.color ?? Colors.grey);
    if (picture.color == null) {
      unawaited(computeColor(picture).then((color) {
        if (generation != _loadGeneration || currentSong.picture != picture) {
          return;
        }
        _applyCoverColor(color);
        if (viewModeNotifier.value == .bigPicture && useCurrentSongForBg) {
          colorManager.updateBigPictureRelatedColors(picture);
        }
        updateLyricsNotifier.value++;
      }));
    }
    _currentReplayGain = replayGainFor(
      currentSong,
      usbAudioPreferences.replayGainModeNotifier.value,
      fallbackDb: usbAudioPreferences.replayGainFallbackDbNotifier.value
          .toDouble(),
    );
    _superLyric.updateLines(currentSong.parsedLyrics!.lines);

    currentSongNotifier.value = currentSong;
    unawaited(
      lyricsReady
          .then((_) {
            if (!lyricsPending || generation != _loadGeneration) {
              return;
            }
            _superLyric.updateLines(currentSong.parsedLyrics!.lines);
            updateLyricsNotifier.value++;
            if (!loadingSong && isPlayingNotifier.value) {
              unawaited(_superLyric.publishAt(getPosition()));
            }
          })
          .catchError((Object error) {
            logger.output("set lyrics failed:$error");
          }),
    );

    // 未缓存的云端曲目需要等下载。先停旧写线程，保留原生会话供新曲复用。
    final waitingForCloud = sourceType != .local && !currentSong.cacheExist;
    final replacingUsbExclusive = _usbExclusiveActive && !waitingForCloud;
    currentLyricsIndexNotifier.value = -1;
    lyricsActiveIndicesNotifier.value = const [];
    _lastWidgetLyricsActive = '-1';

    if (Platform.isIOS) {
      await HomeWidgetService.updateNowPlayingWidget();
      // update colors
      await HomeWidgetService.reloadPlaylistsWidget();
    }

    try {
      if (!replacingUsbExclusive) {
        await _stopExclusiveIntentionally();
        if (generation != _loadGeneration) return;
        _usbExclusiveActive = false;
        _usbExclusivePosition = Duration.zero;
      }
      if (previousSong != null && previousSong != currentSong) {
        library.cancelCacheDownload(previousSong);
      }
      if (previousNext != null && previousNext != currentSong) {
        library.cancelCacheDownload(previousNext);
      }

      final openedExclusive = await _tryOpenUsbExclusive(
        currentSong,
        generation: generation,
        replaceActive: replacingUsbExclusive,
      );
      if (generation != _loadGeneration) {
        return;
      }
      if (openedExclusive) {
        await _stopPlayerForUsbExclusive();
        if (generation != _loadGeneration) return;
        // 记住播放位置：独占链路用 seek 恢复起播位置（seek 内部处理独占分支）
        if (start != null && start > Duration.zero) {
          await seek(start);
        }
        if (isPlayingNotifier.value) {
          _playLastSyncTime = DateTime.now();
        }
      } else {
        if (replacingUsbExclusive) {
          await _stopExclusiveIntentionally();
          if (generation != _loadGeneration) return;
          _usbExclusiveActive = false;
          _usbExclusivePosition = Duration.zero;
        }
        await _applyUsbOutputForSong(currentSong);
        if (generation != _loadGeneration) {
          return;
        }
        await _openPlayerMedia(currentSong, start: start);
      }

      if (generation != _loadGeneration) return;
      if (isPlayingNotifier.value) {
        _playLastSyncTime = DateTime.now();
      }
    } catch (error) {
      if (generation != _loadGeneration) return;
      if (replacingUsbExclusive && generation == _loadGeneration) {
        await _stopExclusiveIntentionally();
        if (generation != _loadGeneration) return;
        _usbExclusiveActive = false;
        _usbExclusivePosition = Duration.zero;
      }
      // stop 完成前可能仍读到上一条 PCM；失败标记仅用于屏蔽这段旧的显示数据。
      if (generation == _loadGeneration) {
        _sharedPlaybackOpenFailed = true;
        _sharedPlaybackError = error.toString();
      }
      _player.stop();
      await updateIsPlaying(false);
      if (generation != _loadGeneration) return;
      logger.output("[${currentSong.title}] $error");
    }

    updateServiceMediaItem(currentSong);

    final startPosition = start ?? Duration.zero;
    if (isPlayingNotifier.value) {
      unawaited(_superLyric.publishAt(startPosition));
    } else {
      _superLyric.reset();
      unawaited(_superLyric.sendStop());
    }
    if (isPlayingNotifier.value) _startPositionTimer();
    updatePlaybackState(postion: startPosition);
    _prefetchNextSongCache();
    if (start == null) _positionState.writeAsString('0');

    loadingSong = false;
  }

  /// 独占模式连播优化：当前曲开播后预下载队列下一首云端歌曲，
  /// 自动切歌时下一首已整首缓存，可直接走独占。先等当前曲的缓存
  /// 下载完（tryAddCache 按路径去重，重复调用会合并），避免抢带宽。
  void _prefetchNextSongCache() {
    if (playQueue.length < 2) {
      return;
    }
    final current = playQueue[currentIndex];
    final next = playQueue[(currentIndex + 1) % playQueue.length];
    // 共享输出也提前补读下一首标签，减少开播后从回退增益切换到标签增益。
    unawaited(library.supplementReplayGainForPlayback(next));
    if (!Platform.isAndroid ||
        !usbAudioPreferences.performanceModeNotifier.value) {
      return;
    }
    final generation = _loadGeneration;
    if (sourceType == .local || next.cacheExist) {
      return;
    }
    unawaited(() async {
      try {
        await library.tryAddCache(current);
        if (generation != _loadGeneration ||
            currentSongNotifier.value != current) {
          return;
        }
        await library.tryAddCache(next);
        if (generation != _loadGeneration ||
            currentSongNotifier.value != current) {
          return;
        }
        logger.output("prefetched next song cache:${next.title}");
      } catch (error) {
        logger.output("prefetch next cache failed:$error");
      }
    }());
  }

  Future<bool> _tryOpenUsbExclusive(
    MyAudioMetadata song, {
    required int generation,
    bool replaceActive = false,
  }) async {
    if (!_shouldTryUsbExclusive(song)) {
      return false;
    }

    final isDsd = song.isDsd;
    if (isDsd && usbAudioPreferences.dsdModeNotifier.value == UsbDsdMode.pcm) {
      // DSD 模式=PCM：由共享路径（mpv/libavcodec）解码转 PCM，不进独占直驱
      logger.output("usb exclusive skipped:dsd pcm mode -> shared output");
      debugPrint("usb exclusive skipped:dsd pcm mode -> shared output");
      return false;
    }

    final capability = await usbAudioService.getExclusiveCapabilities();
    if (generation != _loadGeneration) return false;
    var exclusiveCapability = capability;
    if (exclusiveCapability.available &&
        !exclusiveCapability.permissionGranted) {
      logger.output(
        "usb exclusive requesting permission:${exclusiveCapability.message}",
      );
      debugPrint(
        "usb exclusive requesting permission:${exclusiveCapability.message}",
      );
      await usbAudioService.probeExclusiveAccess();
      exclusiveCapability = await usbAudioService.getExclusiveCapabilities();
    }

    if (!exclusiveCapability.available ||
        !exclusiveCapability.permissionGranted) {
      logger.output("usb exclusive unavailable:${exclusiveCapability.message}");
      debugPrint("usb exclusive unavailable:${exclusiveCapability.message}");
      return false;
    }

    // DSD 走 DoP 时输出帧率由引擎按文件头计算（DSD 速率 ÷ 16），不做采样率白名单校验
    final exclusiveSampleRate = isDsd
        ? null
        : _preferredExclusiveSampleRate(song);
    if (!isDsd && exclusiveSampleRate == null) {
      // 源采样率无法在独占直驱下与 DAC 时钟对齐（没有 SRC），干净回退到系统输出而不是变调播放。
      logger.output(
        "usb exclusive fallback:unsupported source samplerate=${song.samplerate}",
      );
      debugPrint(
        "usb exclusive fallback:unsupported source samplerate=${song.samplerate}",
      );
      return false;
    }

    if (generation != _loadGeneration) return false;
    if (sourceType != .local && !song.cacheExist && _player.state.playing) {
      await _stopPlayerForUsbExclusive();
      if (generation != _loadGeneration) return false;
    }
    final filePath = await _exclusivePlayablePath(song, generation: generation);
    if (filePath == null) {
      return false;
    }
    // .part 表示缓存还在下载中，走流式独占（引擎按增长中的文件读取）
    final streaming = filePath.endsWith('.part');

    if (generation != _loadGeneration) {
      // 权限弹窗/路径解析期间用户已切到别的歌，放弃启动独占
      return false;
    }

    _prepareUsbExclusiveVolume();
    final digitalGain = usbExclusiveDigitalVolumeGain(volumeNotifier.value);
    final dsdCompensationDb = isDsd
        ? usbAudioPreferences.dsdGainCompensationNotifier.value
        : 0;
    final transition = safeOutputGainTransition(
      appliedGain: _appliedOutputGain,
      userGain: digitalGain,
      adjustmentDb: _effectiveReplayGainDb(digitalGain) + dsdCompensationDb,
    );
    final previousOutputGain = _appliedOutputGain;
    _appliedOutputGain = transition.appliedGain;
    final request = UsbExclusivePlaybackRequest(
      playbackId: 'load-$generation',
      filePath: filePath,
      title: getTitle(song),
      sourceFormat: _normalizedExclusiveFormat(song),
      sampleRate: exclusiveSampleRate,
      bitDepth: isDsd ? null : _preferredExclusiveBitDepth(),
      dsdMode: isDsd ? usbAudioPreferences.dsdModeNotifier.value.name : null,
      volumeGain: digitalGain,
      replayGainDb: transition.adjustmentDb - dsdCompensationDb,
      volumeMode: usbAudioPreferences.volumeControlModeNotifier.value.name,
      dsdGainCompensationDb: dsdCompensationDb,
      smoothVolumeHandoff:
          usbAudioPreferences.volumeSmoothHandoffNotifier.value,
      targetBufferMs: _exclusiveTargetBufferMsForLifecycle(
        WidgetsBinding.instance.lifecycleState,
      ),
      startPaused: !isPlayingNotifier.value,
      streaming: streaming,
      totalBytes: streaming ? _estimateStreamTotalBytes(song) : null,
      replaceActive: replaceActive,
    );
    late final UsbExclusivePlaybackState state;
    final previousIntentionalStop = _intentionalExclusiveStop;
    if (replaceActive) {
      _intentionalExclusiveStop = true;
    }
    try {
      state = await usbAudioService.startExclusivePlayback(request);
    } catch (_) {
      _appliedOutputGain = previousOutputGain;
      _restoreSharedVolume();
      rethrow;
    } finally {
      if (replaceActive) {
        _intentionalExclusiveStop = previousIntentionalStop;
      }
    }

    if (generation != _loadGeneration) return false;
    if (!state.active) {
      _appliedOutputGain = previousOutputGain;
      _restoreSharedVolume();
      logger.output("usb exclusive fallback:${state.message}");
      debugPrint("usb exclusive fallback:${state.message}");
      return false;
    }

    _usbExclusiveActive = true;
    _publishExclusiveReplayGainState(state);
    if (transition.needsRamp) {
      _scheduleOutputGainRamp();
    }
    _usbExclusivePosition = state.position;
    updateIsPlaying(state.playing);
    updatePlaybackState(postion: state.position);
    debugPrint(
      "usb exclusive opened: active=${state.active}, playing=${state.playing}, position=${state.position.inMilliseconds}",
    );
    return true;
  }

  bool _shouldTryUsbExclusive(MyAudioMetadata song) {
    if (!Platform.isAndroid) {
      logger.output("usb exclusive skipped:not android");
      debugPrint("usb exclusive skipped:not android");
      return false;
    }
    if (!usbAudioPreferences.performanceModeNotifier.value) {
      logger.output("usb exclusive skipped:performance mode off");
      debugPrint("usb exclusive skipped:performance mode off");
      return false;
    }
    return true;
  }

  String? _normalizedExclusiveFormat(MyAudioMetadata song) {
    final format = song.format?.toLowerCase().trim();
    if (format != null && format.isNotEmpty) {
      if (format.contains('flac')) return 'flac';
      // wavpack 须在 wav 之前判定，否则被 contains('wav') 误归为 wav
      if (format.contains('wavpack') || format == 'wv') return 'wv';
      if (format.contains('wav') || format.contains('wave')) return 'wav';
      if (format.contains('dsf')) return 'dsf';
      if (format.contains('dff')) return 'dff';
      return format;
    }

    final path = (song.path ?? song.cachePath ?? '').toLowerCase();
    if (path.endsWith('.flac')) return 'flac';
    if (path.endsWith('.wv')) return 'wv';
    if (path.endsWith('.wav') || path.endsWith('.wave')) return 'wav';
    if (path.endsWith('.dsf')) return 'dsf';
    if (path.endsWith('.dff')) return 'dff';
    return null;
  }

  /// 流式独占的完整文件字节数估算：时长 × 码率，再放大保证 ≥ 真实大小，
  /// 让引擎侧 MediaExtractor 能对增长中的 .part 正确 seek（真实边界由 readAt
  /// 按当前 .part 长度兜底等待）。时长未知时返回 null（引擎回退旧行为）。
  int? _estimateStreamTotalBytes(MyAudioMetadata song) {
    final durationSec = song.duration?.inSeconds ?? 0;
    if (durationSec <= 0) {
      return null;
    }
    final bytesPerSecond =
        ((song.bitrate ?? 0) > 0 ? song.bitrate! : 2000) * 1000 ~/ 8;
    return (durationSec * bytesPerSecond * 1.2).toInt();
  }

  Future<String?> _exclusivePlayablePath(
    MyAudioMetadata song, {
    int? generation,
  }) async {
    if (sourceType == .local && song.path != null) {
      return await covertToRedirectPathIfNeed(song.path!) ?? song.path;
    }

    if (song.cacheExist && song.cachePath != null) {
      return song.cachePath;
    }

    // 云端歌曲未缓存：后台下载缓存，短暂等到够起播的水位就用 .part
    // 文件流式独占；等不到则回退共享流式立即出声，不阻塞整首下载
    unawaited(
      library.tryAddCache(song).catchError((Object error) {
        logger.output("usb exclusive cache failed:$error");
      }),
    );

    // 能边下边播（流式独占）的格式：无损/DSD + 系统可流式解码的常见有损容器。
    // wv/ape 等系统无解码器的不在此列，未缓存时先走共享出声，缓存完成后再走独占。
    // 与原生 UsbExclusiveAudioEngine.streamableLossyExts 保持一致。
    const streamableExts = {
      'flac',
      'wav',
      'wave',
      'dsf',
      'dff',
      'mp3',
      'm4a',
      'm4b',
      'mp4',
      'aac',
      'ogg',
      'oga',
      'opus',
    };
    final ext = _normalizedExclusiveFormat(song)?.toLowerCase();
    if (!streamableExts.contains(ext)) {
      // 独占无法流式的格式，没必要等水位
      return null;
    }

    final part = File('${song.cachePath!}.part');
    // 起播水位：约 10 秒的数据量（码率未知按 2 Mbps 估算）
    final bytesPerSecond =
        ((song.bitrate ?? 0) > 0 ? song.bitrate! : 2000) * 1000 ~/ 8;
    final startBytes = bytesPerSecond * 10;
    // 等水位设总超时：下载失败或速度跟不上时回退共享流式立即出声，
    // 不能让用户点了切歌却一直无声等下去；后台缓存下载继续，完成后可走独占
    final waitDeadline = DateTime.now().add(const Duration(seconds: 15));
    var lastSize = -1;
    while (true) {
      if (generation != null && generation != _loadGeneration) {
        return null;
      }
      if (DateTime.now().isAfter(waitDeadline)) {
        logger.output(
          "usb exclusive streaming watermark timeout, fallback to shared output",
        );
        debugPrint(
          "usb exclusive streaming watermark timeout, fallback to shared output",
        );
        return null;
      }
      if (song.cacheExist && song.cachePath != null) {
        return song.cachePath; // 等待期间下载已完成
      }
      // 下载器可能正把临时文件改名，一次读取文件状态，避免两次查询之间文件消失。
      final size = math.max(0, part.statSync().size);
      // 水位够且下载速度跟得上播放（一轮 200ms 内至少推进等量数据）才起播；
      // 必须有一次真实的增量测量，避免把上次中断的 .part 残留当成有效水位
      if (lastSize >= 0 &&
          size >= startBytes &&
          size - lastSize >= bytesPerSecond ~/ 5) {
        logger.output(
          "usb exclusive streaming start:part=$size bytes, watermark=$startBytes",
        );
        debugPrint(
          "usb exclusive streaming start:part=$size bytes, watermark=$startBytes",
        );
        return part.path;
      }
      lastSize = size;
      await Future.delayed(Duration(milliseconds: 200));
    }
  }

  int? _preferredExclusiveBitDepth() {
    return preferredUsbExclusiveBitDepth();
  }

  int? _preferredExclusiveSampleRate(MyAudioMetadata song) {
    // 真独占按源采样率打包并直驱 DAC，输出时钟必须等于源采样率，否则会变调 + 持续欠载。
    // 因此忽略“固定采样率”偏好（那是给系统共享链路用的），只有源采样率本身可用时才允许独占。
    final source = song.samplerate;
    if (source == null || source <= 0) {
      return null;
    }
    return UsbAudioPreferences.sampleRates.contains(source) ? source : null;
  }

  Future<void> _applyUsbOutputForSong(MyAudioMetadata song) async {
    // 不再用独占开关门控：独占关闭时也请求系统 Preferred Mixer 无损输出（单纯用 DAC 无损）。
    // 设备不支持无损时原生侧自然 no-op（preferredApplied=false，胶囊点显白）。
    if (!Platform.isAndroid) {
      return;
    }

    try {
      final status = await usbAudioService.refreshStatus();
      final sampleRate = _preferredSystemUsbSampleRate(status, song);
      logger.output(
        "usb output apply song samplerate=${song.samplerate}, request=$sampleRate",
      );
      debugPrint(
        "usb output apply song samplerate=${song.samplerate}, request=$sampleRate",
      );
      await usbAudioService.applyPreferredOutput(
        deviceId: status.bestAvailableDeviceId,
        sampleRate: sampleRate,
        encoding: usbAudioPreferences.preferredEncoding(),
      );
    } catch (error) {
      logger.output("usb output apply failed:$error");
      debugPrint("usb output apply failed:$error");
    }
  }

  int? _dsdPcmTargetRate(MyAudioMetadata song) {
    return switch (song.dsdMultiple) {
      64 => usbAudioPreferences.dsd64PcmRateNotifier.value,
      128 => usbAudioPreferences.dsd128PcmRateNotifier.value,
      256 => usbAudioPreferences.dsd256PcmRateNotifier.value,
      512 => usbAudioPreferences.dsd512PcmRateNotifier.value,
      _ => null,
    };
  }

  int? _matchedSafeSampleRate(int? sourceSampleRate) {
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

  int? _preferredSystemUsbSampleRate(
    UsbAudioStatus status,
    MyAudioMetadata song,
  ) {
    // DSD 转 PCM 走共享输出时，按 DSD 倍率对应的偏好请求目标输出率
    //（这是"目标输出率请求"，精确转换由解码器/系统混音器完成）
    final dsdPcmRate = _dsdPcmTargetRate(song);
    if (dsdPcmRate != null && _statusSupportsSampleRate(status, dsdPcmRate)) {
      return dsdPcmRate;
    }

    final matchedSourceRate = _matchedSafeSampleRate(song.samplerate);
    if (matchedSourceRate != null &&
        _statusSupportsSampleRate(status, matchedSourceRate)) {
      return matchedSourceRate;
    }
    return _bestSystemUsbSampleRate(status);
  }

  bool _statusSupportsSampleRate(UsbAudioStatus status, int sampleRate) {
    final deviceId = status.bestAvailableDeviceId;
    for (final device in status.devices) {
      if (device.id != deviceId) {
        continue;
      }
      final rates = device.supportedMixerSampleRates.isNotEmpty
          ? device.supportedMixerSampleRates
          : device.sampleRates;
      return rates.contains(sampleRate);
    }
    return false;
  }

  int? _bestSystemUsbSampleRate(UsbAudioStatus status) {
    final deviceId = status.bestAvailableDeviceId;
    for (final device in status.devices) {
      if (device.id != deviceId) {
        continue;
      }
      final rates = device.supportedMixerSampleRates.isNotEmpty
          ? device.supportedMixerSampleRates
          : device.sampleRates;
      final validRates =
          rates.where(UsbAudioPreferences.sampleRates.contains).toList()
            ..sort();
      return validRates.isEmpty
          ? status.bestAvailableSampleRate
          : validRates.last;
    }
    return status.bestAvailableSampleRate;
  }

  void updateServiceMediaItem(MyAudioMetadata currentSong, {String? lyric}) {
    Uri? artUri;

    if (currentSong.picture.isExist) {
      artUri = File(currentSong.picture.path).uri;
    }

    mediaItem.add(
      MediaItem(
        id: currentSong.id,
        title: lyric ?? getTitle(currentSong),
        artist: getArtist(currentSong),
        album: getAlbum(currentSong),
        artUri: artUri, // file:// URI
        duration: currentSong.duration,
      ),
    );
  }

  @override
  Future<void> play() async {
    if (playQueue.isEmpty) return;
    if (loadingSong) {
      await updateIsPlaying(true);
      return;
    }
    if (_usbExclusiveActive) {
      debugPrint(
        "usb exclusive resume requested: playing=${isPlayingNotifier.value}, position=${_usbExclusivePosition.inMilliseconds}",
      );
      final state = await usbAudioService.resumeExclusivePlayback();
      debugPrint(
        "usb exclusive resume result: active=${state.active}, playing=${state.playing}, position=${state.position.inMilliseconds}, message=${state.message}",
      );
      updateIsPlaying(state.playing);
      _scheduleOutputGainRamp();
      unawaited(_superLyric.publishAt(state.position));
      updatePlaybackState(postion: state.position);
      if (state.playing) {
        _startPositionTimer();
      }
      return;
    }

    final generation = _loadGeneration;
    final currentSong = playQueue[currentIndex];
    await updateIsPlaying(true);
    if (generation != _loadGeneration) return;
    final openedExclusive = await _tryOpenUsbExclusive(
      currentSong,
      generation: generation,
    );
    if (generation != _loadGeneration) return;
    if (openedExclusive) {
      await _stopPlayerForUsbExclusive();
      unawaited(_superLyric.publishAt(_usbExclusivePosition));
      updatePlaybackState(postion: _usbExclusivePosition);
      _startPositionTimer();
      return;
    }

    await _applyUsbOutputForSong(currentSong);
    if (generation != _loadGeneration) return;
    _player.play();
    _scheduleOutputGainRamp();

    unawaited(_superLyric.publishAt(_player.state.position));
    updatePlaybackState();

    _startPositionTimer();
  }

  @override
  Future<void> pause() async {
    _cancelVolumeRamp();
    _cancelOutputGainRamp();
    debugPrint(
      "audio handler pause requested: usbExclusiveActive=$_usbExclusiveActive, playing=${isPlayingNotifier.value}",
    );
    if (_usbExclusiveActive) {
      final state = await usbAudioService.pauseExclusivePlayback();
      unawaited(_superLyric.sendStop());
      _superLyric.reset();
      updateIsPlaying(state.playing);
      updatePlaybackState(postion: state.position);
      _positionTimer?.cancel();
      _positionTimer = null;
      return;
    }

    _player.pause();
    unawaited(_superLyric.sendStop());
    _superLyric.reset();
    await updateIsPlaying(false);
    updatePlaybackState();
    _positionTimer?.cancel();
    _positionTimer = null;
    _positionState.writeAsString(getPosition().inMilliseconds.toString());
  }

  @override
  Future<void> stop() async {
    ++_loadGeneration;
    loadingSong = false;
    await _endLoadGrace();
    await _endStallGrace();
    _cancelVolumeRamp();
    _cancelOutputGainRamp();
    if (_usbExclusiveActive) {
      await _stopExclusiveIntentionally();
      _usbExclusiveActive = false;
      _usbExclusivePosition = Duration.zero;
    }

    _player.stop();
    unawaited(_superLyric.sendStop());
    _superLyric.reset();
    await updateIsPlaying(false);
    updatePlaybackState(stop: true);
    _positionTimer?.cancel();
    _positionTimer = null;
    _positionState.writeAsString(Duration.zero.inMilliseconds.toString());
  }

  @override
  Future<void> seek(Duration position) async {
    updatePlaybackState(postion: position);
    if (_usbExclusiveActive) {
      final state = await usbAudioService.seekExclusivePlayback(position);
      if (isPlayingNotifier.value) {
        unawaited(_superLyric.publishAt(state.position));
      }
      lyricsTimingNotifier.value++;
      updatePlaybackState(postion: state.position);
      return;
    }

    await _player.seek(position);
    // ensure position is updated
    await Future.delayed(Duration(milliseconds: 50));
    if (isPlayingNotifier.value) {
      unawaited(_superLyric.publishAt(position));
    }
    lyricsTimingNotifier.value++;
    _positionState.writeAsString(getPosition().inMilliseconds.toString());
  }

  @override
  Future<void> skipToNext() async {
    if (playQueue.isEmpty) return;

    currentIndex = (currentIndex + 1) % playQueue.length;
    await load();
  }

  @override
  Future<void> skipToPrevious() async {
    if (playQueue.isEmpty) return;

    currentIndex = (currentIndex + playQueue.length - 1) % playQueue.length;
    await load();
  }

  void togglePlay() {
    if (playQueue.isEmpty) return;

    if (isPlayingNotifier.value) {
      pause();
    } else {
      play();
    }
  }

  Stream<Duration> getPositionStream() {
    return _positionController.stream;
  }

  Stream<Duration> getDurationStream() {
    return _durationController.stream.distinct();
  }

  Duration getPosition() {
    return _usbExclusiveActive ? _usbExclusivePosition : _player.state.position;
  }

  Duration getCurrentDuration() {
    return _usbExclusiveActive
        ? usbExclusivePlaybackStateNotifier.value.duration ??
              getDuration(currentSongNotifier.value)
        : _player.state.duration;
  }

  void setVolume(double volume) {
    if (!_usbExclusiveActive) {
      _restoreSharedVolume();
      unawaited(_applySharedReplayGain(1));
      _publishAndroidPlaybackInfo();
      return;
    }
    _volumeRampTarget = outputUserVolume(active: true, requested: volume);
    if (_volumeRampTarget <= _appliedUserVolume) {
      _volumeRampTimer?.cancel();
      _volumeRampTimer = null;
      _applyUserVolume(_volumeRampTarget);
      return;
    }

    if (!usbAudioService.volumeWritePending) {
      _applyUserVolume(nextSafeUsbVolume(_appliedUserVolume, _volumeRampTarget));
    }
    if (_appliedUserVolume + 0.000001 >= _volumeRampTarget) {
      return;
    }
    _volumeRampTimer ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (usbAudioService.volumeWritePending) return;
      _applyUserVolume(
        nextSafeUsbVolume(_appliedUserVolume, _volumeRampTarget),
      );
      if (_appliedUserVolume + 0.000001 >= _volumeRampTarget) {
        _cancelVolumeRamp();
        savePlayState();
      }
    });
  }

  Future<void>? _applyUserVolume(double volume) {
    final previous = _appliedUserVolume;
    final next = outputUserVolume(
      active: _usbExclusiveActive,
      requested: volume,
    );
    _appliedUserVolume = next;
    if (_usbExclusiveActive) {
      _rememberUsbExclusiveVolume(next);
    } else {
      _sharedUserVolume = next;
    }
    if ((volumeNotifier.value - next).abs() > 0.000001) {
      volumeNotifier.value = next;
    }
    final perceptualGain = _perceptualVolumeGain(next);
    _player.setVolume(perceptualGain * 100);
    Future<void>? write;
    if (_usbExclusiveActive) {
      write = _applyUsbExclusiveVolume(
        usbExclusiveDigitalVolumeGain(next),
        previousVolume: previous,
      );
    } else {
      unawaited(_applySharedReplayGain(perceptualGain));
    }
    _publishAndroidPlaybackInfo();
    return write;
  }

  void setUsbExclusiveVolume(double volume) {
    final next = volume.clamp(0.0, 1.0).toDouble();
    if (_usbExclusiveActive) {
      setVolume(next);
      return;
    }
    _handleUsbAudioStatus();
    _rememberUsbExclusiveVolume(next);
    savePlayState();
  }

  void _cancelVolumeRamp() {
    _volumeRampTimer?.cancel();
    _volumeRampTimer = null;
    _volumeRampTarget = _appliedUserVolume;
  }

  void _publishAndroidPlaybackInfo() {
    final next = androidPlaybackInfoFor(
      usbExclusivePlaybackStateNotifier.value,
      usbExclusiveVolumeNotifier.value,
    );
    if (androidPlaybackInfo.hasValue && androidPlaybackInfo.value == next) {
      return;
    }
    androidPlaybackInfo.add(next);
  }

  Future<void> _setUserVolumeImmediately(double volume) {
    _cancelVolumeRamp();
    _volumeRampTarget = volume.clamp(0.0, 1.0).toDouble();
    final write = _applyUserVolume(_volumeRampTarget);
    savePlayState();
    return write ?? Future.value();
  }

  // 与共享输出一致的感知音量曲线，返回 0..1 的线性幅度。
  double _perceptualVolumeGain(double volume) {
    return math.log(volume * 9 + 1) / math.log(10);
  }

  double _effectiveReplayGainDb(double userLinearGain) {
    return replayGainWithinOutputHeadroom(
      _currentReplayGain.gainDb,
      userLinearGain,
    );
  }

  Future<void> _applySharedReplayGain(
    double userLinearGain, {
    double maxIncreaseDb = _safeUsbVolumeIncreaseDb,
    bool establishBaseline = false,
  }) async {
    final generation = ++_replayGainApplyGeneration;
    final pending = _pendingReplayGainState(
      ReplayGainOutputPath.sharedDigital,
      generation,
    );
    replayGainPlaybackStateNotifier.value = pending;
    final transition = safeOutputGainTransition(
      appliedGain: _appliedOutputGain,
      userGain: userLinearGain,
      adjustmentDb: _effectiveReplayGainDb(userLinearGain),
      maxIncreaseDb: maxIncreaseDb,
      establishBaseline: establishBaseline,
    );
    _appliedOutputGain = transition.appliedGain;
    try {
      await (_player.platform as NativePlayer).setProperty(
        'volume-gain',
        transition.adjustmentDb.toStringAsFixed(3),
      );
      if (generation != _replayGainApplyGeneration || _usbExclusiveActive) {
        return;
      }
      replayGainPlaybackStateNotifier.value =
          pending.phase == ReplayGainApplyPhase.pending
          ? pending.applied(actualDb: transition.adjustmentDb)
          : pending;
      if (transition.needsRamp) {
        _scheduleOutputGainRamp(maxIncreaseDb);
      } else {
        _cancelOutputGainRamp();
      }
    } on Object catch (error) {
      if (generation == _replayGainApplyGeneration) {
        replayGainPlaybackStateNotifier.value =
            pending.phase == ReplayGainApplyPhase.pending
            ? pending.failed()
            : pending;
      }
      logger.output("replay gain apply failed:$error");
    }
  }

  void _publishExclusiveReplayGainState(UsbExclusivePlaybackState state) {
    if (!state.active) return;
    final generation = ++_replayGainApplyGeneration;
    final path = state.hardwareVolumeActive
        ? ReplayGainOutputPath.usbHardware
        : state.digitalVolumeActive
        ? ReplayGainOutputPath.usbDigital
        : ReplayGainOutputPath.none;
    final pending = _pendingReplayGainState(path, generation);
    if (pending.phase != ReplayGainApplyPhase.pending) {
      replayGainPlaybackStateNotifier.value = pending;
      return;
    }
    if (path == ReplayGainOutputPath.none) {
      replayGainPlaybackStateNotifier.value = pending.failed();
      return;
    }
    replayGainPlaybackStateNotifier.value = pending.applied(
      actualDb: state.replayGainMilliDb / 1000,
    );
  }

  // 把当前音量与控制模式下发给 USB 独占引擎，由原生层选择硬件音量或安全回退。
  Future<void> _applyUsbExclusiveVolume(
    double digitalGain, {
    double maxIncreaseDb = _safeUsbVolumeIncreaseDb,
    double? previousVolume,
  }) async {
    if (!_usbExclusiveActive) {
      return;
    }
    final isDsd = currentSongNotifier.value?.isDsd == true;
    final dsdCompensationDb = isDsd
        ? usbAudioPreferences.dsdGainCompensationNotifier.value
        : 0;
    final transition = safeOutputGainTransition(
      appliedGain: _appliedOutputGain,
      userGain: digitalGain,
      adjustmentDb: _effectiveReplayGainDb(digitalGain) + dsdCompensationDb,
      maxIncreaseDb: maxIncreaseDb,
    );
    // 降低请求可能已在设备生效，即使回执丢失也不能从旧高值继续升。
    if (transition.appliedGain < (_appliedOutputGain ?? 0)) {
      _appliedOutputGain = transition.appliedGain;
    }
    final applied = await usbAudioService.setExclusiveVolume(
      gain: digitalGain,
      replayGainDb: transition.adjustmentDb - dsdCompensationDb,
      mode: usbAudioPreferences.volumeControlModeNotifier.value.name,
      dsdGainCompensationDb: dsdCompensationDb,
      smoothHandoff: usbAudioPreferences.volumeSmoothHandoffNotifier.value,
    );
    if (applied == null || !_usbExclusiveActive) return;
    if (!applied) {
      if (previousVolume != null && previousVolume < _appliedUserVolume) {
        _appliedUserVolume = previousVolume;
        _rememberUsbExclusiveVolume(previousVolume);
        volumeNotifier.value = previousVolume;
        _publishAndroidPlaybackInfo();
      }
      _cancelVolumeRamp();
      _cancelOutputGainRamp();
      return;
    }
    _appliedOutputGain = transition.appliedGain;
    _publishExclusiveReplayGainState(usbExclusivePlaybackStateNotifier.value);
    if (transition.needsRamp) {
      _scheduleOutputGainRamp(maxIncreaseDb);
    } else {
      _cancelOutputGainRamp();
    }
  }

  void _scheduleOutputGainRamp([
    double maxIncreaseDb = _safeUsbVolumeIncreaseDb,
  ]) {
    _outputGainRampStepDb = maxIncreaseDb;
    _outputGainRampTimer ??= Timer.periodic(const Duration(milliseconds: 100), (
      _,
    ) {
      if (_usbExclusiveActive) {
        if (usbAudioService.volumeWritePending) return;
        _applyUsbExclusiveVolume(
          usbExclusiveDigitalVolumeGain(volumeNotifier.value),
          maxIncreaseDb: _outputGainRampStepDb,
        );
      } else {
        unawaited(
          _applySharedReplayGain(
            outputUserVolume(active: false, requested: volumeNotifier.value),
            maxIncreaseDb: _outputGainRampStepDb,
          ),
        );
      }
    });
  }

  void _cancelOutputGainRamp() {
    _outputGainRampTimer?.cancel();
    _outputGainRampTimer = null;
    _outputGainRampStepDb = _safeUsbVolumeIncreaseDb;
  }

  int _lastVolumeKeyValue = 0;
  final _phoneVolumeKeyClock = Stopwatch();

  @override
  Future<void> androidAdjustRemoteVolume(
    AndroidVolumeDirection direction,
  ) async {
    if (!canAdjustUsbVolume(usbExclusivePlaybackStateNotifier.value)) return;
    await _applyPhoneVolumeKey(direction, showOverlay: false);
  }

  void _handleUsbExclusiveVolumeKey() {
    final value = usbExclusiveVolumeKeyNotifier.value;
    final delta = value - _lastVolumeKeyValue;
    _lastVolumeKeyValue = value;
    final direction = usbExclusiveVolumeKeyDirection(
      delta: delta,
      active: _usbExclusiveActive,
    );
    if (direction == null) return;
    unawaited(_applyPhoneVolumeKey(direction));
  }

  Future<void> _applyPhoneVolumeKey(
    AndroidVolumeDirection direction, {
    bool showOverlay = true,
  }) async {
    final state = usbExclusivePlaybackStateNotifier.value;
    if (!_usbExclusiveActive || !state.active || _intentionalExclusiveStop) {
      return;
    }
    if (direction == AndroidVolumeDirection.same) return;
    // 连发的加音量事件只取当前一步，不排队补涨。减音量随时响应。
    if (direction == AndroidVolumeDirection.raise &&
        (loadingSong ||
            usbAudioService.volumeWritePending ||
            state.hardwareVolumeSyncPending ||
            state.hardwareVolumeFrozen ||
            (_phoneVolumeKeyClock.isRunning &&
                _phoneVolumeKeyClock.elapsedMilliseconds < 200))) {
      return;
    }
    _phoneVolumeKeyClock
      ..reset()
      ..start();
    try {
      await _setUserVolumeImmediately(
        adjustedRemoteVolume(usbExclusiveVolumeNotifier.value, direction),
      );
      if (showOverlay) usbVolumeOverlayNotifier.value += 1;
    } on Object catch (error) {
      logger.output("usb volume key apply failed:$error");
    }
  }

  void _handleUsbHardwareVolume() {
    final event = usbHardwareVolumeNotifier.value;
    final state = usbExclusivePlaybackStateNotifier.value;
    if (!_usbExclusiveActive ||
        !state.active ||
        event == null ||
        event.playbackId != state.playbackId ||
        event.protocol != state.hardwareVolumeProtocol) {
      return;
    }
    _syncUsbHardwareVolume(
      gainQ16: event.gainQ16,
      replayGainDb: event.replayGainMilliDb / 1000,
      isDsd: event.isDsd,
      dsdGainCompensationDb: event.dsdGainCompensationDb,
      showOverlay: true,
    );
  }

  void _syncUsbHardwareVolume({
    required int gainQ16,
    required double replayGainDb,
    required bool isDsd,
    int dsdGainCompensationDb = 0,
    required bool showOverlay,
  }) {
    final volume = usbUserVolumeFromHardwareGain(
      gainQ16,
      replayGainDb,
      isDsd ? dsdGainCompensationDb : 0,
    );
    _appliedOutputGain = (gainQ16 / 65536).clamp(0.0, 1.0).toDouble();
    _cancelVolumeRamp();
    _cancelOutputGainRamp();
    _handleUsbAudioStatus();
    _appliedUserVolume = volume;
    _volumeRampTarget = volume;
    _rememberUsbExclusiveVolume(volume);
    if ((volumeNotifier.value - volume).abs() > 0.000001) {
      volumeNotifier.value = volume;
    }
    _player.setVolume(_perceptualVolumeGain(volume) * 100);
    savePlayState();
    _publishAndroidPlaybackInfo();
    if (showOverlay) {
      usbVolumeOverlayNotifier.value += 1;
    }
  }

  Future<void> applyEqualizer() async {
    bool isAllZero = gains.every((g) => g.abs() < 0.01);
    String af = '';

    if (!isAllZero) {
      double g1 = gains[0]; // 31Hz
      double g2 = gains[1]; // 62Hz
      double g3 = gains[2]; // 125Hz
      double g4 = gains[3]; // 250Hz
      double g5 = gains[4]; // 500Hz
      double g6 = gains[5]; // 1kHz
      double g7 = gains[6]; // 2kHz
      double g8 = gains[7]; // 4kHz
      double g9 = gains[8]; // 8kHz
      double g10 = gains[9]; // 16kHz

      double b1 = g1; // 65Hz
      double b2 = 0.0;
      double b3 = g2; // 131Hz
      double b4 = g3; // 185Hz
      double b5 = 0.0; // 263Hz
      double b6 = g4; // 371Hz
      double b7 = g5; // 525Hz
      double b8 = 0.0; // 742Hz
      double b9 = g6; // 1050Hz
      double b10 = g7; // 1480Hz
      double b11 = 0.0; // 2090Hz
      double b12 = g8; // 2960Hz
      double b13 = 0.0;
      double b14 = g9; // 5920Hz
      double b15 = 0.0; // 8370Hz
      double b16 = g10; // 11800Hz
      double b17 = g10; // 16700Hz
      double b18 = g10; // 20000Hz

      List<double> bValues = [
        b1,
        b2,
        b3,
        b4,
        b5,
        b6,
        b7,
        b8,
        b9,
        b10,
        b11,
        b12,
        b13,
        b14,
        b15,
        b16,
        b17,
        b18,
      ];

      final List<String> activeParams = [];
      for (int i = 0; i < bValues.length; i++) {
        double multiplier = math.pow(10, bValues[i] / 20).toDouble();

        activeParams.add('${i + 1}b=${multiplier.toStringAsFixed(3)}');
      }
      af = 'superequalizer=${activeParams.join(":")}';
    }

    await (_player.platform as NativePlayer).setProperty('af', af);
    saveEqualizerState();
  }
}
