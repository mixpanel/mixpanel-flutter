import 'package:web/web.dart' as web;

/// Remembers, per token and per browser tab, the last replay that was stopped.
///
/// The marker lives in `sessionStorage` and is written synchronously, so it
/// survives a same-tab reload even when the IndexedDB deadline write for the
/// stop has not completed. Only the stopped replay's ID is recorded, so a
/// replay started afterwards gets a new ID and is unaffected.
class WebStoppedReplayMarker {
  final String _key;

  WebStoppedReplayMarker(String token)
    : _key =
          'mp_sr_stopped_${token.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}';

  /// Records [sessionId] as stopped. Storage failures are left to the caller.
  void mark(String sessionId) {
    web.window.sessionStorage.setItem(_key, sessionId);
  }

  /// Whether [sessionId] was recorded as stopped in this tab.
  bool isStopped(String sessionId) {
    try {
      return web.window.sessionStorage.getItem(_key) == sessionId;
    } catch (_) {
      return false;
    }
  }
}
