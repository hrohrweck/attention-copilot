import 'package:attention_copilot/app/audio_preview.dart';
import 'package:attention_copilot/domain/alert_policy.dart';
import 'package:attention_copilot/ui/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('chime and alarm audio assets are bundled and loadable', (
    tester,
  ) async {
    final chime = await rootBundle.load('assets/audio/chime.mp3');
    final alarm = await rootBundle.load('assets/audio/alarm.mp3');

    expect(chime.lengthInBytes, greaterThan(0));
    expect(alarm.lengthInBytes, greaterThan(0));
  });

  test('default alert profiles use exactly the bundled audio ids', () {
    final profileIds = AlertPolicy.defaults().leadTimes
        .map((leadTime) => leadTime.profile.audioId)
        .toSet();

    expect(profileIds, <String>{'chime', 'alarm'});
    expect(bundledAudioAssetPaths.keys.toSet(), profileIds);
  });

  test('system audio source maps to no bundled asset', () {
    expect(SettingsExtras.audioSourceIds, contains('system'));
    expect(bundledAudioAssetPaths['system'], isNull);
  });
}
