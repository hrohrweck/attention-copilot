import 'dart:convert';

import 'package:attention_copilot/github/github_auth.dart';
import 'package:attention_copilot/github/github_event.dart';
import 'package:attention_copilot/github/query_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// Scripted fake [http.Client]: answers by URL path from [routes] and records
/// every requested URL, so tests can prove which follow-up endpoints a poll
/// issued. An unstubbed path answers 404, which the query client surfaces as
/// a typed outcome instead of silently swallowing it.
class FakeHttpClient extends http.BaseClient {
  FakeHttpClient(this.routes);

  final Map<String, http.Response> routes;
  final List<Uri> requestedUrls = [];

  List<String> get requestedPaths =>
      requestedUrls.map((url) => url.path).toList();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requestedUrls.add(request.url);
    final response = routes[request.url.path] ??
        http.Response(
          jsonEncode({'message': 'no fake route for ${request.url.path}'}),
          404,
        );
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      request: request,
      reasonPhrase: response.reasonPhrase,
    );
  }
}

http.Response _ok(Object? body) => http.Response(jsonEncode(body), 200);

Map<String, Object?> _notification({
  int number = 42,
  String repo = 'owner/repo',
  String title = 'Add the thing',
}) =>
    {
      'id': '12345',
      'repository': {'full_name': repo},
      'subject': {
        'title': title,
        'url': 'https://api.github.com/repos/$repo/pulls/$number',
        'type': 'PullRequest',
        'latest_comment_url':
            'https://api.github.com/repos/$repo/issues/$number/comments/9001',
      },
      'reason': 'review_requested',
      'updated_at': '2026-09-18T11:00:00Z',
    };

Map<String, Object?> _pr({
  String author = 'octocat',
  bool merged = false,
  String? mergeCommitSha,
  String headSha = 'headsha111',
  String baseRef = 'main',
  int number = 42,
  String title = 'Add the thing',
  String repo = 'owner/repo',
}) =>
    {
      'number': number,
      'title': title,
      'state': merged ? 'closed' : 'open',
      'merged': merged,
      'merge_commit_sha': mergeCommitSha,
      'html_url': 'https://github.com/$repo/pull/$number',
      'user': {'login': author},
      'head': {'sha': headSha},
      'base': {'ref': baseRef},
    };

/// Routes for one poll about PR [number] in [repo]: notifications, the PR
/// payload, and empty follow-ups unless a test overrides them. The check-runs
/// route is keyed by the PR payload's head sha, exactly as the real API is.
Map<String, http.Response> _routes({
  required List<Object?> notifications,
  required Map<String, Object?> pr,
  List<Object?> reviews = const [],
  List<Object?> comments = const [],
  Object? checkRuns = const {'total_count': 0, 'check_runs': []},
  Object? workflowRuns = const {'total_count': 0, 'workflow_runs': []},
  int number = 42,
  String repo = 'owner/repo',
}) {
  final headSha = ((pr['head'] as Map)['sha'] as String);
  return {
    '/notifications': _ok(notifications),
    '/repos/$repo/pulls/$number': _ok(pr),
    '/repos/$repo/pulls/$number/reviews': _ok(reviews),
    '/repos/$repo/issues/$number/comments': _ok(comments),
    '/repos/$repo/commits/$headSha/check-runs': _ok(checkRuns),
    '/repos/$repo/actions/runs': _ok(workflowRuns),
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime.utc(2026, 9, 18, 12, 30);

  GithubQueryClient makeClient(
    FakeHttpClient httpClient, {
    String token = 'test-token',
    String login = 'octocat',
  }) =>
      GithubQueryClient(
        client: httpClient,
        tokenProvider: () => token,
        login: login,
        clock: () => now,
      );

  group('notifications insufficiency', () {
    test('a thread alone cannot classify, so the poll issues per-PR '
        'follow-ups for its own PR', () async {
      // The /notifications payload carries only subject title/url/type and a
      // latest_comment_url: no review state, no check conclusion, no comment
      // author. Classification must come from the follow-ups below.
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(),
        reviews: [
          {
            'id': 555,
            'state': 'APPROVED',
            'submitted_at': '2026-09-18T12:01:00Z',
            'user': {'login': 'reviewer1'},
          },
        ],
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(httpClient.requestedPaths, contains('/notifications'));
      expect(httpClient.requestedPaths,
          contains('/repos/owner/repo/pulls/42'));
      expect(httpClient.requestedPaths,
          contains('/repos/owner/repo/pulls/42/reviews'));
      expect(httpClient.requestedPaths,
          contains('/repos/owner/repo/issues/42/comments'));
      expect(httpClient.requestedPaths,
          contains('/repos/owner/repo/commits/headsha111/check-runs'));
      // The approval is only knowable from the reviews follow-up.
      expect(events.map((e) => e.kind), [GhEventKind.approval]);
    });

    test('since is forwarded to /notifications as an ISO query parameter',
        () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: const [],
        pr: _pr(),
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce(since: DateTime.utc(2026, 9, 18, 12));

      expect(events, isEmpty);
      final notificationsUrl = httpClient.requestedUrls.single;
      expect(notificationsUrl.path, '/notifications');
      expect(notificationsUrl.queryParameters['since'],
          '2026-09-18T12:00:00.000Z');
    });

    test('a PR authored by someone else is dropped after the PR payload, '
        'with no per-PR follow-ups', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(author: 'someoneelse'),
        reviews: [
          {
            'id': 555,
            'state': 'APPROVED',
            'submitted_at': '2026-09-18T12:01:00Z',
            'user': {'login': 'reviewer1'},
          },
        ],
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, isEmpty);
      expect(httpClient.requestedPaths,
          contains('/repos/owner/repo/pulls/42'));
      expect(httpClient.requestedPaths,
          isNot(contains('/repos/owner/repo/pulls/42/reviews')));
      expect(httpClient.requestedPaths,
          isNot(contains('/repos/owner/repo/issues/42/comments')));
      expect(httpClient.requestedPaths,
          isNot(contains('/repos/owner/repo/commits/headsha111/check-runs')));
    });
  });

  group('approval', () {
    test('an APPROVED review by a non-author yields exactly one approval '
        'event keyed by the review id', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(),
        reviews: [
          {
            'id': 555,
            'state': 'APPROVED',
            'submitted_at': '2026-09-18T12:01:00Z',
            'user': {'login': 'reviewer1'},
          },
          {
            'id': 556,
            'state': 'COMMENTED',
            'submitted_at': '2026-09-18T12:02:00Z',
            'user': {'login': 'reviewer2'},
          },
          {
            'id': 557,
            'state': 'APPROVED',
            'submitted_at': '2026-09-18T12:03:00Z',
            'user': {'login': 'octocat'},
          },
          {
            'id': 558,
            'state': 'CHANGES_REQUESTED',
            'submitted_at': '2026-09-18T12:04:00Z',
            'user': {'login': 'reviewer3'},
          },
        ],
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, hasLength(1));
      final event = events.single;
      expect(event.kind, GhEventKind.approval);
      expect(event.id, 'review:555');
      expect(event.repo, 'owner/repo');
      expect(event.number, 42);
      expect(event.title, 'Add the thing');
      expect(event.url, 'https://github.com/owner/repo/pull/42');
      expect(event.triggeredAt, DateTime.utc(2026, 9, 18, 12, 1));
    });
  });

  group('failed check', () {
    test('a failed check run on my PR head sha yields one failedCheck '
        'event keyed by the check run id', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(),
        checkRuns: {
          'total_count': 3,
          'check_runs': [
            {
              'id': 776,
              'name': 'build',
              'conclusion': 'success',
              'status': 'completed',
              'html_url': 'https://github.com/owner/repo/runs/776',
              'completed_at': '2026-09-18T12:05:00Z',
            },
            {
              'id': 777,
              'name': 'tests',
              'conclusion': 'failure',
              'status': 'completed',
              'html_url': 'https://github.com/owner/repo/runs/777',
              'completed_at': '2026-09-18T12:06:00Z',
            },
            {
              'id': 778,
              'name': 'lint',
              'conclusion': null,
              'status': 'in_progress',
              'html_url': 'https://github.com/owner/repo/runs/778',
              'completed_at': null,
            },
          ],
        },
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, hasLength(1));
      final event = events.single;
      expect(event.kind, GhEventKind.failedCheck);
      expect(event.id, 'check-run:777');
      expect(event.repo, 'owner/repo');
      expect(event.number, 42);
      expect(event.title, 'Add the thing');
      expect(event.url, 'https://github.com/owner/repo/runs/777');
      expect(event.triggeredAt, DateTime.utc(2026, 9, 18, 12, 6));
    });
  });

  group('comment', () {
    test('a comment by someone else yields one comment event', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(),
        comments: [
          {
            'id': 9001,
            'created_at': '2026-09-18T12:10:00Z',
            'html_url':
                'https://github.com/owner/repo/pull/42#issuecomment-9001',
            'user': {'login': 'reviewer1', 'type': 'User'},
          },
        ],
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, hasLength(1));
      final event = events.single;
      expect(event.kind, GhEventKind.comment);
      expect(event.id, 'comment:9001');
      expect(event.repo, 'owner/repo');
      expect(event.number, 42);
      expect(event.title, 'Add the thing');
      expect(event.url,
          'https://github.com/owner/repo/pull/42#issuecomment-9001');
      expect(event.triggeredAt, DateTime.utc(2026, 9, 18, 12, 10));
    });

    test('my own comment yields no event (self-echo suppression)', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(),
        comments: [
          {
            'id': 9002,
            'created_at': '2026-09-18T12:11:00Z',
            'html_url':
                'https://github.com/owner/repo/pull/42#issuecomment-9002',
            'user': {'login': 'octocat', 'type': 'User'},
          },
        ],
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, isEmpty);
    });

    test('a bot comment is still delivered (bots are not filtered)',
        () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification()],
        pr: _pr(),
        comments: [
          {
            'id': 9003,
            'created_at': '2026-09-18T12:12:00Z',
            'html_url':
                'https://github.com/owner/repo/pull/42#issuecomment-9003',
            'user': {'login': 'dependabot[bot]', 'type': 'Bot'},
          },
        ],
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, hasLength(1));
      expect(events.single.kind, GhEventKind.comment);
      expect(events.single.id, 'comment:9003');
    });
  });

  group('post-merge Actions failure', () {
    test('a failed run whose head_sha is the merge commit links to my '
        'merged PR even when pull_requests is empty (fork case)', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification(number: 43, title: 'Add the thing')],
        pr: _pr(
          merged: true,
          mergeCommitSha: 'mergesha999',
          headSha: 'headsha222',
          number: 43,
        ),
        workflowRuns: {
          'total_count': 2,
          'workflow_runs': [
            {
              'id': 3130,
              'name': 'CI',
              'conclusion': 'success',
              'head_sha': 'mergesha999',
              'head_branch': 'main',
              'html_url': 'https://github.com/owner/repo/actions/runs/3130',
              'updated_at': '2026-09-18T12:20:00Z',
              'pull_requests': [],
            },
            {
              'id': 3131,
              'name': 'CI',
              'conclusion': 'failure',
              'head_sha': 'mergesha999',
              'head_branch': 'main',
              'html_url': 'https://github.com/owner/repo/actions/runs/3131',
              'updated_at': '2026-09-18T12:25:00Z',
              // Forks: GitHub leaves this empty, so linkage must come from
              // head_sha == merge_commit_sha, probed via branch + head_sha.
              'pull_requests': [],
            },
          ],
        },
        number: 43,
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(events, hasLength(1));
      final event = events.single;
      expect(event.kind, GhEventKind.postMergeFailure);
      expect(event.id, 'workflow-run:3131');
      expect(event.repo, 'owner/repo');
      expect(event.number, 43);
      expect(event.title, 'CI');
      expect(event.url, 'https://github.com/owner/repo/actions/runs/3131');
      expect(event.triggeredAt, DateTime.utc(2026, 9, 18, 12, 25));

      final actionsUrl = httpClient.requestedUrls
          .singleWhere((url) => url.path.endsWith('/actions/runs'));
      expect(actionsUrl.queryParameters['branch'], 'main');
      expect(actionsUrl.queryParameters['head_sha'], 'mergesha999');
    });

    test('a failed run on an unrelated head_sha is not linked to my '
        'merged PR', () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: [_notification(number: 43, title: 'Add the thing')],
        pr: _pr(
          merged: true,
          mergeCommitSha: 'mergesha999',
          headSha: 'headsha222',
          number: 43,
        ),
        workflowRuns: {
          'total_count': 1,
          'workflow_runs': [
            {
              'id': 3132,
              'name': 'CI',
              'conclusion': 'failure',
              'head_sha': 'unrelatedsha000',
              'head_branch': 'main',
              'html_url': 'https://github.com/owner/repo/actions/runs/3132',
              'updated_at': '2026-09-18T12:26:00Z',
              'pull_requests': [],
            },
          ],
        },
        number: 43,
      ));
      final client = makeClient(httpClient);

      final events = await client.pollOnce();

      expect(
        events.where((e) => e.kind == GhEventKind.postMergeFailure),
        isEmpty,
      );
    });
  });

  group('auth passthrough', () {
    test('401 on /notifications surfaces the rejected outcome', () async {
      final routes = _routes(notifications: const [], pr: _pr());
      routes['/notifications'] = http.Response(
        jsonEncode({'message': 'Bad credentials'}),
        401,
      );
      final client = makeClient(FakeHttpClient(routes));

      await expectLater(
        client.pollOnce(),
        throwsA(
          isA<GithubQueryException>().having(
            (e) => e.outcome.status,
            'status',
            GithubAuthStatus.rejected,
          ),
        ),
      );
    });

    test('403 rate-limited on a follow-up endpoint surfaces the '
        'rateLimited outcome with its retry delay', () async {
      final routes = _routes(
        notifications: [_notification()],
        pr: _pr(),
      );
      routes['/repos/owner/repo/pulls/42/reviews'] = http.Response(
        jsonEncode({'message': 'API rate limit exceeded'}),
        403,
        headers: {'x-ratelimit-remaining': '0', 'retry-after': '120'},
      );
      final client = makeClient(FakeHttpClient(routes));

      await expectLater(
        client.pollOnce(),
        throwsA(
          isA<GithubQueryException>()
              .having((e) => e.outcome.status, 'status',
                  GithubAuthStatus.rateLimited)
              .having((e) => e.outcome.retryDelay, 'retryDelay',
                  const Duration(seconds: 120))
              .having((e) => e.outcome.resumeAt, 'resumeAt',
                  now.add(const Duration(seconds: 120))),
        ),
      );
    });

    test('an empty token surfaces missingToken without any request',
        () async {
      final httpClient = FakeHttpClient(_routes(
        notifications: const [],
        pr: _pr(),
      ));
      final client = makeClient(httpClient, token: '');

      await expectLater(
        client.pollOnce(),
        throwsA(
          isA<GithubQueryException>().having(
            (e) => e.outcome.status,
            'status',
            GithubAuthStatus.missingToken,
          ),
        ),
      );
      expect(httpClient.requestedUrls, isEmpty);
    });
  });
}
