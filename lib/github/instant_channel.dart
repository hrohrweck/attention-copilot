/// The GitHub instant-event channel: dedupes polled events by their stable
/// GitHub IDs, filters them by the per-kind settings toggles, and emits the
/// survivors through an injected sink.
///
/// This channel is pure logic and deliberately lives OUTSIDE the agenda
/// pipeline. It never touches agenda state, the alert engine's plan path,
/// presence deferral, or meeting-ended grace retirement: its constructor
/// takes only the seen-set store, the enabled kinds, and the sink, so there
/// is no agenda, engine, orchestrator, or presence object for it to call.
///
/// Locked/away decision: GitHub events bypass presence deferral and grace
/// entirely. This is the banner-only policy: the notification poster still
/// shows banners while the screen is locked or the user is away, so locked
/// defers nothing. Deferring a GitHub event until return would only hide
/// news that a banner could already have shown, and retiring it by grace
/// would lose it altogether.
///
/// The sink is not the alert surface. A later task wires emission to the
/// notification poster; this channel's job ends at correct emission
/// semantics - toggled-off classes never reach the sink, and every enabled
/// event reaches it exactly once per stable ID. Emission is routed through
/// the loudness policy (`loudness_policy.dart`, [deliverGhEvent]): every
/// kind is banner-grade today, so the sink only ever receives banner posts.
library;

import 'github_event.dart';
import 'loudness_policy.dart';
import 'seen_set_store.dart';

/// Emits each newly seen, toggle-enabled [GhEvent] exactly once through the
/// injected sink, remembering delivered IDs in a [SeenSetStore] so duplicates
/// stay suppressed across polls and restarts.
///
/// Callers ingest sequentially (the poller is the single writer, as the
/// seen-set store assumes). The enabled kinds are snapshotted at
/// construction; build a new channel when a toggle changes.
class GhInstantChannel {
  GhInstantChannel({
    required this._store,
    required Set<GhEventKind> enabledKinds,
    required this._onEvent,
  }) : _enabledKinds = Set.unmodifiable(enabledKinds);

  final SeenSetStore _store;
  final Set<GhEventKind> _enabledKinds;
  final void Function(GhEvent) _onEvent;

  /// Ingests one polled batch in order and returns the events emitted to
  /// the sink, in emission order.
  ///
  /// An event whose kind is not enabled is skipped WITHOUT marking its ID
  /// seen, so re-enabling that kind later still delivers the event. An
  /// enabled event is emitted only when [SeenSetStore.checkAndMark]
  /// reports it newly seen; because each call is awaited in turn, the same
  /// ID twice in one batch also emits exactly once. A sink exception
  /// propagates to the caller: that event is already recorded seen, so it
  /// will not be emitted again on the next poll.
  Future<List<GhEvent>> ingest(Iterable<GhEvent> events) async {
    final emitted = <GhEvent>[];
    for (final event in events) {
      if (!_enabledKinds.contains(event.kind)) continue;
      if (await _store.checkAndMark(event.id)) {
        deliverGhEvent(event, postBanner: _onEvent);
        emitted.add(event);
      }
    }
    return emitted;
  }
}
