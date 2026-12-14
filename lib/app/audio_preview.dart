import 'package:audioplayers/audioplayers.dart';

/// Bundled audio available to alert profiles and the Settings preview.
///
/// The `system` source deliberately has no entry: it is played through
/// Flutter's [SystemSound] instead of an [AudioPlayer].
const bundledAudioAssetPaths = <String, String>{
  'chime': 'assets/audio/chime.mp3',
  'alarm': 'assets/audio/alarm.mp3',
};

const _previewDuration = Duration(milliseconds: 1500);

/// Result of attempting one bounded audio preview.
sealed class AudioPreviewOutcome {
  const AudioPreviewOutcome();
}

/// The selected sound played successfully.
final class AudioPreviewSuccess extends AudioPreviewOutcome {
  const AudioPreviewSuccess();
}

/// The selected sound could not be played.
final class AudioPreviewFailure extends AudioPreviewOutcome {
  const AudioPreviewFailure(this.reason);

  /// Human-readable playback error for display in the UI.
  final String reason;
}

/// Plays the selected audio source, stopping bundled tones after 1.5 seconds.
///
/// [playerFactory] is injectable so tests can supply or reject a player;
/// [playSystemSound] keeps the platform system-sound dependency at the caller.
Future<AudioPreviewOutcome> previewAudio({
  required String sourceId,
  AudioPlayer Function()? playerFactory,
  required void Function() playSystemSound,
}) async {
  try {
    if (sourceId == 'system') {
      playSystemSound();
      return const AudioPreviewSuccess();
    }

    final assetPath = bundledAudioAssetPaths[sourceId];
    if (assetPath == null) {
      return AudioPreviewFailure('Unknown audio source: $sourceId');
    }

    final player = (playerFactory ?? AudioPlayer.new)();
    try {
      await player.play(AssetSource(assetPath));
      await Future<void>.delayed(_previewDuration);
      await player.stop();
      return const AudioPreviewSuccess();
    } finally {
      await player.dispose();
    }
  } catch (error) {
    return AudioPreviewFailure(error.toString());
  }
}
