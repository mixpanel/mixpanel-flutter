import 'package:clock/clock.dart';

import '../logger.dart';
import 'recording_limits.dart';
import 'resumable_session.dart';
import 'session_lifetime.dart';

/// Writes a replay's deadlines to storage, in epoch milliseconds. Completes
/// with whether a stored record was updated.
typedef SessionDeadlineWriter =
    Future<bool> Function(
      String sessionId,
      int idleExpiresMs,
      int maxExpiresMs,
      int? lastActivityMs,
    );

/// Records synchronously that a replay was stopped, so a page reload cannot
/// resume it even if the asynchronous deadline write never completes.
typedef StoppedReplayMarker = void Function(String sessionId);

/// Forgets a stop recorded by a [StoppedReplayMarker], once the replay's
/// expired deadlines are confirmed in storage.
typedef StoppedReplayClearer = void Function(String sessionId);

/// Carries a replay across page loads: stores its deadlines while it records
/// and hands a stored replay back to be resumed.
///
/// Native platforms start every process with a fresh replay and use
/// [SessionPersistence.none].
abstract class SessionPersistence {
  /// Persists nothing and never offers a session to resume.
  factory SessionPersistence.none() = _NoSessionPersistence;

  /// Whether events can outlive the process, so a backlog may be waiting at
  /// startup. False on native, where the queue is cleared during init.
  bool get persistsAcrossLoads;

  /// Takes the replay waiting to be resumed, if any. It is offered only once.
  ResumableSession? takeResumable();

  /// Drops the replay waiting to be resumed and expires its stored record, so
  /// a later page load cannot resume it either. Returns the dropped replay.
  ResumableSession? discardResumable();

  /// Stores [lifetime]'s deadlines after user activity. Writes are held back
  /// by [expiryWriteDebounce].
  void recordActivity(String sessionId, SessionLifetime lifetime);

  /// Stores [lifetime]'s deadlines immediately.
  void writeNow(String sessionId, SessionLifetime lifetime);

  /// Marks a stored replay as expired so a page reload cannot resume it.
  void expire(String sessionId);
}

class _NoSessionPersistence implements SessionPersistence {
  @override
  bool get persistsAcrossLoads => false;

  @override
  ResumableSession? takeResumable() => null;

  @override
  ResumableSession? discardResumable() => null;

  @override
  void recordActivity(String sessionId, SessionLifetime lifetime) {}

  @override
  void writeNow(String sessionId, SessionLifetime lifetime) {}

  @override
  void expire(String sessionId) {}
}

/// Persists deadlines through a [SessionDeadlineWriter] (IndexedDB on web)
/// and offers the replay a previous page load left recording.
class StoredSessionPersistence implements SessionPersistence {
  @override
  bool get persistsAcrossLoads => true;

  final SessionDeadlineWriter _write;
  final StoppedReplayMarker? _markStopped;
  final StoppedReplayClearer? _clearStopped;
  final MixpanelLogger _logger;
  ResumableSession? _resumable;

  /// Last time deadlines were written, for the activity debounce.
  DateTime? _lastWriteTime;

  StoredSessionPersistence({
    required SessionDeadlineWriter write,
    required MixpanelLogger logger,
    ResumableSession? resumable,
    StoppedReplayMarker? markStopped,
    StoppedReplayClearer? clearStopped,
  }) : _write = write,
       _markStopped = markStopped,
       _clearStopped = clearStopped,
       _logger = logger,
       _resumable = resumable;

  @override
  ResumableSession? takeResumable() {
    final resumable = _resumable;
    _resumable = null;
    return resumable;
  }

  @override
  ResumableSession? discardResumable() {
    final resumable = takeResumable();
    if (resumable != null) expire(resumable.session.id);
    return resumable;
  }

  @override
  void recordActivity(String sessionId, SessionLifetime lifetime) {
    final last = _lastWriteTime;
    if (last != null && clock.now().difference(last) < expiryWriteDebounce) {
      return;
    }
    _save(sessionId, lifetime);
  }

  @override
  void writeNow(String sessionId, SessionLifetime lifetime) {
    _lastWriteTime = null;
    _save(sessionId, lifetime);
  }

  void _save(String sessionId, SessionLifetime lifetime) {
    // Without a maximum deadline there is no active replay to store.
    final maximumExpiry = lifetime.maximumExpiry;
    if (maximumExpiry == null) return;
    _lastWriteTime = clock.now();
    _write(
      sessionId,
      lifetime.persistedIdleExpiry!.millisecondsSinceEpoch,
      maximumExpiry.millisecondsSinceEpoch,
      lifetime.lastActivity?.millisecondsSinceEpoch,
    ).catchError((Object e) {
      _logger.error(
        'Failed to persist idle expiry: $e',
        null,
        null,
        'coordinator',
      );
      return false;
    });
  }

  /// Not debounced: a stop must reach storage even if an activity write just
  /// happened. IndexedDB runs readwrite transactions on the same store in
  /// creation order, so an earlier in-flight activity write cannot land after
  /// this one and revive the session.
  /// The stop is first recorded synchronously through the marker, so it holds
  /// across a reload even if the deadline write below never lands. The record
  /// is cleared once that write is confirmed.
  @override
  void expire(String sessionId) {
    try {
      _markStopped?.call(sessionId);
    } catch (e) {
      _logger.error(
        'Failed to record stopped session: $e',
        null,
        null,
        'coordinator',
      );
    }
    _lastWriteTime = null;
    final expiredMs = clock.now().millisecondsSinceEpoch - 1;
    _write(sessionId, expiredMs, expiredMs, expiredMs)
        .then((stored) {
          // The stop record is only needed until the expired deadlines are in
          // storage. Until then it is kept, whatever else is stopped later.
          if (stored) _clearStopped?.call(sessionId);
        })
        .catchError((Object e) {
          _logger.error(
            'Failed to expire persisted session: $e',
            null,
            null,
            'coordinator',
          );
        });
  }
}
