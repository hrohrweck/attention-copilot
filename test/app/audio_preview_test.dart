import 'package:attention_copilot/app/audio_preview.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class MockAudioPlayer extends Mock implements AudioPlayer {}

void main() {
  setUpAll(() {
    registerFallbackValue(AssetSource('assets/audio/fallback.mp3'));
  });

  for (final sourceId in ['chime', 'alarm']) {
    testWidgets('$sourceId plays its asset and stops after the preview', (
      tester,
    ) async {
      final player = MockAudioPlayer();
      when(() => player.play(any())).thenAnswer((_) async {});
      when(() => player.stop()).thenAnswer((_) async {});
      when(() => player.dispose()).thenAnswer((_) async {});

      final outcomeFuture = previewAudio(
        sourceId: sourceId,
        playerFactory: () => player,
        playSystemSound: () {},
      );
      await tester.pump();

      final source = verify(() => player.play(captureAny())).captured.single;
      expect(source, isA<AssetSource>());
      expect((source as AssetSource).path, 'assets/audio/$sourceId.mp3');
      verifyNever(() => player.stop());

      await tester.pump(const Duration(milliseconds: 1500));
      final outcome = await outcomeFuture;

      expect(outcome, isA<AudioPreviewSuccess>());
      verify(() => player.stop()).called(1);
    });
  }

  test('a player factory error becomes a failure with the reason', () async {
    final outcome = await previewAudio(
      sourceId: 'chime',
      playerFactory: () => throw StateError('player unavailable'),
      playSystemSound: () {},
    );

    expect(outcome, isA<AudioPreviewFailure>());
    expect(
      (outcome as AudioPreviewFailure).reason,
      contains('player unavailable'),
    );
  });

  test(
    'system invokes the system sound callback without creating a player',
    () async {
      var systemSoundCalls = 0;
      var playerFactoryCalls = 0;

      final outcome = await previewAudio(
        sourceId: 'system',
        playerFactory: () {
          playerFactoryCalls++;
          return MockAudioPlayer();
        },
        playSystemSound: () => systemSoundCalls++,
      );

      expect(outcome, isA<AudioPreviewSuccess>());
      expect(systemSoundCalls, 1);
      expect(playerFactoryCalls, 0);
    },
  );
}
