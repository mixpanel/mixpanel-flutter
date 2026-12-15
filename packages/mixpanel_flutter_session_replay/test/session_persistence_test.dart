import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/logger.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/session/recording_limits.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/session/resumable_session.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/session/session_lifetime.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/session/session_persistence.dart';
import 'package:mixpanel_flutter_session_replay/src/models/configuration.dart';
import 'package:mixpanel_flutter_session_replay/src/models/session.dart';

void main() {
  group('StoredSessionPersistence', () {
    late List<(String, int, int)> writes;
    late StoredSessionPersistence persistence;

    setUp(() {
      writes = [];
      persistence = StoredSessionPersistence(
        write: (id, idle, max, lastActivity) async {
          writes.add((id, idle, max));
          return true;
        },
        logger: MixpanelLogger(LogLevel.none),
      );
    });

    SessionLifetime activeLifetime() => SessionLifetime(
      limits: const RecordingDurationLimits(maximum: Duration(hours: 1)),
      onIdleExpired: () {},
      onMaximumExpired: () {},
    )..begin(clock.now());

    test('holds back activity writes within the debounce window', () {
      fakeAsync((async) {
        // GIVEN an activity write that just landed
        final lifetime = activeLifetime();
        persistence.recordActivity('s', lifetime);

        // WHEN more activity follows inside the debounce window
        async.elapse(expiryWriteDebounce - const Duration(milliseconds: 1));
        persistence.recordActivity('s', lifetime);

        // THEN only the first write reached storage
        expect(writes, hasLength(1));

        // AND activity after the window writes again
        async.elapse(const Duration(milliseconds: 1));
        persistence.recordActivity('s', lifetime);
        expect(writes, hasLength(2));
        lifetime.dispose();
      });
    });

    test('writeNow bypasses the debounce', () {
      fakeAsync((async) {
        // GIVEN an activity write that just landed
        final lifetime = activeLifetime();
        persistence.recordActivity('s', lifetime);

        // WHEN a transition forces a write
        persistence.writeNow('s', lifetime);

        // THEN both reached storage
        expect(writes, hasLength(2));
        lifetime.dispose();
      });
    });

    test('writes nothing without a maximum deadline', () {
      // GIVEN a lifetime that has not begun
      final lifetime = SessionLifetime(
        limits: const RecordingDurationLimits(maximum: Duration(hours: 1)),
        onIdleExpired: () {},
        onMaximumExpired: () {},
      );

      // WHEN
      persistence.writeNow('s', lifetime);

      // THEN
      expect(writes, isEmpty);
    });

    test('expire writes deadlines already in the past', () {
      fakeAsync((async) {
        // WHEN
        persistence.expire('s');

        // THEN
        final now = clock.now().millisecondsSinceEpoch;
        expect(writes.single.$1, 's');
        expect(writes.single.$2, lessThan(now));
        expect(writes.single.$3, lessThan(now));
      });
    });

    test('expire records the stop through the marker before writing', () {
      fakeAsync((async) {
        // GIVEN a persistence that records stops synchronously
        final events = <String>[];
        final marked = StoredSessionPersistence(
          write: (id, idle, max, lastActivity) async {
            events.add('write $id');
            return true;
          },
          markStopped: (id) => events.add('mark $id'),
          logger: MixpanelLogger(LogLevel.none),
        );

        // WHEN the replay is stopped
        marked.expire('s');

        // THEN the marker ran first, before the deadline write
        expect(events, ['mark s', 'write s']);
      });
    });

    test('expire clears the stop once the deadlines are stored', () {
      fakeAsync((async) {
        // GIVEN a write that confirms the stored record was updated
        final cleared = <String>[];
        final marked = StoredSessionPersistence(
          write: (id, idle, max, lastActivity) async => true,
          markStopped: (_) {},
          clearStopped: cleared.add,
          logger: MixpanelLogger(LogLevel.none),
        );

        // WHEN the replay is stopped and the write completes
        marked.expire('s');
        async.flushMicrotasks();

        // THEN the stop record is cleared
        expect(cleared, ['s']);
      });
    });

    test('expire keeps the stop when the deadlines were not stored', () {
      fakeAsync((async) {
        // GIVEN writes that store nothing or fail
        final cleared = <String>[];
        var fail = false;
        final marked = StoredSessionPersistence(
          write: (id, idle, max, lastActivity) async {
            if (fail) throw StateError('storage unavailable');
            return false;
          },
          markStopped: (_) {},
          clearStopped: cleared.add,
          logger: MixpanelLogger(LogLevel.none),
        );

        // WHEN replays are stopped
        marked.expire('not-stored');
        fail = true;
        marked.expire('failed');
        async.flushMicrotasks();

        // THEN neither stop record is cleared
        expect(cleared, isEmpty);
      });
    });

    test('a failing marker does not prevent the deadline write', () {
      fakeAsync((async) {
        // GIVEN a marker that throws
        final marked = StoredSessionPersistence(
          write: (id, idle, max, lastActivity) async {
            writes.add((id, idle, max));
            return true;
          },
          markStopped: (_) => throw StateError('storage unavailable'),
          logger: MixpanelLogger(LogLevel.none),
        );

        // WHEN the replay is stopped
        marked.expire('s');

        // THEN the deadlines are still written
        expect(writes.single.$1, 's');
      });
    });

    test('expire resets the debounce for the next activity write', () {
      fakeAsync((async) {
        // GIVEN an activity write followed by an expiry
        final lifetime = activeLifetime();
        persistence.recordActivity('old', lifetime);
        persistence.expire('old');

        // WHEN the next replay records activity right away
        persistence.recordActivity('new', lifetime);

        // THEN it is not held back by the earlier write
        expect(writes.map((write) => write.$1), ['old', 'old', 'new']);
        lifetime.dispose();
      });
    });

    test('offers a staged replay once', () {
      // GIVEN
      final staged = ResumableSession(
        Session(
          id: 'staged',
          startTime: DateTime.utc(2026),
          status: SessionStatus.active,
        ),
      );
      persistence = StoredSessionPersistence(
        write: (id, idle, max, lastActivity) async {
          writes.add((id, idle, max));
          return true;
        },
        logger: MixpanelLogger(LogLevel.none),
        resumable: staged,
      );

      // WHEN / THEN
      expect(persistence.takeResumable(), same(staged));
      expect(persistence.takeResumable(), isNull);
      expect(writes, isEmpty);
    });

    test('discarding a staged replay expires its record', () {
      // GIVEN
      persistence = StoredSessionPersistence(
        write: (id, idle, max, lastActivity) async {
          writes.add((id, idle, max));
          return true;
        },
        logger: MixpanelLogger(LogLevel.none),
        resumable: ResumableSession(
          Session(
            id: 'staged',
            startTime: DateTime.utc(2026),
            status: SessionStatus.active,
          ),
        ),
      );

      // WHEN
      final discarded = persistence.discardResumable();

      // THEN
      expect(discarded!.session.id, 'staged');
      expect(writes.single.$1, 'staged');
      expect(persistence.takeResumable(), isNull);
    });
  });

  test('SessionPersistence.none never offers a replay', () {
    final persistence = SessionPersistence.none();

    expect(persistence.takeResumable(), isNull);
    expect(persistence.discardResumable(), isNull);
  });
}
