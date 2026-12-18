/// Normalized GitHub events for the instant-event channel.
///
/// Shared contract between the query model (which discovers events) and the
/// instant channel (which dedupes, filters by toggle, and emits). Keeping this
/// type free of any HTTP/JSON shape means neither side needs the other's
/// internals.
library;

/// The four alertable GitHub event classes. Each has its own settings toggle.
enum GhEventKind {
  /// A review approving my PR.
  approval,

  /// A check run failed on my PR.
  failedCheck,

  /// A comment was written on my PR.
  comment,

  /// An Actions workflow failed after my PR merged.
  postMergeFailure,
}

/// One normalized GitHub event, ready for dedupe + toggle filtering + posting.
final class GhEvent {
  const GhEvent({
    required this.id,
    required this.kind,
    required this.repo,
    required this.number,
    required this.title,
    required this.url,
    required this.triggeredAt,
  });

  /// Stable dedupe identity (notification/thread/event id from GitHub).
  /// The channel keys its seen-set on this verbatim string.
  final String id;

  /// Which of the four toggleable classes this event belongs to.
  final GhEventKind kind;

  /// Full name of the repository, e.g. `owner/repo`.
  final String repo;

  /// Pull-request number, or 0 when there is none (post-merge probes).
  final int number;

  /// Human-readable title (PR title / workflow name).
  final String title;

  /// Canonical web URL of the PR / run.
  final String url;

  /// When the event happened (UTC instant).
  final DateTime triggeredAt;
}
