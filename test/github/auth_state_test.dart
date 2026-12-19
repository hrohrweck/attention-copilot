import 'dart:convert';

import 'package:attention_copilot/data/storage/secret_store.dart';
import 'package:attention_copilot/github/github_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// In-memory secret backend: same seam as the app smoke tests, local copy so
/// this suite stays independent of the composition-root fakes.
class MemorySecretBackend implements SecureKeyValueBackend {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// Mutable injected clock so Retry-After deadlines can be crossed without
/// sleeping.
class _Clock {
  _Clock(this.now);

  DateTime now;

  DateTime call() => now;

  void advance(Duration duration) => now = now.add(duration);
}

/// Scripted fake [http.Client]: records every request (URL, headers, clock
/// reading) and answers from a queue, repeating the last response.
class FakeHttpClient extends http.BaseClient {
  FakeHttpClient(List<http.Response> responses, this._clock)
      : _responses = List.of(responses);

  final List<http.Response> _responses;
  final DateTime Function() _clock;

  final List<http.BaseRequest> requests = [];
  final List<DateTime> callTimes = [];

  int get callCount => requests.length;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    callTimes.add(_clock());
    final response =
        _responses.length > 1 ? _responses.removeAt(0) : _responses.first;
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      request: request,
      reasonPhrase: response.reasonPhrase,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const token = 'github_pat_TESTSECRET_doNotLogMe';

  late _Clock clock;
  late MemorySecretBackend backend;
  late SecretStore secretStore;
  late List<String> logs;

  GithubAuthClient makeClient(FakeHttpClient httpClient) => GithubAuthClient(
        secretStore: secretStore,
        client: httpClient,
        clock: clock.call,
        logger: logs.add,
      );

  setUp(() {
    clock = _Clock(DateTime.utc(2026, 9, 18, 12, 0, 0));
    backend = MemorySecretBackend();
    secretStore = SecretStore(backend: backend);
    logs = <String>[];
  });

  group('SecretStore github.pat', () {
    test('save/read round-trips under the github.pat key', () async {
      await secretStore.saveGithubPat(token);

      expect(backend.values, {SecretStore.githubPatKey: token});
      expect(SecretStore.githubPatKey, 'github.pat');
      expect(await secretStore.readGithubPat(), token);

      await secretStore.saveGithubPat(null);
      expect(await secretStore.readGithubPat(), isNull);
    });

    test('clearAuth leaves the GitHub token untouched', () async {
      await secretStore.saveGithubPat(token);
      await secretStore.saveRefreshToken('refresh-token');

      await secretStore.clearAuth();

      expect(await secretStore.readRefreshToken(), isNull);
      expect(await secretStore.readGithubPat(), token);
    });
  });

  group('resolveLogin', () {
    test('200 /user -> ok carrying the login, token sent as Bearer', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(jsonEncode({'login': 'octocat'}), 200),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcome = await auth.resolveLogin();

      expect(outcome.status, GithubAuthStatus.ok);
      expect(outcome.login, 'octocat');
      expect(auth.login, 'octocat');
      expect(httpClient.callCount, 1);
      final request = httpClient.requests.single;
      expect(request.url.toString(), 'https://api.github.com/user');
      expect(request.headers['authorization'], 'Bearer $token');
    });

    test('missing token -> missingToken state and zero requests', () async {
      final httpClient = FakeHttpClient([
        http.Response(jsonEncode({'login': 'octocat'}), 200),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcome = await auth.resolveLogin();

      expect(outcome.status, GithubAuthStatus.missingToken);
      expect(outcome.userMessage.toLowerCase(), contains('token'));
      expect(httpClient.callCount, 0);
    });

    test('401 -> rejected state proposing a new token', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(
          jsonEncode({'message': 'Bad credentials'}),
          401,
          headers: {'www-authenticate': 'Bearer realm="GitHub"'},
        ),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcome = await auth.resolveLogin();

      expect(outcome.status, GithubAuthStatus.rejected);
      expect(outcome.userMessage.toLowerCase(), contains('new token'));
      expect(outcome.login, isNull);
    });

    test(
      '403 with rate-limit headers -> rateLimited with a 120s delay, '
      'and no retry before the deadline',
      () async {
        await secretStore.saveGithubPat(token);
        final httpClient = FakeHttpClient([
          http.Response(
            jsonEncode({'message': 'API rate limit exceeded'}),
            403,
            headers: {
              'x-ratelimit-remaining': '0',
              'retry-after': '120',
            },
          ),
        ], clock.call);
        final auth = makeClient(httpClient);

        final outcome = await auth.ensureToken();

        expect(outcome.status, GithubAuthStatus.rateLimited);
        expect(outcome.retryDelay, const Duration(seconds: 120));
        expect(
          outcome.resumeAt,
          DateTime.utc(2026, 9, 18, 12, 2, 0),
        );
        expect(httpClient.callCount, 1);

        // Halfway to the deadline: ensureToken and resolveLogin both serve
        // the cached outcome without touching the network.
        clock.advance(const Duration(seconds: 60));
        expect(
          (await auth.ensureToken()).status,
          GithubAuthStatus.rateLimited,
        );
        expect(
          (await auth.resolveLogin()).status,
          GithubAuthStatus.rateLimited,
        );
        expect(httpClient.callCount, 1);
        expect(httpClient.callTimes, [DateTime.utc(2026, 9, 18, 12, 0, 0)]);
      },
    );

    test('after the rate-limit deadline ensureToken probes again', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(
          jsonEncode({'message': 'API rate limit exceeded'}),
          403,
          headers: {'x-ratelimit-remaining': '0', 'retry-after': '120'},
        ),
        http.Response(jsonEncode({'login': 'octocat'}), 200),
      ], clock.call);
      final auth = makeClient(httpClient);

      expect(
        (await auth.ensureToken()).status,
        GithubAuthStatus.rateLimited,
      );

      clock.advance(const Duration(seconds: 121));
      final outcome = await auth.ensureToken();

      expect(outcome.status, GithubAuthStatus.ok);
      expect(outcome.login, 'octocat');
      expect(httpClient.callCount, 2);
    });

    test('403 without rate-limit headers -> scopeInsufficient naming '
        'the missing scope from the body', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(
          jsonEncode({
            'message':
                'Resource not accessible by personal access token '
                'requires contents:read',
            'documentation_url': 'https://docs.github.com/en/rest',
          }),
          403,
        ),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcome = await auth.resolveLogin();

      expect(outcome.status, GithubAuthStatus.scopeInsufficient);
      expect(outcome.missingScopes, ['contents:read']);
      expect(outcome.userMessage, contains('contents:read'));
    });

    test('403 fine-grained rejection names the classic-token remedy',
        () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(
          jsonEncode({
            'message':
                'Resource not accessible by fine-grained personal '
                'access token',
            'documentation_url': 'https://docs.github.com/en/rest',
          }),
          403,
        ),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcome = await auth.resolveLogin();

      expect(outcome.status, GithubAuthStatus.scopeInsufficient);
      expect(outcome.missingScopes, [
        'notifications (classic token required)',
      ]);
      expect(outcome.userMessage, contains('classic token required'));
    });

    test('422 -> scopeInsufficient naming the scope from errors', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(
          jsonEncode({
            'message': 'Validation Failed',
            'errors': [
              {'message': 'pull_requests:read is required'},
            ],
          }),
          422,
        ),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcome = await auth.resolveLogin();

      expect(outcome.status, GithubAuthStatus.scopeInsufficient);
      expect(outcome.missingScopes, ['pull_requests:read']);
    });

    test('ensureToken performs zero network calls once ok', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(jsonEncode({'login': 'octocat'}), 200),
      ], clock.call);
      final auth = makeClient(httpClient);

      final first = await auth.ensureToken();
      final second = await auth.ensureToken();
      final third = await auth.resolveLogin();

      expect(first.status, GithubAuthStatus.ok);
      expect(second, same(first));
      expect(third, same(first));
      expect(httpClient.callCount, 1);
    });

    test('refresh re-probes after the token was replaced', () async {
      await secretStore.saveGithubPat('github_pat_old');
      final httpClient = FakeHttpClient([
        http.Response(jsonEncode({'message': 'Bad credentials'}), 401),
        http.Response(jsonEncode({'login': 'octocat'}), 200),
      ], clock.call);
      final auth = makeClient(httpClient);

      expect(
        (await auth.ensureToken()).status,
        GithubAuthStatus.rejected,
      );
      // Cached rejected state: ensureToken stays off the network.
      expect(
        (await auth.ensureToken()).status,
        GithubAuthStatus.rejected,
      );
      expect(httpClient.callCount, 1);

      await secretStore.saveGithubPat(token);
      final outcome = await auth.refresh();

      expect(outcome.status, GithubAuthStatus.ok);
      expect(httpClient.callCount, 2);
      expect(
        httpClient.requests.last.headers['authorization'],
        'Bearer $token',
      );
    });

    test('the token never appears in logs or outcome text', () async {
      await secretStore.saveGithubPat(token);
      final httpClient = FakeHttpClient([
        http.Response(jsonEncode({'login': 'octocat'}), 200),
        http.Response(jsonEncode({'message': 'Bad credentials'}), 401),
        http.Response(
          jsonEncode({'message': 'API rate limit exceeded'}),
          403,
          headers: {'x-ratelimit-remaining': '0', 'retry-after': '120'},
        ),
      ], clock.call);
      final auth = makeClient(httpClient);

      final outcomes = <GithubAuthOutcome>[
        await auth.resolveLogin(),
        await auth.refresh(),
        await auth.refresh(),
      ];

      expect(logs, isNotEmpty);
      expect(logs.join('\n'), isNot(contains(token)));
      for (final outcome in outcomes) {
        expect(outcome.toString(), isNot(contains(token)));
        expect(outcome.userMessage, isNot(contains(token)));
      }
    });
  });

  group('classifyStatus', () {
    test('Retry-After as HTTP-date computes the delay against now', () {
      final outcome = GithubAuthClient.classifyStatus(
        statusCode: 403,
        headers: {
          'x-ratelimit-remaining': '0',
          // 2026-09-18 is a Friday; three minutes past the injected now.
          'retry-after': 'Fri, 18 Sep 2026 12:03:00 GMT',
        },
        body: jsonEncode({'message': 'API rate limit exceeded'}),
        now: DateTime.utc(2026, 9, 18, 12, 0, 0),
      );

      expect(outcome.status, GithubAuthStatus.rateLimited);
      expect(outcome.retryDelay, const Duration(minutes: 3));
      expect(outcome.resumeAt, DateTime.utc(2026, 9, 18, 12, 3, 0));
    });

    test('Retry-After seconds form', () {
      final outcome = GithubAuthClient.classifyStatus(
        statusCode: 429,
        headers: {'retry-after': '45'},
        now: DateTime.utc(2026, 9, 18, 12, 0, 0),
      );

      expect(outcome.status, GithubAuthStatus.rateLimited);
      expect(outcome.retryDelay, const Duration(seconds: 45));
    });

    test('a past HTTP-date clamps the delay to zero', () {
      final outcome = GithubAuthClient.classifyStatus(
        statusCode: 403,
        headers: {
          'x-ratelimit-remaining': '0',
          'retry-after': 'Fri, 18 Sep 2026 11:59:00 GMT',
        },
        now: DateTime.utc(2026, 9, 18, 12, 0, 0),
      );

      expect(outcome.status, GithubAuthStatus.rateLimited);
      expect(outcome.retryDelay, Duration.zero);
    });

    test('header lookup is case-insensitive', () {
      final outcome = GithubAuthClient.classifyStatus(
        statusCode: 403,
        headers: {
          'X-RateLimit-Remaining': '0',
          'Retry-After': '30',
        },
        now: DateTime.utc(2026, 9, 18, 12, 0, 0),
      );

      expect(outcome.status, GithubAuthStatus.rateLimited);
      expect(outcome.retryDelay, const Duration(seconds: 30));
    });

    test('x-ratelimit-reset is the fallback when Retry-After is absent', () {
      final now = DateTime.utc(2026, 9, 18, 12, 0, 0);
      final outcome = GithubAuthClient.classifyStatus(
        statusCode: 403,
        headers: {
          'x-ratelimit-remaining': '0',
          'x-ratelimit-reset':
              '${now.add(const Duration(minutes: 2)).millisecondsSinceEpoch ~/ 1000}',
        },
        now: now,
      );

      expect(outcome.status, GithubAuthStatus.rateLimited);
      expect(outcome.retryDelay, const Duration(minutes: 2));
    });

    test('403 with remaining quota is not treated as rate-limited', () {
      final outcome = GithubAuthClient.classifyStatus(
        statusCode: 403,
        headers: {'x-ratelimit-remaining': '4999'},
        body: jsonEncode({'message': 'requires metadata:read'}),
        now: DateTime.utc(2026, 9, 18, 12, 0, 0),
      );

      expect(outcome.status, GithubAuthStatus.scopeInsufficient);
      expect(outcome.missingScopes, ['metadata:read']);
    });
  });
}
