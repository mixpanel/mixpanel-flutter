import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

import '../storage/event_queue_factory_web.dart' show forgetTabOwnerId;

/// Remembers, per token and per browser tab, the replays that were stopped
/// and whose expired deadlines are not yet confirmed in IndexedDB.
///
/// The list lives in `sessionStorage` and is written synchronously, so it
/// survives a same-tab reload even when the IndexedDB deadline write for a
/// stop has not completed. An ID leaves the list only through [clear], once
/// that write is confirmed, so stopping a later replay never drops an earlier
/// one. A replay started afterwards gets a new ID and is unaffected.
class WebStoppedReplayMarker {
  /// Most unconfirmed stops kept per tab. Reaching it means IndexedDB writes
  /// keep failing; see [mark].
  @visibleForTesting
  static const maxEntries = 50;

  final String _token;
  final String _key;

  WebStoppedReplayMarker(String token)
    : _token = token,
      _key =
          'mp_sr_stopped_${token.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}';

  /// Records [sessionId] as stopped.
  ///
  /// If the list is full, or cannot be written, this tab's stored owner ID is
  /// removed instead, so the next page load gets a new ID and offers no
  /// replay recorded under the old one. A full list then restarts with
  /// [sessionId] alone; a write error is rethrown for the caller to log.
  void mark(String sessionId) {
    try {
      final ids = _read()..remove(sessionId);
      if (ids.length >= maxEntries) {
        forgetTabOwnerId(_token);
        ids.clear();
      }
      ids.add(sessionId);
      web.window.sessionStorage.setItem(_key, jsonEncode(ids));
    } catch (_) {
      forgetTabOwnerId(_token);
      rethrow;
    }
  }

  /// Removes [sessionId] once its expired deadlines are confirmed in storage.
  void clear(String sessionId) {
    try {
      final ids = _read();
      if (!ids.remove(sessionId)) return;
      if (ids.isEmpty) {
        web.window.sessionStorage.removeItem(_key);
      } else {
        web.window.sessionStorage.setItem(_key, jsonEncode(ids));
      }
    } catch (_) {
      // Keeping the entry only means the replay stays treated as stopped.
    }
  }

  /// Whether [sessionId] was recorded as stopped in this tab.
  bool isStopped(String sessionId) {
    try {
      return _read().contains(sessionId);
    } catch (_) {
      return false;
    }
  }

  List<String> _read() {
    final raw = web.window.sessionStorage.getItem(_key);
    if (raw == null || raw.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.whereType<String>().toList();
    } on FormatException {
      // A value written by an earlier version holds a single plain ID.
    }
    return <String>[raw];
  }
}
