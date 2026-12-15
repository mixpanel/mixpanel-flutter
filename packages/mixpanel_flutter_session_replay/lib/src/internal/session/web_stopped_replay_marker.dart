import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

import '../storage/event_queue_factory_web.dart' show forgetTabOwnerId;

/// Remembers, per token and per browser tab, the replays that were stopped.
///
/// The list lives in `sessionStorage` and is written synchronously, so it
/// survives a same-tab reload even when the IndexedDB deadline write for a
/// stop has not completed. Each stop adds its replay ID, so stopping a later
/// replay never drops an earlier one. A replay started afterwards gets a new
/// ID and is unaffected.
class WebStoppedReplayMarker {
  /// Most recent stopped IDs kept per tab. Older entries belong to replays
  /// whose stored deadlines have long been written.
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
  /// If the record cannot be written, this tab's stored owner ID is removed
  /// instead, so the next page load gets a new ID and does not offer any
  /// replay recorded under the old one. The original error is then rethrown
  /// for the caller to log.
  void mark(String sessionId) {
    try {
      final ids = _read()
        ..remove(sessionId)
        ..add(sessionId);
      final kept = ids.length > maxEntries
          ? ids.sublist(ids.length - maxEntries)
          : ids;
      web.window.sessionStorage.setItem(_key, jsonEncode(kept));
    } catch (_) {
      forgetTabOwnerId(_token);
      rethrow;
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
