import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:sylvakru/base/audio_handler.dart';
import 'package:sylvakru/base/services/color_manager.dart';
import 'package:sylvakru/base/app.dart';
import 'package:sylvakru/base/asset_images.dart';
import 'package:sylvakru/base/services/interaction.dart';
import 'package:sylvakru/base/widgets/audio_output_panel.dart';
import 'package:sylvakru/base/widgets/blurred_cover_art_widget.dart';
import 'package:sylvakru/base/widgets/buttons.dart';
import 'package:sylvakru/base/widgets/cover_art_widget.dart';
import 'package:sylvakru/base/data/setting.dart';
import 'package:sylvakru/landscape_view/speaker.dart';
import 'package:sylvakru/landscape_view/title_bar.dart';
import 'package:sylvakru/landscape_view/volume_bar.dart';
import 'package:sylvakru/base/widgets/lyric_list_view.dart';
import 'package:sylvakru/base/widgets/seekbar.dart';
import 'package:sylvakru/base/my_audio_metadata.dart';
import 'package:sylvakru/base/utils/metadata_utils.dart';
import 'package:sylvakru/base/widgets/scrolling_title.dart';
import 'package:sylvakru/l10n/generated/app_localizations.dart';

class LandscapeLyricsPage extends StatefulWidget {
  const LandscapeLyricsPage({super.key});

  @override
  State<StatefulWidget> createState() => _LandscapeLyricsPageState();
}

class _LandscapeLyricsPageState extends State<LandscapeLyricsPage> {
  Timer? immersiveModeTimer;
  final ValueNotifier<bool> immersiveModeNotifier = ValueNotifier(false);

  @override
  void dispose() {
    immersiveModeTimer?.cancel();
    immersiveModeNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    immersiveModeTimer?.cancel();
    immersiveModeTimer = Timer(const Duration(milliseconds: 5000), () {
      immersiveModeNotifier.value = true;
    });
    final layout = LayoutBuilder(
      builder: (context, constraints) =>
          content(constraints.maxWidth, constraints.maxHeight),
    );
    return ValueListenableBuilder(
      valueListenable: immersiveModeNotifier,
      builder: (context, value, child) {
        return MouseRegion(
          cursor: value ? SystemMouseCursors.none : MouseCursor.defer,
          onHover: (event) {
            immersiveModeNotifier.value = false;
            immersiveModeTimer?.cancel();
            immersiveModeTimer = Timer(const Duration(milliseconds: 5000), () {
              immersiveModeNotifier.value = true;
            });
          },
          child: child,
        );
      },
      child: immersiveWideLayoutNotifier.value
          ? layout
          : SafeArea(child: layout),
    );
  }

  Widget content(double pageWidth, double pageHight) {
    return ListenableBuilder(
      // 切歌后异步取色完成时，也要刷新背景与封面底色。
      listenable: Listenable.merge([currentSongNotifier, updateLyricsNotifier]),
      builder: (context, child) {
        final currentSong = currentSongNotifier.value;
        final lyrics = currentSong?.parsedLyrics;
        final phone = isMobile && pageHight < 600;
        final coverOnly =
            phone &&
            (lyrics == null ||
                lyrics.lines.isEmpty ||
                (lyrics.lines.length == 1 &&
                    lyrics.lines.first.text ==
                        AppLocalizations.of(context).noLyrics));
        final coverArtSize = phone
            ? min(pageWidth * 0.4, pageHight * (coverOnly ? 0.76 : 0.65))
            : min(
                pageWidth * (isMobile ? 0.32 : 0.28),
                pageHight * (isMobile ? 0.6 : 0.55),
              );

        // 矮屏的封面很窄，为胶囊和控制区保留独立宽度。
        final panelWidth = max(coverArtSize, min(272.0, pageWidth * 0.4));
        final outputChip = ValueListenableBuilder(
          valueListenable: lyricsPageForegroundColor.valueNotifier,
          builder: (context, value, child) =>
              AudioOutputChip(song: currentSong, color: value),
        );

        return Material(
          color: Colors.transparent,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (lyricsPageThemeNotifier.value == .vivid) ...[
                BlurredCoverArtWidget(
                  picture: currentSong?.picture,
                  color: colorManager.getSpecificLyricsPageCoverArtBaseColor(),
                  sigmaX: pageWidth * 0.03,
                  sigmaY: pageHight * 0.03,
                ),
                RepaintBoundary(
                  child: AnimatedContainer(
                    duration: Duration(milliseconds: 300),
                    curve: Curves.easeInOutCubic,
                    color: currentCoverArtColor.withAlpha(180),
                  ),
                ),
              ],

              ValueListenableBuilder(
                valueListenable: lyricsPageBackgroundColor.valueNotifier,
                builder: (context, value, child) {
                  return Container(color: value, child: child);
                },
                child: Row(
                  children: [
                    if (phone) SizedBox(width: pageWidth * 0.05) else Spacer(),
                    SizedBox(
                      width: phone ? pageWidth * 0.4 : panelWidth,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (pageHight >= 600) const SizedBox(height: 75),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Hero(
                                tag: 'cover',
                                flightShuttleBuilder:
                                    (
                                      flightContext,
                                      animation,
                                      flightDirection,
                                      fromHeroContext,
                                      toHeroContext,
                                    ) => FittedBox(child: toHeroContext.widget),
                                child: GestureDetector(
                                  onVerticalDragEnd: (details) {
                                    if (isMobile &&
                                        (details.primaryVelocity ?? 0) > 500) {
                                      Navigator.pop(context);
                                    }
                                  },
                                  child: CoverArtWidget(
                                    size: coverArtSize,
                                    borderRadius: coverArtSize * 0.05,
                                    picture: currentSong?.picture,
                                    elevation: 15,
                                    color: colorManager
                                        .getSpecificLyricsPageCoverArtBaseColor(),
                                    useResize: false,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (!coverOnly)
                            Padding(
                              padding: const EdgeInsets.only(top: 14),
                              child: outputChip,
                            ),
                          if (pageHight >= 600) ...[
                            information(panelWidth, pageHight, currentSong),
                            playControls(panelWidth, pageHight, currentSong),
                          ],
                        ],
                      ),
                    ),
                    SizedBox(width: pageWidth * 0.05),
                    SizedBox(
                      width: pageWidth * 0.45,
                      child: Column(
                        children: [
                          if (!isMobile) SizedBox(height: 75),

                          if (coverOnly)
                            Expanded(
                              child: SingleChildScrollView(
                                child: Column(
                                  children: [
                                    SizedBox(height: pageHight * 0.15),
                                    information(
                                      pageWidth * 0.45,
                                      pageHight,
                                      currentSong,
                                    ),
                                    const SizedBox(height: 16),
                                    outputChip,
                                  ],
                                ),
                              ),
                            )
                          else ...[
                            if (pageHight < 600) ...[
                              SizedBox(height: 15),

                              information(
                                pageWidth * 0.4,
                                pageHight,
                                currentSong,
                              ),
                            ],

                            Expanded(
                              child: ScrollConfiguration(
                                behavior: ScrollConfiguration.of(
                                  context,
                                ).copyWith(scrollbars: false),
                                child: lyrics == null
                                    ? SizedBox()
                                    : LyricsListView(
                                        key: ValueKey(currentSong),
                                        expanded: pageHight >= 600,
                                        lines: lyrics.lines,
                                        isKaraoke: lyrics.isKaraoke,
                                      ),
                              ),
                            ),
                          ],

                          if (pageHight < 600) ...[
                            playControls(
                              pageWidth * 0.45,
                              pageHight,
                              currentSong,
                            ),
                            SizedBox(height: coverOnly ? pageHight * 0.08 : 10),
                          ],
                        ],
                      ),
                    ),
                    SizedBox(width: pageWidth * 0.05),
                  ],
                ),
              ),

              if (!coverOnly)
                Positioned(
                  right: pageHight < 600 ? pageWidth * 0.05 : 60,
                  bottom: 100,
                  child: ValueListenableBuilder(
                    valueListenable: immersiveModeNotifier,
                    builder: (context, value, child) {
                      List<Widget> children = [
                        IconButton(
                          color: lyricsPageForegroundColor.value,
                          onPressed: () {
                            lyricsFontSizeOffsetNotifier.value += 2;
                            setting.save();
                          },
                          icon: Icon(Icons.text_increase_rounded, size: 20),
                        ),
                        IconButton(
                          color: lyricsPageForegroundColor.value,
                          onPressed: () {
                            if (lyricsFontSizeOffsetNotifier.value < -2) {
                              return;
                            }
                            lyricsFontSizeOffsetNotifier.value -= 2;
                            setting.save();
                          },
                          icon: Icon(Icons.text_decrease_rounded, size: 18),
                        ),
                      ];
                      return Offstage(
                        offstage: value,
                        child: pageHight <= 600
                            ? Column(children: children)
                            : Row(children: children),
                      );
                    },
                  ),
                ),

              if (!isMobile)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: immersiveModeNotifier,
                    builder: (context, value, child) {
                      return Offstage(offstage: value, child: child);
                    },
                    child: TitleBar(isMainPage: false),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget information(
    double width,
    double pageHight,
    MyAudioMetadata? currentSong,
  ) {
    return Column(
      children: [
        SizedBox(height: pageHight * 0.01),
        SizedBox(
          width: width - 30,
          height: 36,
          child: Center(
            child: ValueListenableBuilder(
              valueListenable: lyricsPageHighlightTextColor.valueNotifier,
              builder: (context, value, child) {
                return ScrollingTitle(
                  getTitle(currentSong),
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 20,
                    color: value,
                  ),
                  textAlign: TextAlign.center,
                );
              },
            ),
          ),
        ),

        SizedBox(
          width: width - 30,
          height: 28,
          child: Center(
            child: ValueListenableBuilder(
              valueListenable: lyricsPageForegroundColor.valueNotifier,
              builder: (context, value, child) {
                return ScrollingTitle(
                  '${getArtist(currentSong)} - ${getAlbum(currentSong)}',
                  style: TextStyle(fontSize: 14, color: value),
                  textAlign: TextAlign.center,
                );
              },
            ),
          ),
        ),

        SizedBox(height: pageHight * 0.01),
      ],
    );
  }

  Widget playControls(
    double width,
    double pageHight,
    MyAudioMetadata? currentSong,
  ) {
    return ValueListenableBuilder(
      valueListenable: lyricsPageForegroundColor.valueNotifier,
      builder: (context, value, child) {
        return Column(
          children: [
            SizedBox(
              width: width - 15,
              child: SeekBar(color: value, widgetHeight: 20, seekBarHeight: 10),
            ),

            SizedBox(
              width: width,
              child: Row(
                children: [
                  playModeButton(25, iconColor: value),
                  Spacer(),

                  if (isTV) rewindButton(25, iconColor: value),

                  skip2PreviousButton(25, iconColor: value),

                  playOrPauseButton(35, iconColor: value),

                  skip2NextButton(25, iconColor: value),

                  if (isTV) forwardButton(25, iconColor: value),

                  Spacer(),
                  showPlayQueueButton(25, iconColor: value),
                ],
              ),
            ),
            if (!isMobile)
              SizedBox(
                width: width,
                child: Row(
                  children: [
                    Spacer(),

                    SizedBox(width: 40, child: Speaker(color: value)),
                    SizedBox(
                      height: 10,
                      width: width * 0.5,
                      child: VolumeBar(activeColor: value),
                    ),
                    SizedBox(
                      width: 40,
                      child: IconButton(
                        onPressed: () async {
                          showCenterMessage('Desktop lyrics has been removed');
                        },
                        icon: const ImageIcon(desktopLyricsImage, size: 25),

                        color: value,
                      ),
                    ),
                    Spacer(),
                  ],
                ),
              ),
            SizedBox(height: pageHight * 0.02),
          ],
        );
      },
    );
  }
}
