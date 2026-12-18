import 'dart:convert';

import 'package:http/http.dart' as http;

import 'github_auth.dart';
import 'github_event.dart';

/// A failed poll: the Task 2 [GithubAuthOutcome] for the response that
/// failed (or `failed`/`missingToken` when there was no usable response),
/// plus the endpoint that failed. Carries no token and no response body.
class GithubQueryException implements Exception {
  const GithubQueryException(this.outcome, {this.uri});

  final GithubAuthOutcome outcome;
  final Uri? uri;

  @override
  String toString() =>
      'GithubQueryException(status: ${outcome.status.name}, uri: $uri)';
}

/// Discovers my PR events over the GitHub REST API and returns them as
/// normalized [GhEvent]s.
///
/// Why `/notifications` alone is not enough: a thread carries only the
/// subject title/url/type and a latest-comment URL - no review state, no
/// check conclusion, no comment author - so it cannot classify anything.
/// Each PullRequest thread is therefore followed up per PR. The Search API
/// is deliberately not used for discovery; notifications are the
/// server-state source of truth.
///
/// Endpoint mapping per event class (base `https://api.github.com`):
///  * approval — `GET /repos/{repo}/pulls/{n}/reviews`, `state == APPROVED`
///    by a non-author → `review:{id}`.
///  * failedCheck — `GET /repos/{repo}/commits/{head.sha}/check-runs`,
///    `conclusion == failure` → `check-run:{id}`.
///  * comment — `GET /repos/{repo}/issues/{n}/comments`, author != me →
///    `comment:{id}`. Bots are not filtered: a bot comment is delivered
///    like any other non-self comment. My own comments are suppressed here.
///  * postMergeFailure — for a merged PR,
///    `GET /repos/{repo}/actions/runs?branch={base.ref}&head_sha={merge
///    commit sha}`, `conclusion == failure` → `workflow-run:{id}`. Linkage
///    is `head_sha == merge_commit_sha`: a run's `pull_requests` list is
///    often empty for fork PRs, so it is never relied on.
///
/// Only threads whose PR payload author is [login] are followed up; other
/// people's PRs are dropped after that one payload fetch.
///
/// This client does not dedupe and imposes no cadence: dedupe identity
/// lives in the seen-set (Task 3) and the instant channel dedupes on the
/// emitted ids, so [pollOnce] returns raw classified events, duplicates
/// across polls included. Scheduling belongs to the caller - the refresh
/// orchestrator gates at 5 minutes (plus jitter) and backs off from 30s
/// to 15 minutes (see `RefreshOrchestrator` in
/// `lib/data/sources/refresh_orchestrator.dart`); one [pollOnce] call is
/// one poll, with an optional `since` forwarded to `/notifications`.
/// Conditional requests are out of scope here; cursor threading is a
/// later task.
class GithubQueryClient {
  GithubQueryClient({
    required this._client,
    required this._tokenProvider,
    required this._login,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static final Uri _notificationsUri =
      Uri.https('api.github.com', '/notifications');

  final http.Client _client;
  final String Function() _tokenProvider;
  final String _login;
  final DateTime Function() _clock;

  bool _isMe(String? login) =>
      login != null && login.toLowerCase() == _login.toLowerCase();

  /// One poll: fetch notifications, classify each of my PR threads via its
  /// per-PR follow-ups, and return the raw [GhEvent]s. Throws
  /// [GithubQueryException] carrying the Task 2 outcome when any endpoint
  /// answers non-200 (or is unreachable); errors are never swallowed and
  /// no event list is returned for a failed poll.
  Future<List<GhEvent>> pollOnce({DateTime? since}) async {
    final token = _tokenProvider();
    final notificationsUri = since == null
        ? _notificationsUri
        : Uri.https('api.github.com', '/notifications', {
            'since': since.toUtc().toIso8601String(),
          });
    if (token.isEmpty) {
      throw GithubQueryException(
        const GithubAuthOutcome.missingToken(),
        uri: notificationsUri,
      );
    }

    final threads = await _getJson(notificationsUri, token);
    if (threads is! List) {
      throw GithubQueryException(const GithubAuthOutcome.failed(),
          uri: notificationsUri);
    }

    final events = <GhEvent>[];
    for (final thread in threads) {
      if (thread is! Map) continue;
      final subject = _map(thread['subject']);
      if (subject == null || subject['type'] != 'PullRequest') continue;
      final subjectUrl = _string(subject['url']);
      final repo = _string(_map(thread['repository'])?['full_name']) ??
          _repoFromApiUrl(subjectUrl);
      if (repo == null || subjectUrl == null) continue;

      final prUri = Uri.tryParse(subjectUrl) ??
          Uri.https('api.github.com', '/repos/$repo/pulls/0');
      final pr = _map(await _getJson(prUri, token));
      if (pr == null) {
        throw GithubQueryException(const GithubAuthOutcome.failed(),
            uri: prUri);
      }
      if (!_isMe(_string(_map(pr['user'])?['login']))) continue;

      final number = _int(pr['number']) ?? _numberFromApiUrl(subjectUrl) ?? 0;
      final title = _string(pr['title']) ?? _string(subject['title']) ?? '';
      final prUrl = _string(pr['html_url']) ?? subjectUrl;
      final headSha = _string(_map(pr['head'])?['sha']);

      events.addAll(
          await _approvals(repo, number, title, prUrl, token));
      events.addAll(
          await _comments(repo, number, title, prUrl, token));
      if (headSha != null && headSha.isNotEmpty) {
        events.addAll(await _failedChecks(
            repo, headSha, number, title, prUrl, token));
      }
      final mergeCommitSha = _string(pr['merge_commit_sha']);
      if (pr['merged'] == true &&
          mergeCommitSha != null &&
          mergeCommitSha.isNotEmpty) {
        final baseRef = _string(_map(pr['base'])?['ref']);
        events.addAll(await _postMergeFailures(
          repo,
          number,
          title,
          prUrl,
          mergeCommitSha,
          baseRef,
          token,
        ));
      }
    }
    return List.unmodifiable(events);
  }

  Future<List<GhEvent>> _approvals(
    String repo,
    int number,
    String title,
    String prUrl,
    String token,
  ) async {
    final uri = Uri.https('api.github.com', '/repos/$repo/pulls/$number/reviews');
    final decoded = await _getJson(uri, token);
    if (decoded is! List) return const [];
    return [
      for (final item in decoded)
        if (_map(item) case final review?
            when review['state'] == 'APPROVED' &&
                !_isMe(_string(_map(review['user'])?['login'])) &&
                _int(review['id']) != null)
          GhEvent(
            id: 'review:${_int(review['id'])}',
            kind: GhEventKind.approval,
            repo: repo,
            number: number,
            title: title,
            url: prUrl,
            triggeredAt: _date(review, ['submitted_at']),
          ),
    ];
  }

  Future<List<GhEvent>> _comments(
    String repo,
    int number,
    String title,
    String prUrl,
    String token,
  ) async {
    final uri =
        Uri.https('api.github.com', '/repos/$repo/issues/$number/comments');
    final decoded = await _getJson(uri, token);
    if (decoded is! List) return const [];
    return [
      for (final item in decoded)
        if (_map(item) case final comment?
            when !_isMe(_string(_map(comment['user'])?['login'])) &&
                _int(comment['id']) != null)
          GhEvent(
            id: 'comment:${_int(comment['id'])}',
            kind: GhEventKind.comment,
            repo: repo,
            number: number,
            title: title,
            url: _string(comment['html_url']) ?? prUrl,
            triggeredAt: _date(comment, ['created_at']),
          ),
    ];
  }

  Future<List<GhEvent>> _failedChecks(
    String repo,
    String headSha,
    int number,
    String title,
    String prUrl,
    String token,
  ) async {
    final uri = Uri.https(
        'api.github.com', '/repos/$repo/commits/$headSha/check-runs');
    final decoded = await _getJson(uri, token);
    final runs = decoded is Map
        ? decoded['check_runs']
        : decoded;
    if (runs is! List) return const [];
    return [
      for (final item in runs)
        if (_map(item) case final run?
            when run['conclusion'] == 'failure' && _int(run['id']) != null)
          GhEvent(
            id: 'check-run:${_int(run['id'])}',
            kind: GhEventKind.failedCheck,
            repo: repo,
            number: number,
            title: title,
            url: _string(run['html_url']) ?? prUrl,
            triggeredAt: _date(run, ['completed_at', 'started_at']),
          ),
    ];
  }

  Future<List<GhEvent>> _postMergeFailures(
    String repo,
    int number,
    String title,
    String prUrl,
    String mergeCommitSha,
    String? baseRef,
    String token,
  ) async {
    final uri = Uri.https(
      'api.github.com',
      '/repos/$repo/actions/runs',
      {
        if (baseRef != null && baseRef.isNotEmpty) 'branch': baseRef,
        'head_sha': mergeCommitSha,
      },
    );
    final decoded = await _getJson(uri, token);
    final runs = decoded is Map ? decoded['workflow_runs'] : decoded;
    if (runs is! List) return const [];
    return [
      for (final item in runs)
        if (_map(item) case final run?
            when run['conclusion'] == 'failure' &&
                run['head_sha'] == mergeCommitSha &&
                _int(run['id']) != null)
          GhEvent(
            id: 'workflow-run:${_int(run['id'])}',
            kind: GhEventKind.postMergeFailure,
            repo: repo,
            number: number,
            title: _string(run['name']) ?? title,
            url: _string(run['html_url']) ?? prUrl,
            triggeredAt: _date(run, ['updated_at', 'created_at']),
          ),
    ];
  }

  Future<Object?> _getJson(Uri uri, String token) async {
    final http.Response response;
    try {
      response = await _client.get(
        uri,
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
        },
      );
    } catch (_) {
      throw GithubQueryException(const GithubAuthOutcome.failed(), uri: uri);
    }
    if (response.statusCode != 200) {
      throw GithubQueryException(
        GithubAuthClient.classifyStatus(
          statusCode: response.statusCode,
          headers: response.headers,
          body: response.body,
          now: _clock(),
        ),
        uri: uri,
      );
    }
    try {
      return jsonDecode(response.body);
    } on FormatException {
      throw GithubQueryException(const GithubAuthOutcome.failed(), uri: uri);
    }
  }

  DateTime _date(Map<dynamic, dynamic> json, List<String> keys) {
    for (final key in keys) {
      final parsed = DateTime.tryParse(_string(json[key]) ?? '');
      if (parsed != null) return parsed.toUtc();
    }
    return _clock().toUtc();
  }

  static Map<dynamic, dynamic>? _map(Object? value) =>
      value is Map ? value : null;

  static String? _string(Object? value) => value is String ? value : null;

  static int? _int(Object? value) => value is int
      ? value
      : value is num
          ? value.toInt()
          : value is String
              ? int.tryParse(value)
              : null;

  static String? _repoFromApiUrl(String? url) {
    final segments = Uri.tryParse(url ?? '')?.pathSegments ?? const [];
    final index = segments.indexOf('repos');
    if (index < 0 || index + 2 >= segments.length) return null;
    return '${segments[index + 1]}/${segments[index + 2]}';
  }

  static int? _numberFromApiUrl(String? url) {
    final segments = Uri.tryParse(url ?? '')?.pathSegments ?? const [];
    if (segments.isEmpty) return null;
    return int.tryParse(segments.last);
  }
}
