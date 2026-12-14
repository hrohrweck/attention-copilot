import 'package:flutter/foundation.dart';

/// Presentation-layer settings persisted alongside [AppSettings].
///
/// The ICS URL is deliberately excluded from JSON: it may contain credentials
/// and remains in SecretStore. Every other field is plain, non-secret data.
@immutable
class SettingsExtras {
  const SettingsExtras({
    this.repeatIntervalSeconds = 30,
    this.volumeRampEnabled = true,
    this.maxAlertDurationMinutes = 5,
    this.quietWhenAwayMinutes = 5,
    this.alertWhileLockedOrAway = false,
    this.audioSourceId = 'system',
    this.icsUrl,
    this.macCalendarsEnabled = false,
    this.trayEnabled = true,
    this.residentEnabled = false,
    this.autostartEnabled = false,
  });

  static const SettingsExtras defaults = SettingsExtras();
  static const int currentSchemaVersion = 1;

  /// Audio source ids offered in the selection control.
  static const List<String> audioSourceIds = ['system', 'chime', 'alarm'];

  /// Human-readable label for an [audioSourceIds] entry.
  static String audioSourceLabel(String id) {
    switch (id) {
      case 'system':
        return 'System default';
      case 'chime':
        return 'Chime';
      case 'alarm':
        return 'Alarm';
      default:
        return id;
    }
  }

  /// How often the audio cycle repeats while unacknowledged, in seconds.
  final int repeatIntervalSeconds;

  /// Whether the alert volume is raised over time (volume ramp).
  final bool volumeRampEnabled;

  /// Upper bound for how long an alert may ring, in minutes.
  final int maxAlertDurationMinutes;

  /// Away duration after which alerts are deferred while absent, in minutes.
  final int quietWhenAwayMinutes;

  /// When true the alert fires even while the machine is locked or the user
  /// is away.
  final bool alertWhileLockedOrAway;

  /// Selected audio source id (one of [audioSourceIds]).
  final String audioSourceId;

  /// Configured ICS feed URL, or null when not configured.
  final String? icsUrl;

  /// Whether the macOS native calendar source is switched on.
  final bool macCalendarsEnabled;

  /// Whether the system tray icon is shown.
  final bool trayEnabled;

  /// Whether the app stays resident in the background.
  final bool residentEnabled;

  /// Whether the app starts at login.
  final bool autostartEnabled;

  static const Object _unset = Object();

  /// Parses persisted extras tolerantly. Missing or malformed fields use the
  /// same defaults as a fresh install. [icsUrl] is never read from plaintext.
  factory SettingsExtras.fromJson(Map<String, dynamic> json) {
    final storedAudioSourceId = json['audioSourceId'];
    return SettingsExtras(
      repeatIntervalSeconds: _readInt(
          json['repeatIntervalSeconds'], defaults.repeatIntervalSeconds),
      volumeRampEnabled:
          _readBool(json['volumeRampEnabled'], defaults.volumeRampEnabled),
      maxAlertDurationMinutes: _readInt(
          json['maxAlertDurationMinutes'], defaults.maxAlertDurationMinutes),
      quietWhenAwayMinutes: _readInt(
          json['quietWhenAwayMinutes'], defaults.quietWhenAwayMinutes),
      alertWhileLockedOrAway: _readBool(
          json['alertWhileLockedOrAway'], defaults.alertWhileLockedOrAway),
      audioSourceId: storedAudioSourceId is String &&
              audioSourceIds.contains(storedAudioSourceId)
          ? storedAudioSourceId
          : defaults.audioSourceId,
      macCalendarsEnabled: _readBool(
          json['macCalendarsEnabled'], defaults.macCalendarsEnabled),
      trayEnabled: _readBool(json['trayEnabled'], defaults.trayEnabled),
      residentEnabled:
          _readBool(json['residentEnabled'], defaults.residentEnabled),
      autostartEnabled:
          _readBool(json['autostartEnabled'], defaults.autostartEnabled),
    );
  }

  /// Serializes only non-secret extras in a versioned JSON document.
  Map<String, dynamic> toJson() => {
        'schemaVersion': currentSchemaVersion,
        'repeatIntervalSeconds': repeatIntervalSeconds,
        'volumeRampEnabled': volumeRampEnabled,
        'maxAlertDurationMinutes': maxAlertDurationMinutes,
        'quietWhenAwayMinutes': quietWhenAwayMinutes,
        'alertWhileLockedOrAway': alertWhileLockedOrAway,
        'audioSourceId': audioSourceId,
        'macCalendarsEnabled': macCalendarsEnabled,
        'trayEnabled': trayEnabled,
        'residentEnabled': residentEnabled,
        'autostartEnabled': autostartEnabled,
      };

  /// Returns a copy with the given fields replaced. Pass `icsUrl: null` to
  /// clear the configured ICS feed.
  SettingsExtras copyWith({
    int? repeatIntervalSeconds,
    bool? volumeRampEnabled,
    int? maxAlertDurationMinutes,
    int? quietWhenAwayMinutes,
    bool? alertWhileLockedOrAway,
    String? audioSourceId,
    Object? icsUrl = _unset,
    bool? macCalendarsEnabled,
    bool? trayEnabled,
    bool? residentEnabled,
    bool? autostartEnabled,
  }) {
    return SettingsExtras(
      repeatIntervalSeconds: repeatIntervalSeconds ?? this.repeatIntervalSeconds,
      volumeRampEnabled: volumeRampEnabled ?? this.volumeRampEnabled,
      maxAlertDurationMinutes:
          maxAlertDurationMinutes ?? this.maxAlertDurationMinutes,
      quietWhenAwayMinutes: quietWhenAwayMinutes ?? this.quietWhenAwayMinutes,
      alertWhileLockedOrAway:
          alertWhileLockedOrAway ?? this.alertWhileLockedOrAway,
      audioSourceId: audioSourceId ?? this.audioSourceId,
      icsUrl: identical(icsUrl, _unset) ? this.icsUrl : icsUrl as String?,
      macCalendarsEnabled: macCalendarsEnabled ?? this.macCalendarsEnabled,
      trayEnabled: trayEnabled ?? this.trayEnabled,
      residentEnabled: residentEnabled ?? this.residentEnabled,
      autostartEnabled: autostartEnabled ?? this.autostartEnabled,
    );
  }

  static int _readInt(Object? value, int fallback) =>
      value is int ? value : fallback;

  static bool _readBool(Object? value, bool fallback) =>
      value is bool ? value : fallback;
}
