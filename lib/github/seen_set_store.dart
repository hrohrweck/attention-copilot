import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Upper bound on retained seen IDs. A GitHub notifications poll returns at
/// most about a page (tens to a hundred) of items, so 1000 IDs remember many
/// polls of history while keeping the JSON file to a few tens of kilobytes;
/// the oldest IDs are pruned first when the cap is exceeded.
const int seenSetMaxIds = 1000;

/// Persisted record of which GitHub event IDs the poller has already
/// delivered, plus the opaque poll cursor.
///
/// IDs are opaque strings (e.g. `notification:12345` or a bare numeric ID)
/// and are never parsed. The cursor is opaque too - a `since` timestamp or
/// an ETag, owned by the caller. Only IDs and the cursor are stored here:
/// never tokens, URLs or event payloads.
///
/// Single-writer by design: the poller is the only caller and calls
/// sequentially, so no locking guards concurrent use.
abstract interface class SeenSetStore {
  /// Loads the persisted state. Every other member loads lazily on first
  /// use, so calling this is only needed before reading the synchronous
  /// getters ([ids], [cursor], [loadIssue]) at startup.
  Future<void> load();

  /// Machine-readable reason the persisted document had to be discarded
  /// (`corrupt-seen-set`), or null when it loaded cleanly. The in-memory
  /// state is empty in the corrupt case - loading never throws.
  String? get loadIssue;

  /// Marks [id] seen and persists it. Returns true when [id] was newly
  /// seen, false when it was already recorded (a duplicate delivery).
  Future<bool> checkAndMark(String id);

  /// Whether [id] has already been recorded as seen.
  Future<bool> hasSeen(String id);

  /// Records [id] as seen and persists it. Marking an already-seen ID
  /// again changes nothing.
  Future<void> markSeen(String id);

  /// The recorded IDs, oldest first. Reflects the loaded state; call
  /// [load] or any asynchronous member first.
  List<String> get ids;

  /// The opaque poll cursor, or null when none has been set yet.
  String? get cursor;

  /// Persists [value] as the new poll cursor (null clears it). The value
  /// is stored verbatim; this store never interprets it.
  Future<void> setCursor(String? value);
}

/// File-backed [SeenSetStore]: one JSON document in the application-support
/// directory, written atomically (temp file + rename) following the
/// `_FileEnginePersistence` / `AgendaCache` idiom, so a crash mid-write can
/// never leave a half-written document. A corrupt or truncated file is
/// discarded and reported via [loadIssue] instead of throwing.
class FileSeenSetStore implements SeenSetStore {
  FileSeenSetStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  static const String fileName = 'github_seen_set.json';

  final Future<Directory> Function() _directoryProvider;

  final List<String> _ids = [];
  String? _cursor;
  String? _loadIssue;
  bool _loaded = false;

  File _mainFile(Directory dir) => File('${dir.path}/$fileName');

  File _tmpFile(Directory dir) => File('${dir.path}/$fileName.tmp');

  @override
  String? get loadIssue => _loadIssue;

  @override
  List<String> get ids => List.unmodifiable(_ids);

  @override
  String? get cursor => _cursor;

  @override
  Future<void> load() async {
    if (_loaded) return;
    final dir = await _directoryProvider();
    final file = _mainFile(dir);
    final bool exists;
    try {
      exists = await file.exists();
    } on FileSystemException {
      _loadIssue = 'corrupt-seen-set';
      _loaded = true;
      return;
    }
    if (!exists) {
      _loaded = true;
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(await file.readAsString());
    } on FormatException {
      await _discard(file);
      _loadIssue = 'corrupt-seen-set';
      _loaded = true;
      return;
    } on FileSystemException {
      await _discard(file);
      _loadIssue = 'corrupt-seen-set';
      _loaded = true;
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      await _discard(file);
      _loadIssue = 'corrupt-seen-set';
      _loaded = true;
      return;
    }
    final ids = _parseIds(decoded['ids']);
    _ids
      ..clear()
      ..addAll(ids);
    if (_ids.length > seenSetMaxIds) {
      _ids.removeRange(0, _ids.length - seenSetMaxIds);
    }
    _cursor = decoded['cursor'] is String ? decoded['cursor'] as String : null;
    _loaded = true;
  }

  @override
  Future<bool> checkAndMark(String id) async {
    await _ensureLoaded();
    if (_ids.contains(id)) return false;
    _append(id);
    await _save();
    return true;
  }

  @override
  Future<bool> hasSeen(String id) async {
    await _ensureLoaded();
    return _ids.contains(id);
  }

  @override
  Future<void> markSeen(String id) async {
    await _ensureLoaded();
    if (_ids.contains(id)) return;
    _append(id);
    await _save();
  }

  @override
  Future<void> setCursor(String? value) async {
    await _ensureLoaded();
    _cursor = value;
    await _save();
  }

  Future<void> _ensureLoaded() async {
    if (!_loaded) await load();
  }

  void _append(String id) {
    _ids.add(id);
    if (_ids.length > seenSetMaxIds) {
      _ids.removeRange(0, _ids.length - seenSetMaxIds);
    }
  }

  static List<String> _parseIds(Object? value) {
    if (value is! List) return const [];
    final seen = <String>{};
    return [
      for (final id in value.whereType<String>())
        if (seen.add(id)) id,
    ];
  }

  Future<void> _save() async {
    final dir = await _directoryProvider();
    await dir.create(recursive: true);
    final tmp = _tmpFile(dir);
    await tmp.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'ids': _ids,
        if (_cursor != null) 'cursor': _cursor,
      }),
      flush: true,
    );
    try {
      await tmp.rename(_mainFile(dir).path);
    } on FileSystemException {
      // Windows cannot rename over an existing file.
      final target = _mainFile(dir);
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    }
  }

  /// Best-effort removal of a corrupt document; a failed delete must not
  /// mask the corruption report.
  Future<void> _discard(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Ignored: the next load will report corrupt-seen-set again.
    }
  }
}
