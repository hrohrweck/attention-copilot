/// The GitHub loudness policy: how loudly each [GhEventKind] is presented.
///
/// Approved decision (Gate 1): **banner-only, shown immediately.** Every
/// GitHub event class is notification-grade only - a banner through the
/// notification poster - never an acknowledgement-gated fullscreen alert,
/// and never deferred for presence: banners show immediately even while the
/// screen is locked or the user is away (on macOS they appear at the lock
/// screen; that is the accepted behaviour). In particular, comments never
/// escalate to fullscreen on any platform, and per the same decision no
/// other kind does either.
///
/// Terminology aligns with the meeting-alert vocabulary in
/// `lib/domain/alert_policy.dart`, where `AlertProfile.fullscreen` marks the
/// fullscreen side: GitHub events deliberately live outside that policy and
/// all sit on its non-fullscreen side. Meeting alerts stay
/// acknowledgement-gated fullscreen through the alert engine; GitHub events
/// never enter that path.
///
/// If a fullscreen tier is ever approved for GitHub, it is added here - in
/// this policy and its routing in [deliverGhEvent] - never as a hard-coded
/// branch in a presentation surface.
library;

import 'github_event.dart';

/// How loudly a GitHub event is presented.
enum GhLoudness {
  /// Notification banner only: posted immediately, never
  /// acknowledgement-gated, never deferred while locked or away.
  banner,

  /// Acknowledgement-gated fullscreen surface. No kind maps to this today;
  /// the variant exists so the banner-only decision is stated, and tested,
  /// against a named alternative.
  fullscreen,
}

/// The loudness grade for [kind]. Exhaustive by construction: adding a
/// [GhEventKind] without a row here is a compile error, so a new event class
/// must declare its grade deliberately.
GhLoudness loudnessFor(GhEventKind kind) => switch (kind) {
      GhEventKind.approval => GhLoudness.banner,
      GhEventKind.failedCheck => GhLoudness.banner,
      GhEventKind.comment => GhLoudness.banner,
      GhEventKind.postMergeFailure => GhLoudness.banner,
    };

/// Routes one [event] to [postBanner] according to [loudnessFor].
///
/// The `fullscreen` branch is unreachable today - every kind is
/// banner-grade - and throws a [StateError] if it is ever hit: a future
/// mapping to fullscreen must fail loudly here, where the policy lives,
/// rather than silently post to the wrong surface or silently drop the
/// event. Wiring a real fullscreen surface is a deliberate policy change
/// at this seam, not a surface hard-code.
void deliverGhEvent(
  GhEvent event, {
  required void Function(GhEvent) postBanner,
}) {
  switch (loudnessFor(event.kind)) {
    case GhLoudness.banner:
      postBanner(event);
    case GhLoudness.fullscreen:
      throw StateError(
        'GitHub event ${event.id} (${event.kind.name}) is fullscreen-grade; '
        'no fullscreen GitHub surface exists under the banner-only policy',
      );
  }
}
