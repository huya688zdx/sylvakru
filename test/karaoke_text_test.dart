import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sylvakru/base/audio_handler.dart';
import 'package:sylvakru/base/services/lyric.dart';
import 'package:sylvakru/base/widgets/lyric_list_view.dart';

void main() {
  testWidgets('逐字歌词只对正在变色的字使用遮罩', (tester) async {
    final line = LyricLine(Duration.zero, '甲乙丙', [
      for (var i = 0; i < 3; i++)
        LyricToken(Duration(seconds: i), '甲乙丙'[i], Duration(seconds: i + 1)),
    ]);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: KaraokeText(
          line: line,
          position: const Duration(milliseconds: 1500),
          fontSize: 24,
          expanded: true,
        ),
      ),
    );
    expect(find.byType(ShaderMask), findsOneWidget);
    expect(
      find.descendant(of: find.byType(ShaderMask), matching: find.text('乙')),
      findsOneWidget,
    );
    isPlayingNotifier.value = true;
    addTearDown(() => isPlayingNotifier.value = false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.descendant(of: find.byType(ShaderMask), matching: find.text('丙')),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(ShaderMask), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
