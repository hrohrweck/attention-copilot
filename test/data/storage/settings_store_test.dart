import 'dart:convert';

import 'package:attention_copilot/data/storage/settings_store.dart';
import 'package:attention_copilot/data/storage/settings_extras.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void _expectExtras(SettingsExtras actual, SettingsExtras expected) {
  expect(actual.repeatIntervalSeconds, expected.repeatIntervalSeconds);
  expect(actual.volumeRampEnabled, expected.volumeRampEnabled);
  expect(actual.maxAlertDurationMinutes, expected.maxAlertDurationMinutes);
  expect(actual.quietWhenAwayMinutes, expected.quietWhenAwayMinutes);
  expect(actual.alertWhileLockedOrAway, expected.alertWhileLockedOrAway);
  expect(actual.audioSourceId, expected.audioSourceId);
  expect(actual.icsUrl, expected.icsUrl);
  expect(actual.macCalendarsEnabled, expected.macCalendarsEnabled);
  expect(actual.trayEnabled, expected.trayEnabled);
  expect(actual.residentEnabled, expected.residentEnabled);
  expect(actual.autostartEnabled, expected.autostartEnabled);
  expect(actual.githubApprovalEnabled, expected.githubApprovalEnabled);
  expect(actual.githubFailedCheckEnabled, expected.githubFailedCheckEnabled);
  expect(actual.githubCommentEnabled, expected.githubCommentEnabled);
  expect(actual.githubPostMergeFailureEnabled,
      expected.githubPostMergeFailureEnabled);
  expect(actual.wizardDismissed, expected.wizardDismissed);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppSettings', () {
    test('toJson emits a JSON document with an explicit schemaVersion', () {
      const settings = AppSettings(
        schemaVersion: AppSettings.currentSchemaVersion,
        alertLeadMinutes: [10, 1],
        snoozeEnabled: false,
        googleClientId: '12345-example.apps.googleusercontent.com',
      );

      final json = settings.toJson();

      expect(json['schemaVersion'], AppSettings.currentSchemaVersion);
      expect(json['alertLeadMinutes'], [10, 1]);
      expect(json['snoozeEnabled'], isFalse);
      expect(json['googleClientId'], '12345-example.apps.googleusercontent.com');
    });

    test('fromJson preserves unknown future keys and they survive a rewrite',
        () {
      final doc = jsonDecode('''
      {
        "schemaVersion": 1,
        "alertLeadMinutes": [10, 1],
        "snoozeEnabled": false,
        "futureFeatureFlag": true,
        "futureNested": {"a": 1, "b": [2, 3]}
      }
      ''') as Map<String, dynamic>;

      final settings = AppSettings.fromJson(doc);

      expect(settings.unknown.containsKey('futureFeatureFlag'), isTrue);
      expect(settings.unknown['futureNested'], {'a': 1, 'b': [2, 3]});

      final rewritten = settings.toJson();
      expect(rewritten['futureFeatureFlag'], isTrue);
      expect(rewritten['futureNested'], {'a': 1, 'b': [2, 3]});
    });

    test('fromJson tolerates missing and malformed fields', () {
      final settings = AppSettings.fromJson({
        'schemaVersion': 1,
        'alertLeadMinutes': 'not-a-list',
      });

      expect(settings.alertLeadMinutes, AppSettings.defaults().alertLeadMinutes);
      expect(settings.snoozeEnabled, isFalse);
      expect(settings.googleClientId, isNull);
    });
  });

  group('SettingsStore', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('returns defaults when nothing has been saved yet', () async {
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, isNull);
      expect(result.settings.schemaVersion, AppSettings.currentSchemaVersion);
      expect(result.settings.alertLeadMinutes, [10, 1]);
      expect(result.settings.snoozeEnabled, isFalse);
      _expectExtras(result.settings.extras, SettingsExtras.defaults);
    });

    test('round-trips a settings object through shared_preferences', () async {
      SharedPreferences.setMockInitialValues({});
      final store = SettingsStore();

      await store.save(const AppSettings(
        schemaVersion: AppSettings.currentSchemaVersion,
        alertLeadMinutes: [30, 5],
        snoozeEnabled: true,
        googleClientId: 'abc.apps.googleusercontent.com',
      ));

      final result = await store.load();

      expect(result.loadIssue, isNull);
      expect(result.settings.alertLeadMinutes, [30, 5]);
      expect(result.settings.snoozeEnabled, isTrue);
      expect(result.settings.googleClientId,
          'abc.apps.googleusercontent.com');
    });

    test('round-trips every persisted SettingsExtras field', () async {
      const extras = SettingsExtras(
        repeatIntervalSeconds: 60,
        volumeRampEnabled: false,
        maxAlertDurationMinutes: 10,
        quietWhenAwayMinutes: 2,
        alertWhileLockedOrAway: true,
        audioSourceId: 'chime',
        icsUrl: 'https://user:secret@example.com/team.ics',
        macCalendarsEnabled: true,
        trayEnabled: false,
        residentEnabled: true,
        autostartEnabled: true,
        githubApprovalEnabled: true,
        githubFailedCheckEnabled: false,
        githubCommentEnabled: true,
        githubPostMergeFailureEnabled: false,
        wizardDismissed: true,
      );
      final store = SettingsStore();

      await store.save(AppSettings.defaults().copyWith(extras: extras));
      final result = await store.load();

      expect(result.loadIssue, isNull);
      _expectExtras(result.settings.extras, extras.copyWith(icsUrl: null));

      final prefs = await SharedPreferences.getInstance();
      final decoded = jsonDecode(prefs.getString(SettingsStore.storageKey)!)
          as Map<String, dynamic>;
      final storedExtras = decoded['extras'] as Map<String, dynamic>;
      expect(storedExtras['schemaVersion'], 1);
      expect(storedExtras.containsKey('icsUrl'), isFalse);
    });

    test('older and partial extras documents receive field defaults', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 1,
          'alertLeadMinutes': [15],
          'extras': {
            'schemaVersion': 1,
            'repeatIntervalSeconds': 60,
            'macCalendarsEnabled': true,
          },
        }),
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, isNull);
      final expected = SettingsExtras.defaults
          .copyWith(repeatIntervalSeconds: 60, macCalendarsEnabled: true);
      _expectExtras(result.settings.extras, expected);
    });

    test('missing GitHub toggles in stored extras default to false', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 1,
          'extras': {'schemaVersion': 1},
        }),
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, isNull);
      expect(result.settings.extras.githubApprovalEnabled, isFalse);
      expect(result.settings.extras.githubFailedCheckEnabled, isFalse);
      expect(result.settings.extras.githubCommentEnabled, isFalse);
      expect(result.settings.extras.githubPostMergeFailureEnabled, isFalse);
      expect(SettingsExtras.defaults.githubApprovalEnabled, isFalse);
      expect(SettingsExtras.defaults.githubFailedCheckEnabled, isFalse);
      expect(SettingsExtras.defaults.githubCommentEnabled, isFalse);
      expect(SettingsExtras.defaults.githubPostMergeFailureEnabled, isFalse);
    });

    test('malformed GitHub toggle values fall back to false', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 1,
          'extras': {
            'schemaVersion': 1,
            'githubApprovalEnabled': 'yes',
            'githubFailedCheckEnabled': 1,
            'githubCommentEnabled': 'true',
            'githubPostMergeFailureEnabled': null,
          },
        }),
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, isNull);
      expect(result.settings.extras.githubApprovalEnabled, isFalse);
      expect(result.settings.extras.githubFailedCheckEnabled, isFalse);
      expect(result.settings.extras.githubCommentEnabled, isFalse);
      expect(result.settings.extras.githubPostMergeFailureEnabled, isFalse);
    });

    test('malformed extras fields fall back to defaults', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 1,
          'extras': {
            'schemaVersion': 1,
            'repeatIntervalSeconds': 'often',
            'volumeRampEnabled': 'yes',
            'audioSourceId': 42,
            'macCalendarsEnabled': 'true',
          },
        }),
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, isNull);
      _expectExtras(result.settings.extras, SettingsExtras.defaults);
    });

    test('a malformed extras document yields defaults and a load issue',
        () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 1,
          'alertLeadMinutes': [20],
          'extras': 'not-an-object',
        }),
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, 'corrupt-settings');
      expect(result.settings.alertLeadMinutes, [10, 1]);
      _expectExtras(result.settings.extras, SettingsExtras.defaults);
    });

    test('unknown extra keys in the stored document are preserved on rewrite',
        () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 1,
          'alertLeadMinutes': [15],
          'snoozeEnabled': false,
          'someFutureKey': 'keep-me',
        }),
      });
      final store = SettingsStore();

      final result = await store.load();
      expect(result.settings.alertLeadMinutes, [15]);

      await store.save(result.settings);

      final prefs = await SharedPreferences.getInstance();
      final rawOnDisk = prefs.getString(SettingsStore.storageKey)!;
      final decoded = jsonDecode(rawOnDisk) as Map<String, dynamic>;
      expect(decoded['someFutureKey'], 'keep-me');
      expect(decoded['alertLeadMinutes'], [15]);
      expect(decoded['schemaVersion'], AppSettings.currentSchemaVersion);
    });

    test('runs the migration hook when the stored schema is older', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          // Version 0 document: the old field name `leadTimesMinutes`.
          'schemaVersion': 0,
          'leadTimesMinutes': [20, 2],
          'snoozeEnabled': false,
        }),
      });
      final store = SettingsStore(migrations: {
        1: (json) => {
              ...json,
              'alertLeadMinutes':
                  json['leadTimesMinutes'] ?? AppSettings.defaults().alertLeadMinutes,
            },
      });

      final result = await store.load();

      expect(result.loadIssue, isNull);
      expect(result.settings.alertLeadMinutes, [20, 2]);
      expect(result.settings.schemaVersion, AppSettings.currentSchemaVersion);
    });

    test('migrations that would overshoot are not run', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: jsonEncode({
          'schemaVersion': 99,
          'alertLeadMinutes': [10, 1],
        }),
      });
      var migrationRan = false;
      final store = SettingsStore(migrations: {
        100: (json) {
          migrationRan = true;
          return json;
        },
      });

      final result = await store.load();

      expect(result.settings.schemaVersion, AppSettings.currentSchemaVersion);
      expect(migrationRan, isFalse);
    });

    test('a corrupt settings document yields defaults plus a recorded reason',
        () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: '{ this is not valid json',
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.settings.alertLeadMinutes, [10, 1]);
      expect(result.loadIssue, 'corrupt-settings');
    });

    test('a JSON document that is not an object is treated as corrupt',
        () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.storageKey: '[1, 2, 3]',
      });
      final store = SettingsStore();

      final result = await store.load();

      expect(result.loadIssue, 'corrupt-settings');
    });
  });
}
