import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../data/storage/secret_store.dart';

/// The three user-visible GitHub token problems, plus the working and
/// no-token states: [ok] (the `GET /user` identity lookup succeeded),
/// [missingToken] (nothing stored, so no request was made), [rejected]
/// (401: GitHub refused the token itself), [rateLimited] (403/429 with
/// rate-limit headers; retry only after [GithubAuthOutcome.resumeAt]) and
/// [scopeInsufficient] (403/404/422 without rate-limit headers: the token
/// lacks a permission GitHub names in the response). [failed] covers every
/// other outcome (network error, unexpected status) so callers never have
/// to guess.
enum GithubAuthStatus {
  ok,
  missingToken,
  rejected,
  rateLimited,
  scopeInsufficient,
  failed,
}

/// Outcome of one GitHub identity lookup: the [status] plus the detail the
/// UI and the scheduler need (the [login] on success, the
/// [retryDelay]/[resumeAt] when rate-limited, the [missingScopes] when the
/// token's permissions are insufficient). Carries no token and no raw
/// response body, so it is always safe to log or show.
class GithubAuthOutcome {
  const GithubAuthOutcome._({
    required this.status,
    this.login,
    this.retryDelay,
    this.resumeAt,
    this.missingScopes = const [],
  });

  const GithubAuthOutcome.ok({String? login})
      : this._(status: GithubAuthStatus.ok, login: login);

  const GithubAuthOutcome.missingToken()
      : this._(status: GithubAuthStatus.missingToken);

  const GithubAuthOutcome.rejected()
      : this._(status: GithubAuthStatus.rejected);

  const GithubAuthOutcome.rateLimited({
    required Duration retryDelay,
    required DateTime resumeAt,
  }) : this._(
          status: GithubAuthStatus.rateLimited,
          retryDelay: retryDelay,
          resumeAt: resumeAt,
        );

  factory GithubAuthOutcome.scopeInsufficient(List<String> scopes) =>
      GithubAuthOutcome._(
        status: GithubAuthStatus.scopeInsufficient,
        missingScopes: List.unmodifiable(scopes),
      );

  const GithubAuthOutcome.failed()
      : this._(status: GithubAuthStatus.failed);

  final GithubAuthStatus status;

  /// GitHub login from `GET /user`; only set on [GithubAuthStatus.ok].
  final String? login;

  /// How long to wait before retrying; only set when rate-limited. The
  /// delay is returned, never slept: the caller schedules the retry.
  final Duration? retryDelay;

  /// Earliest instant a retry may be attempted; only set when
  /// rate-limited. Equal to the probe instant plus [retryDelay].
  final DateTime? resumeAt;

  /// Permission scopes GitHub named as missing in its response body
  /// (e.g. `contents:read`); only set on
  /// [GithubAuthStatus.scopeInsufficient].
  final List<String> missingScopes;

  bool get isOk => status == GithubAuthStatus.ok;

  /// Short, honest, user-visible wording for this state. Pinned by tests.
  String get userMessage => switch (status) {
        GithubAuthStatus.ok => login == null
            ? 'Connected to GitHub.'
            : 'Connected to GitHub as $login.',
        GithubAuthStatus.missingToken =>
          'Add a GitHub personal access token to connect GitHub '
              'notifications.',
        GithubAuthStatus.rejected =>
          'GitHub rejected this token. Enter a new token and try again.',
        GithubAuthStatus.rateLimited => retryDelay != null &&
                retryDelay! > Duration.zero
            ? 'GitHub rate limit reached. Try again in '
                '${retryDelay!.inSeconds} seconds.'
            : 'GitHub rate limit reached. Try again later.',
        GithubAuthStatus.scopeInsufficient => missingScopes.isEmpty
            ? 'This token does not have permission to read GitHub '
                'notifications. Create a new token with read access and '
                'try again.'
            : 'This token is missing required permission(s): '
                '${missingScopes.join(', ')}. Create a token with that '
                'access and try again.',
        GithubAuthStatus.failed =>
          'GitHub could not be reached. Try again later.',
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is GithubAuthOutcome &&
          other.status == status &&
          other.login == login &&
          other.retryDelay == retryDelay &&
          other.resumeAt == resumeAt &&
          listEquals(other.missingScopes, missingScopes);

  @override
  int get hashCode => Object.hash(
        status,
        login,
        retryDelay,
        resumeAt,
        Object.hashAll(missingScopes),
      );

  @override
  String toString() {
    final parts = <String>['status: ${status.name}'];
    if (login != null) parts.add('login: $login');
    if (retryDelay != null) parts.add('retryDelay: $retryDelay');
    if (missingScopes.isNotEmpty) {
      parts.add('missingScopes: ${missingScopes.join(', ')}');
    }
    return 'GithubAuthOutcome(${parts.join(', ')})';
  }
}

/// Logging seam: only status metadata ever reaches a log line, never the
/// token or the request headers, so the default debug sink is safe.
typedef GithubLogSink = void Function(String message);

void _defaultLogSink(String message) => debugPrint(message);

/// One `GET /user` identity lookup against GitHub with the fine-grained
/// personal access token held in [SecretStore] (key `github.pat`).
///
/// Caching semantics, kept explicit: the outcome is cached in memory
/// together with the token it was probed with. [ensureToken] performs
/// **zero network calls** while the cached outcome stands — including
/// while a rate-limit deadline is still pending — and re-probes only when
/// the stored token changed or the deadline passed. [resolveLogin]
/// honours a pending rate-limit deadline for the same token and otherwise
/// probes. Call [refresh] after saving a new token to force a fresh
/// probe. Persisting the login beyond the cache is left to later tasks.
class GithubAuthClient {
  GithubAuthClient({
    required this._secretStore,
    http.Client? client,
    DateTime Function()? clock,
    GithubLogSink? logger,
  })  : _client = client ?? http.Client(),
        _clock = clock ?? DateTime.now,
        _log = logger ?? _defaultLogSink;

  /// The single identity endpoint: `GET /user` returns the token owner's
  /// login, which is all setup needs.
  static final Uri userUri = Uri.parse('https://api.github.com/user');

  final SecretStore _secretStore;
  final http.Client _client;
  final DateTime Function() _clock;
  final GithubLogSink _log;

  GithubAuthOutcome? _cached;

  /// The token the cached outcome was probed with, kept in memory only so
  /// a token change can be detected; never logged, never persisted
  /// outside [SecretStore].
  String? _cachedForToken;

  /// The last probed outcome, if any.
  GithubAuthOutcome? get cachedOutcome => _cached;

  /// The login from the last successful probe, if any.
  String? get login => _cached?.login;

  /// The last probed status, if any.
  GithubAuthStatus? get status => _cached?.status;

  /// The cached outcome if it still stands (same stored token, and any
  /// rate-limit deadline not yet reached); otherwise a fresh
  /// [resolveLogin] probe. Zero network calls while the cache stands.
  Future<GithubAuthOutcome> ensureToken() async {
    final token = await _secretStore.readGithubPat();
    final cached = _cached;
    if (cached != null &&
        _cachedForToken == token &&
        // A transient network failure is never served from cache: the next
        // call re-probes instead of pinning this session to "unreachable".
        cached.status != GithubAuthStatus.failed &&
        (cached.status != GithubAuthStatus.rateLimited ||
            _rateLimitPending(cached))) {
      return cached;
    }
    return resolveLogin(token: token);
  }

  /// Drops the cached outcome and probes again. Call after saving a new
  /// token.
  Future<GithubAuthOutcome> refresh({String? token}) {
    _cached = null;
    _cachedForToken = null;
    return resolveLogin(token: token);
  }

  /// Probes `GET /user` with [token] (or the stored token when omitted)
  /// and classifies the answer via [classifyStatus]. With no token
  /// configured this returns [GithubAuthStatus.missingToken] without any
  /// network call — never a bare, unauthenticated request. A cached `ok`
  /// outcome for the same token, and a still-pending rate-limit outcome,
  /// are returned without a request; anything else probes.
  Future<GithubAuthOutcome> resolveLogin({String? token}) async {
    final effective = token ?? await _secretStore.readGithubPat();
    if (effective == null || effective.isEmpty) {
      final outcome = const GithubAuthOutcome.missingToken();
      _cache(outcome, null);
      _log('github auth: ${outcome.status.name} (no token configured)');
      return outcome;
    }
    final cached = _cached;
    if (cached != null &&
        _cachedForToken == effective &&
        (cached.status == GithubAuthStatus.ok || _rateLimitPending(cached))) {
      return cached;
    }

    final http.Response response;
    try {
      response = await _client.get(
        userUri,
        headers: {
          'Authorization': 'Bearer $effective',
          'Accept': 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
        },
      );
    } catch (_) {
      // The error text is deliberately not logged or surfaced: only the
      // generic failed state reaches the user, and no request detail
      // (which would name the token's transport) reaches the log.
      final outcome = const GithubAuthOutcome.failed();
      _cache(outcome, effective);
      _log('github auth: ${outcome.status.name} (network error)');
      return outcome;
    }

    final outcome = classifyStatus(
      statusCode: response.statusCode,
      headers: response.headers,
      body: response.body,
      now: _clock(),
    );
    _cache(outcome, effective);
    _log(
      'github auth: ${outcome.status.name} '
      '(HTTP ${response.statusCode})'
      '${outcome.login == null ? '' : ' login=${outcome.login}'}',
    );
    return outcome;
  }

  void _cache(GithubAuthOutcome outcome, String? token) {
    _cached = outcome;
    _cachedForToken = token;
  }

  bool _rateLimitPending(GithubAuthOutcome outcome) =>
      outcome.status == GithubAuthStatus.rateLimited &&
      outcome.resumeAt != null &&
      _clock().isBefore(outcome.resumeAt!);

  /// Maps one GitHub response to an outcome:
  ///
  ///  * 200 → [GithubAuthStatus.ok] (login read from the JSON body when
  ///    [login] is not supplied);
  ///  * 401 → [GithubAuthStatus.rejected];
  ///  * 403/429 carrying rate-limit headers (`x-ratelimit-remaining: 0`
  ///    and/or `retry-after`, case-insensitive) →
  ///    [GithubAuthStatus.rateLimited];
  ///  * 403/404/422 without rate-limit headers →
  ///    [GithubAuthStatus.scopeInsufficient] with the scopes named in the
  ///    body;
  ///  * anything else → [GithubAuthStatus.failed].
  static GithubAuthOutcome classifyStatus({
    required int statusCode,
    Map<String, String> headers = const {},
    String body = '',
    DateTime? now,
    String? login,
  }) {
    final at = now ?? DateTime.now();

    String? header(String name) {
      final lower = name.toLowerCase();
      for (final entry in headers.entries) {
        if (entry.key.toLowerCase() == lower) {
          return entry.value;
        }
      }
      return null;
    }

    if (statusCode == 200) {
      return GithubAuthOutcome.ok(login: login ?? _loginFromBody(body));
    }
    if (statusCode == 401) {
      return const GithubAuthOutcome.rejected();
    }

    final remaining = header('x-ratelimit-remaining')?.trim();
    final retryAfter = header('retry-after');
    final rateLimited = statusCode == 429 ||
        (statusCode == 403 &&
            (remaining == '0' || retryAfter != null));
    if (rateLimited) {
      final delay = _retryDelay(
        retryAfter,
        header('x-ratelimit-reset'),
        at,
      );
      return GithubAuthOutcome.rateLimited(
        retryDelay: delay,
        resumeAt: at.add(delay),
      );
    }

    if (statusCode == 403 || statusCode == 404 || statusCode == 422) {
      // Fine-grained tokens cannot call some endpoints at all (notably
      // /notifications, which requires a classic token) - no permission
      // grant fixes that, so name the actual remedy instead of a scope.
      if (body.toLowerCase().contains('fine-grained')) {
        return GithubAuthOutcome.scopeInsufficient(
          const ['notifications (classic token required)'],
        );
      }
      return GithubAuthOutcome.scopeInsufficient(
        _extractMissingScopes(body),
      );
    }
    return const GithubAuthOutcome.failed();
  }

  /// The `login` field of a `GET /user` JSON body, or null when the body
  /// is not a login payload.
  static String? _loginFromBody(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['login'] is String) {
        return decoded['login'] as String;
      }
    } on FormatException {
      // Not JSON: no login to read.
    }
    return null;
  }

  /// The Retry-After delay: delta-seconds first, then the HTTP-date form
  /// (RFC 9110 §10.2.3: delay-seconds or HTTP-date, e.g.
  /// `Fri, 18 Sep 2026 12:03:00 GMT`) measured against the injected
  /// [now], then the `x-ratelimit-reset` epoch fallback. Past instants
  /// clamp to zero — the deadline is already met.
  static Duration _retryDelay(
    String? retryAfter,
    String? resetEpochSeconds,
    DateTime now,
  ) {
    final fromRetryAfter = _parseRetryAfter(retryAfter, now);
    if (fromRetryAfter != null) {
      return fromRetryAfter;
    }
    final reset =
        resetEpochSeconds == null ? null : int.tryParse(resetEpochSeconds.trim());
    if (reset != null) {
      final at = DateTime.fromMillisecondsSinceEpoch(reset * 1000, isUtc: true);
      final diff = at.difference(now);
      return diff.isNegative ? Duration.zero : diff;
    }
    return Duration.zero;
  }

  static Duration? _parseRetryAfter(String? raw, DateTime now) {
    if (raw == null) {
      return null;
    }
    final value = raw.trim();
    if (value.isEmpty) {
      return null;
    }
    final seconds = int.tryParse(value);
    if (seconds != null) {
      return Duration(seconds: seconds < 0 ? 0 : seconds);
    }
    final asDouble = double.tryParse(value);
    if (asDouble != null) {
      return Duration(seconds: asDouble <= 0 ? 0 : asDouble.round());
    }
    DateTime? at;
    try {
      at = HttpDate.parse(value);
    } on HttpException {
      at = DateTime.tryParse(value);
    }
    if (at == null) {
      return null;
    }
    final diff = at.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }

  static final RegExp _colonScopePattern =
      RegExp(r'[a-z][a-z0-9_]*(?::[a-z][a-z0-9_]*)+');

  /// Permission scopes named by a GitHub error body: values of any
  /// scope-like JSON field (`scopes`, `required_scope`, ...) taken
  /// literally, plus every `name:action` token (the fine-grained PAT
  /// permission shape, e.g. `contents:read`) found in the body text —
  /// GitHub puts these in the `message`/`errors` prose. URLs do not
  /// match (the colon in `https://` is followed by `/`, not a name).
  static List<String> _extractMissingScopes(String body) {
    final scopes = <String>{};
    final trimmed = body.trim();
    if (trimmed.isEmpty) {
      return const [];
    }
    try {
      _collectScopedNames(jsonDecode(trimmed), scopes);
    } on FormatException {
      // Plain-text body: the raw scan below still applies.
    }
    for (final match in _colonScopePattern.allMatches(trimmed)) {
      scopes.add(match.group(0)!);
    }
    return List.unmodifiable(scopes);
  }

  static void _collectScopedNames(Object? node, Set<String> out) {
    if (node is Map) {
      for (final entry in node.entries) {
        final key = entry.key.toString().toLowerCase();
        final value = entry.value;
        if (key.contains('scope')) {
          if (value is String) {
            for (final part in value.split(RegExp(r'[\s,]+'))) {
              if (part.isNotEmpty) {
                out.add(part);
              }
            }
          } else if (value is List) {
            for (final item in value) {
              if (item is String && item.isNotEmpty) {
                out.add(item);
              }
            }
          }
        }
        _collectScopedNames(value, out);
      }
    } else if (node is List) {
      for (final item in node) {
        _collectScopedNames(item, out);
      }
    }
  }
}
