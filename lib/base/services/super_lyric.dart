import 'dart:io';

import 'package:flutter/services.dart';
import 'package:sylvakru/base/services/lyric.dart';

/// 状态栏“超级歌词”桥接：按播放位置把当前歌词行推送给外部歌词插件。
/// 合并了原先的行定位与通道发送两层，去掉多余的中间封装。
class SuperLyric {
  static const _channel = MethodChannel('com.afalphy.sylvakru/super_lyric');
  static final bool _isAndroid = Platform.isAndroid;

  List<LyricLine> _lines = const [];
  int? _lastPublishedIndex;
  final _retryDelay = Stopwatch();
  bool _hasSentStop = false;

  void updateLines(List<LyricLine> lines) {
    _lines = lines;
    reset();
  }

  void reset() {
    _lastPublishedIndex = null;
    _retryDelay.stop();
  }

  Future<void> publishAt(Duration position) async {
    if (!_isAndroid ||
        position < Duration.zero ||
        (_retryDelay.isRunning && _retryDelay.elapsedMilliseconds < 1000)) {
      return;
    }
    final previous = _lastPublishedIndex;
    if (previous != null &&
        previous >= 0 &&
        position >= _lines[previous].start &&
        (previous + 1 == _lines.length || position < _lines[previous + 1].start)) {
      return;
    }
    final index = _currentIndexAt(position);
    if (index == _lastPublishedIndex) {
      return;
    }
    _lastPublishedIndex = index;
    if (index >= 0 && index < _lines.length) {
      await _sendLine(_lines[index]);
    } else {
      await sendStop();
    }
  }

  Future<void> sendStop() async {
    if (_hasSentStop) {
      return;
    }
    _lastPublishedIndex = null;
    _hasSentStop = true;
    if (_isAndroid) {
      await _invoke('sendStop', null);
    }
  }

  Future<void> _sendLine(LyricLine line) async {
    final text = line.text.trim();
    if (_shouldStop(text)) {
      await sendStop();
      return;
    }

    _hasSentStop = false;
    await _invoke('sendLyric', _lineToArguments(line, text));
  }

  Future<void> _invoke(String method, Object? arguments) async {
    try {
      if (await _channel.invokeMethod<bool>(method, arguments) == true) {
        _retryDelay.stop();
        return;
      }
    } on PlatformException {
      // 通道暂时不可用，留给下一次播放位置更新重试。
    } on MissingPluginException {
      // 原生通道尚未就绪，不能把当前行记为已发送。
    }
    // 服务不可用时，避免每个进度回调都发起跨进程调用。
    _lastPublishedIndex = null;
    _hasSentStop = false;
    _retryDelay
      ..reset()
      ..start();
  }

  int _currentIndexAt(Duration position) {
    var current = -1;
    for (var i = 0; i < _lines.length; i++) {
      if (position < _lines[i].start) {
        break;
      }
      if (current == -1 || _lines[i].start > _lines[current].start) {
        current = i;
      }
    }
    return current;
  }

  bool _shouldStop(String lyric) {
    return lyric.isEmpty ||
        lyric == 'There are no lyrics' ||
        lyric == 'Lyrics parsing failed';
  }

  Map<String, Object?> _lineToArguments(LyricLine line, String text) {
    return {
      'lyric': text,
      'startTime': line.start.inMilliseconds,
      'endTime': line.tokens.isEmpty
          ? null
          : line.tokens.last.end?.inMilliseconds,
      'tokens': line.tokens
          .where((token) => token.text.isNotEmpty && token.end != null)
          .map(
            (token) => {
              'text': token.text,
              'startTime': token.start.inMilliseconds,
              'endTime': token.end!.inMilliseconds,
            },
          )
          .toList(growable: false),
    };
  }
}
