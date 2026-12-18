/// The GitHub poll driver: owns the poll cadence gate and the auth-outcome
/// state machine, and feeds each successful poll into the instant channel.
///
/// Cadence: the gate is REFUSED per heartbeat tick but identical to the
/// calendar refresh gate in `RefreshOrchestrator`
/// (`lib/data/sources/refresh_orchestrator.dart`): a minimum 5-minute
/// interval plus up to 1 minute of jitter, claimed at cycle start so a failed
/// poll also consumes its slot (no hot retry). Those constants are
/// constructor defaults on the orchestrator, not exposed statics, so they are
/// reproduced here with this citation; if the orchestrator's defaults ever
/// change, change [GithubPoller.defaultMinInterval] and
/// [GithubPoller.defaultJitterSpan] with them.
///
/// The poller never throws into its caller (the heartbeat tick or the agenda
/// refresh path): [GithubQueryException]s are folded into [GithubPollState]
/// via the state listener, rate-limit responses pause polling until the
/// outcome's resume instant, and rejected/scope-insufficient/missing-token
/// outcomes stop polling for the life of this poller instance (call [reset]
/// after the user fixes the token). Visibility UI for the recorded state is a
/// later task; until then failures are also `debugPrint`ed by the poller.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'github_auth.dart';
import 'github_event.dart';
import 'query_model.dart';

/// Lifecycle status of the last poll cycle.
enum GithubPollStatus {
  idle,
  ok,
  rateLimited,
  rejected,
  missingToken,
  scopeInsufficient,
  failed,
}

/// Typed result of the last poll cycle. Carries no token and no event
/// payload, so it is always safe to log or surface in diagnostics.
final class GithubPollState {
  const GithubPollState({
    required this.status,
    this.outcome,
    this.resumeAt,
    this.lastPolledAt,
  });

  const GithubPollState.idle()
      : status = GithubPollStatus.idle,
        outcome = null,
        resumeAt = null,
        lastPolledAt = null;

  final GithubPollStatus status;

  /// The auth outcome that ended the cycle, when it failed; null on success.
  final GithubAuthOutcome? outcome;

  /// Earliest instant polling may resume; only set when rate-limited.
  final DateTime? resumeAt;

  /// Instant the last actual poll started, or null before the first poll.
  final DateTime? lastPolledAt;
}

/// Records every event the instant channel emits, for the stub sink on
/// non-macOS platforms and for diagnostics. On macOS the same recording is
/// kept alongside the real banner so diagnostics can show what was posted.
final class GithubDeliveryRecorder {
  final List<GhEvent> deliveries = [];

  void call(GhEvent event) => deliveries.add(event);
}

/// Short human label for one event class, used in banner bodies.
String githubEventKindLabel(GhEventKind kind) => switch (kind) {
      GhEventKind.approval => 'Approved',
      GhEventKind.failedCheck => 'A check failed',
      GhEventKind.comment => 'New comment',
      GhEventKind.postMergeFailure => 'Post-merge workflow failed',
    };

/// Fetches one batch of raw events (one `pollOnce` in production).
typedef GithubEventsFetcher = Future<List<GhEvent>> Function();

/// Ingests one batch into the current instant channel.
typedef GithubEventsIngester = Future<void> Function(List<GhEvent> events);

/// Receives every recorded [GithubPollState] (composition wires this to the
/// state provider).
typedef GithubPollStateListener = void Function(GithubPollState state);

/// Drives GitHub polls at the agenda refresh cadence. One instance per app
/// container; the instant channel is re-read through [GithubEventsIngester]
/// on every cycle, so a rebuilt channel (toggle change) takes effect on the
/// next poll without resetting this poller's gate or failure state.
class GithubPoller {
  GithubPoller({
    required this._fetchEvents,
    required this._ingestEvents,
    required this._clock,
    double Function()? jitter,
    this._onState,
    this.minInterval = defaultMinInterval,
    this.minIntervalJitterSpan = defaultJitterSpan,
  }) : _jitter = jitter ?? _randomJitter;

  /// Identical to `RefreshOrchestrator`'s default `minRefreshInterval`.
  static const Duration defaultMinInterval = Duration(minutes: 5);

  /// Identical to `RefreshOrchestrator`'s default `minIntervalJitterSpan`.
  static const Duration defaultJitterSpan = Duration(minutes: 1);

  final GithubEventsFetcher _fetchEvents;
  final GithubEventsIngester _ingestEvents;
  final DateTime Function() _clock;
  final double Function() _jitter;
  final GithubPollStateListener? _onState;

  /// Minimum time between two polls (see the cadence note above).
  final Duration minInterval;

  /// Maximum extra delay added to [minInterval] by jitter.
  final Duration minIntervalJitterSpan;

  Future<void>? _inFlight;
  DateTime? _nextAllowedAt;
  DateTime? _resumeAt;
  bool _blocked = false;
  GithubPollState _state = const GithubPollState.idle();

  /// The last recorded poll state.
  GithubPollState get state => _state;

  /// The in-flight poll cycle, or a completed future when idle.
  Future<void> get whenIdle => _inFlight ?? Future<void>.value();

  static double _randomJitter() => math.Random().nextDouble();

  /// Clears the failure block and both gates. Call after the user saves a
  /// new token so polling resumes on the next cycle.
  void reset() {
    _blocked = false;
    _resumeAt = null;
    _nextAllowedAt = null;
  }

  /// Runs one poll cycle if the gates allow it. Concurrent calls join the
  /// in-flight cycle, so overlapping heartbeat ticks and refreshes can never
  /// double-poll. Never throws.
  Future<void> maybePoll() {
    final running = _inFlight;
    if (running != null) return running;
    late final Future<void> cycle;
    cycle = _runCycle().whenComplete(() {
      if (identical(_inFlight, cycle)) _inFlight = null;
    });
    _inFlight = cycle;
    return cycle;
  }

  Future<void> _runCycle() async {
    try {
      final now = _clock().toUtc();
      if (_blocked) return;
      final resumeAt = _resumeAt;
      if (resumeAt != null && now.isBefore(resumeAt)) return;
      final nextAllowedAt = _nextAllowedAt;
      if (nextAllowedAt != null && now.isBefore(nextAllowedAt)) return;

      // Claim the cadence slot before polling, exactly like the
      // orchestrator sets its next-allowed instant at refresh start: a
      // failed poll consumes the slot instead of retrying hot.
      _nextAllowedAt =
          now.add(minInterval + (minIntervalJitterSpan * _clampedJitter()));

      final List<GhEvent> events;
      try {
        events = await _fetchEvents();
      } on GithubQueryException catch (error) {
        _recordOutcome(error.outcome, now);
        return;
      }
      await _ingestEvents(events);
      if (_resumeAt != null && !now.isBefore(_resumeAt!)) {
        _resumeAt = null;
      }
      _emit(GithubPollState(
        status: GithubPollStatus.ok,
        lastPolledAt: now,
      ));
    } catch (error) {
      debugPrint('github poll failed: $error');
      _emit(GithubPollState(
        status: GithubPollStatus.failed,
        lastPolledAt: _state.lastPolledAt,
      ));
    }
  }

  void _recordOutcome(GithubAuthOutcome outcome, DateTime now) {
    final status = switch (outcome.status) {
      GithubAuthStatus.ok => GithubPollStatus.failed,
      GithubAuthStatus.missingToken => GithubPollStatus.missingToken,
      GithubAuthStatus.rejected => GithubPollStatus.rejected,
      GithubAuthStatus.rateLimited => GithubPollStatus.rateLimited,
      GithubAuthStatus.scopeInsufficient =>
        GithubPollStatus.scopeInsufficient,
      GithubAuthStatus.failed => GithubPollStatus.failed,
    };
    if (outcome.status == GithubAuthStatus.rateLimited) {
      _resumeAt = outcome.resumeAt ??
          (outcome.retryDelay != null
              ? now.add(outcome.retryDelay!)
              : _nextAllowedAt);
    } else if (outcome.status != GithubAuthStatus.failed &&
        outcome.status != GithubAuthStatus.ok) {
      // Rejected, scope-insufficient and missing-token polls make no further
      // requests until reset(): only a token/settings change can fix them.
      _blocked = true;
    }
    debugPrint('github poll: ${outcome.userMessage}');
    _emit(GithubPollState(
      status: status,
      outcome: outcome,
      resumeAt: outcome.status == GithubAuthStatus.rateLimited
          ? _resumeAt
          : null,
      lastPolledAt: now,
    ));
  }

  double _clampedJitter() {
    final value = _jitter();
    if (value.isNaN) return 0;
    return value.clamp(0.0, 1.0).toDouble();
  }

  void _emit(GithubPollState state) {
    _state = state;
    _onState?.call(state);
  }
}
