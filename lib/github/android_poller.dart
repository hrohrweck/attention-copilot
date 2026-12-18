/// The Android background GitHub poll: one WorkManager-triggered run that
/// resolves auth, polls once, ingests through the same instant channel and
/// file seen-set as the foreground path, and posts banners for new events.
///
/// Why this is separate from `GithubPoller`: the foreground poller is a
/// long-lived object whose 5-minute cadence gate and failure block live in
/// memory, but a WorkManager run executes in a fresh background isolate, so
/// that state would reset on every firing. This function therefore shares
/// only the durable seams with the foreground path - one `pollOnce`, the
/// real [GhInstantChannel] (toggle filtering, seen-set dedupe, loudness
/// routing via `deliverGhEvent`), and the persisted [SeenSetStore] - and
/// persists the one piece of cross-run state it needs (a rate-limit resume
/// instant) in the seen-set cursor, which no foreground code reads.
///
/// Cadence: WorkManager's periodic-work platform floor is 15 minutes, so
/// [githubBackgroundFrequency] is 15 minutes even though desktop polling
/// keeps its 5-minute cadence. There is deliberately no in-run cadence
/// gate here: the platform schedule is the gate, and the foreground poller
/// still owns its own 5-minute gate while the app is in the foreground -
/// the shared seen-set makes any overlap harmless (an event delivered by
/// either path is never delivered twice).
///
/// Failure posture: a missing, rejected or scope-insufficient token exits
/// quietly after the auth probe (no query client is even built), a
/// rate-limit outcome persists its resume instant and makes the next run a
/// no-op until that instant passes, and no failure throws into the
/// WorkManager callback. A `failed` outcome simply waits for the next
/// periodic firing, exactly like a failed foreground poll waits for its
/// next cadence slot.
library;

import 'package:flutter/foundation.dart';

import 'github_auth.dart';
import 'github_event.dart';
import 'instant_channel.dart';
import 'query_model.dart';
import 'seen_set_store.dart';

/// Unique name of the periodic WorkManager task; re-registration under the
/// same name updates the existing work instead of duplicating it.
const String githubBackgroundUniqueName = 'githubInstantPoll';

/// Task name the WorkManager callback receives for this poll.
const String githubBackgroundTaskName = 'githubInstantPollTask';

/// Periodic frequency: 15 minutes is Android WorkManager's enforced
/// minimum for periodic work, so this is the fastest background cadence
/// the platform allows (desktop keeps its 5-minute foreground cadence).
const Duration githubBackgroundFrequency = Duration(minutes: 15);

/// Posts one banner for [event]. Production posts through
/// `flutter_local_notifications` (Android implementation); tests record.
typedef GithubBackgroundPoster = Future<void> Function(GhEvent event);

/// Cursor prefix marking a persisted background rate-limit resume instant.
/// The seen-set cursor is opaque and caller-owned, and the foreground path
/// does not use it, so the gate rides there instead of inventing a second
/// persisted file; the prefix keeps it distinct from any future cursor use.
const String _resumeGatePrefix = 'backgroundRateLimitResumeAt:';

/// Runs one background poll. Never throws for an expected GitHub failure
/// (auth outcome or [GithubQueryException]); unexpected errors from the
/// injected dependencies propagate to the WorkManager callback, which
/// logs and still reports success so the schedule is never disturbed.
Future<void> runGithubBackgroundPoll({
  required GithubAuthClient auth,
  required Future<GithubQueryClient> Function() makeQueryClient,
  required SeenSetStore store,
  required Set<GhEventKind> enabledKinds,
  required GithubBackgroundPoster poster,
  required DateTime Function() clock,
}) async {
  final now = clock().toUtc();

  // A rate-limit resume instant persisted by an earlier background run
  // gates this run before any auth probe: the run is a pure no-op.
  await store.load();
  final resumeAt = _readResumeGate(store.cursor);
  if (resumeAt != null && now.isBefore(resumeAt)) return;

  final outcome = await auth.ensureToken();
  switch (outcome.status) {
    case GithubAuthStatus.ok:
      break;
    case GithubAuthStatus.rateLimited:
      await _persistResumeGate(store, outcome, now);
      return;
    case GithubAuthStatus.missingToken:
    case GithubAuthStatus.rejected:
    case GithubAuthStatus.scopeInsufficient:
    case GithubAuthStatus.failed:
      // Quiet exit: only the user's token/settings change can fix the
      // first three, and a failed probe retries on the next firing. No
      // query client is built and no storm is scheduled - WorkManager
      // owns the cadence either way.
      debugPrint('github background poll: ${outcome.userMessage}');
      return;
  }

  final List<GhEvent> events;
  try {
    events = await (await makeQueryClient()).pollOnce();
  } on GithubQueryException catch (error) {
    if (error.outcome.status == GithubAuthStatus.rateLimited) {
      await _persistResumeGate(store, error.outcome, now);
    }
    debugPrint('github background poll: ${error.outcome.userMessage}');
    return;
  } catch (error) {
    debugPrint('github background poll failed: $error');
    return;
  }

  // The real channel does toggle filtering, seen-set dedupe and loudness
  // routing; the collector sink mirrors the foreground recorder. Posting
  // happens after ingest (and is awaited) so no banner is lost when the
  // background isolate exits right after this run.
  final delivered = <GhEvent>[];
  final channel = GhInstantChannel(
    store: store,
    enabledKinds: enabledKinds,
    onEvent: delivered.add,
  );
  await channel.ingest(events);
  for (final event in delivered) {
    try {
      await poster(event);
    } catch (error) {
      debugPrint('github background notification failed: $error');
    }
  }

  if (_readResumeGate(store.cursor) != null) {
    await store.setCursor(null);
  }
}

DateTime? _readResumeGate(String? cursor) {
  if (cursor == null || !cursor.startsWith(_resumeGatePrefix)) return null;
  return DateTime.tryParse(
    cursor.substring(_resumeGatePrefix.length),
  )?.toUtc();
}

Future<void> _persistResumeGate(
  SeenSetStore store,
  GithubAuthOutcome outcome,
  DateTime now,
) async {
  final resumeAt = outcome.resumeAt ??
      (outcome.retryDelay != null
          ? now.add(outcome.retryDelay!)
          : now.add(githubBackgroundFrequency));
  debugPrint('github background poll: ${outcome.userMessage}');
  await store.setCursor(
    '$_resumeGatePrefix${resumeAt.toUtc().toIso8601String()}',
  );
}
