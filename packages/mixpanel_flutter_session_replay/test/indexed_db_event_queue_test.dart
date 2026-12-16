@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/storage/indexed_db_event_queue.dart';
import 'package:mixpanel_flutter_session_replay/src/models/session.dart';
import 'package:mixpanel_flutter_session_replay/src/models/session_event.dart';
import 'package:mixpanel_flutter_session_replay/src/models/configuration.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/logger.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/session/recording_limits.dart';
import 'package:web/web.dart' as web;

import 'helpers/event_queue_contract_tests.dart';

/// Compute the DB name that [IndexedDbEventQueue] uses for a given token.
String _dbNameForToken(String token) =>
    'mixpanel_replay_${token.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}';

/// Delete an IndexedDB database by name (for test cleanup).
Future<void> _deleteDatabase(String name) {
  final completer = Completer<void>();
  final request = web.window.indexedDB.deleteDatabase(name);
  request.onsuccess = (web.Event event) {
    completer.complete();
  }.toJS;
  request.onerror = (web.Event event) {
    completer.complete(); // Best effort
  }.toJS;
  return completer.future;
}

/// Inspect persisted coordination keys without adding a production test API.
Future<List<String>> _readCoordinationKeys(String dbName) {
  final completer = Completer<List<String>>();
  final request = web.window.indexedDB.open(dbName);
  request.onsuccess = (web.Event event) {
    final db = (event.target as web.IDBRequest).result as web.IDBDatabase;
    final txn = db.transaction('coordination'.toJS, 'readonly');
    final keys = txn.objectStore('coordination').getAllKeys();
    txn.oncomplete = (web.Event _) {
      db.close();
      completer.complete((keys.result.dartify()! as List).cast<String>());
    }.toJS;
    txn.onabort = (web.Event _) {
      db.close();
      completer.completeError(StateError('Failed to read coordination keys'));
    }.toJS;
  }.toJS;
  request.onerror = (web.Event _) {
    completer.completeError(StateError('Failed to open $dbName'));
  }.toJS;
  return completer.future;
}

/// Write a raw event row, bypassing the queue's serialization, so tests can
/// store data the current SDK version cannot parse.
Future<void> _insertRawEventRow(String dbName, Map<String, dynamic> row) {
  final completer = Completer<void>();
  final request = web.window.indexedDB.open(dbName);
  request.onsuccess = (web.Event event) {
    final db = (event.target as web.IDBRequest).result as web.IDBDatabase;
    final txn = db.transaction('events'.toJS, 'readwrite');
    txn.objectStore('events').add(row.jsify()!);
    txn.oncomplete = (web.Event _) {
      db.close();
      completer.complete();
    }.toJS;
    txn.onerror = (web.Event _) {
      db.close();
      completer.completeError(StateError('Failed to insert raw event row'));
    }.toJS;
  }.toJS;
  request.onerror = (web.Event event) {
    completer.completeError(StateError('Failed to open $dbName'));
  }.toJS;
  return completer.future;
}

Future<void> _createVersionTwoDatabase(String name) {
  final completer = Completer<void>();
  final request = web.window.indexedDB.open(name, 2);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    final db = (event.target as web.IDBRequest).result as web.IDBDatabase;
    final events = db.createObjectStore(
      'events',
      web.IDBObjectStoreParameters(keyPath: 'id'.toJS, autoIncrement: true),
    );
    events.createIndex('by_session', 'session_id'.toJS);
    events.put(
      <String, dynamic>{
        'session_id': 'legacy-session',
        'distinct_id': 'legacy-user',
        'timestamp': 500,
        'type': EventType.interaction.index,
        'payload_metadata': '{"type":1,"x":0.0,"y":0.0}',
        'payload_binary': null,
        'data_size': 32,
      }.jsify()!,
    );
    final metadata = db.createObjectStore(
      'session_metadata',
      web.IDBObjectStoreParameters(keyPath: 'session_id'.toJS),
    );
    metadata.put(
      <String, dynamic>{
        'session_id': 'legacy-session',
        'last_sequence_number': 2,
        'session_start_time': 1000,
      }.jsify()!,
    );
    db.createObjectStore(
      'coordination',
      web.IDBObjectStoreParameters(keyPath: 'name'.toJS),
    );
  }.toJS;
  request.onsuccess = (web.Event event) {
    ((event.target as web.IDBRequest).result as web.IDBDatabase).close();
    completer.complete();
  }.toJS;
  request.onerror = (web.Event event) {
    completer.completeError(StateError('Failed to create version 2 database'));
  }.toJS;
  return completer.future;
}

void main() {
  group('Initialization lifecycle', () {
    const token = 'initialization-lifecycle';
    late IndexedDbEventQueue storage;

    setUp(() {
      storage = IndexedDbEventQueue(
        token: token,
        logger: MixpanelLogger(LogLevel.none),
      );
    });

    tearDown(() async {
      await storage.dispose();
      await _deleteDatabase(_dbNameForToken(token));
    });

    test('should reject initialization when already disposed', () async {
      // GIVEN a disposed queue
      await storage.dispose();

      // WHEN initialization is requested, THEN it cannot revive the queue
      await expectLater(storage.initialize(), throwsStateError);
    });

    test('should reject initialization when disposed during open', () async {
      // GIVEN an IndexedDB open that has not completed
      final initialization = storage.initialize();
      final rejected = expectLater(initialization, throwsStateError);

      // WHEN the queue is disposed before the browser completes the open
      await storage.dispose();

      // THEN initialization fails rather than attaching a late connection
      await rejected;
    });

    test(
      'should remain usable after concurrent and repeated initialization',
      () async {
        // GIVEN two callers initializing the same queue
        await Future.wait([storage.initialize(), storage.initialize()]);
        final session = Session(
          id: 'initialized-session',
          startTime: DateTime.now(),
          status: SessionStatus.active,
        );
        await storage.createSessionMetadata(session);

        // WHEN another caller initializes the queue again
        await storage.initialize();

        // THEN persisted state remains available
        expect((await storage.getSessionMetadata(session.id))?.id, session.id);
      },
    );
  });

  group('Database Naming', () {
    test('initializes database with sanitized token name', () async {
      final token = 'my-project-token';
      final storage = IndexedDbEventQueue(
        token: token,
        logger: MixpanelLogger(LogLevel.none),
      );
      await storage.initialize();

      // Verify the queue is usable (implicitly tests database creation)
      final oldest = await storage.fetchOldestHeader();
      expect(oldest, isNull);

      await storage.dispose();
      await _deleteDatabase(_dbNameForToken(token));
    });

    test('sanitizes special characters in token for database name', () async {
      final token = 'token/with@special!chars';
      final storage = IndexedDbEventQueue(
        token: token,
        logger: MixpanelLogger(LogLevel.none),
      );
      await storage.initialize();

      // Verify the queue is usable with sanitized name
      final oldest = await storage.fetchOldestHeader();
      expect(oldest, isNull);

      await storage.dispose();
      await _deleteDatabase(_dbNameForToken(token));
    });

    test('upgrades version 2 metadata with the start-time index', () async {
      const token = 'version-two-upgrade';
      final dbName = _dbNameForToken(token);
      await _createVersionTwoDatabase(dbName);

      final storage = IndexedDbEventQueue(
        token: token,
        logger: MixpanelLogger(LogLevel.none),
      );
      await storage.initialize();

      final latest = await storage.getLatestSessionMetadata();
      expect(latest?['session_id'], 'legacy-session');
      expect(latest?['last_sequence_number'], 2);

      final oldest = await storage.fetchOldestHeader();
      expect(oldest?.sessionId, 'legacy-session');
      expect(oldest?.distinctId, 'legacy-user');
      expect(oldest?.timestamp.millisecondsSinceEpoch, 500);

      await storage.dispose();
      await _deleteDatabase(dbName);
    });
  });

  group('Uninitialized State', () {
    test('throws StateError when calling methods before initialize', () {
      final storage = IndexedDbEventQueue(
        token: 'test-token-uninit',
        logger: MixpanelLogger(LogLevel.none),
      );

      assertUninitializedState(storage);
    });
  });

  group('IndexedDbEventQueue', () {
    late IndexedDbEventQueue storage;
    final token = 'test-token';

    setUp(() async {
      storage = IndexedDbEventQueue(
        token: token,
        logger: MixpanelLogger(LogLevel.none),
      );
      await storage.initialize();
    });

    tearDown(() async {
      await storage.dispose();
      await _deleteDatabase(_dbNameForToken(token));
    });

    // Shared contract tests (identical assertions for all EventQueue impls)
    runEventQueueContractTests(() => storage);

    group('Session ownership', () {
      test('rebuilt metadata for an ended session stays unowned', () async {
        // GIVEN the uploader rebuilt metadata for an orphaned backlog
        await storage.createSessionMetadata(
          Session(
            id: 'orphaned-session',
            startTime: DateTime.utc(2025),
            status: SessionStatus.ended,
          ),
        );

        // THEN it is not attributed to this tab and is already expired, so
        // any tab may upload its events but no tab can resume it
        final owned = await storage.getLatestSessionMetadata(
          ownedBy: storage.ownerId,
        );
        expect(owned, isNull);
        final any = await storage.getLatestSessionMetadata();
        expect(any?['owner_id'], isNull);
        expect(any?['max_expires'], 0);
        expect(any?['idle_expires'], 0);
      });

      test('expiry writes do not take a session from another tab', () async {
        // GIVEN a session recorded by another tab
        final otherTab = IndexedDbEventQueue(
          token: token,
          logger: MixpanelLogger(LogLevel.none),
        );
        await otherTab.initialize();
        addTearDown(otherTab.dispose);
        await otherTab.createSessionMetadata(
          Session(
            id: 'other-tab-session',
            startTime: DateTime.utc(2025),
            status: SessionStatus.active,
          ),
        );

        // WHEN this tab writes deadlines for it
        await storage.updateSessionExpiry(
          sessionId: 'other-tab-session',
          idleExpiresMs: 5000000,
          maxExpiresMs: 9000000,
        );

        // THEN ownership is unchanged
        final metadata = await storage.getLatestSessionMetadata();
        expect(metadata?['owner_id'], otherTab.ownerId);
        expect(metadata?['idle_expires'], 5000000);
      });
    });

    group('Unparseable rows', () {
      // A row whose event type this SDK version does not know. Parsing it
      // throws inside the cursor's success callback.
      final unknownTypeRow = <String, dynamic>{
        'session_id': 'future-session',
        'distinct_id': 'user-1',
        'timestamp': 1000,
        'type': 999,
        'payload_metadata': '{}',
        'payload_binary': null,
        'data_size': 2,
      };

      Future<void> expectFailsPromptly(Future<Object?> read) => expectLater(
        read.timeout(const Duration(seconds: 5)),
        throwsA(isNot(isA<TimeoutException>())),
      );

      test('fetchBatch fails instead of hanging', () async {
        await _insertRawEventRow(_dbNameForToken(token), unknownTypeRow);

        await expectFailsPromptly(
          storage.fetchBatch(
            sessionId: 'future-session',
            distinctId: 'user-1',
            maxBytes: 1024,
            maxCount: 10,
          ),
        );
      });

      test('the queue stays usable after a failed read', () async {
        await _insertRawEventRow(_dbNameForToken(token), unknownTypeRow);
        await expectFailsPromptly(
          storage.fetchBatch(
            sessionId: 'future-session',
            distinctId: 'user-1',
            maxBytes: 1024,
            maxCount: 10,
          ),
        );

        // Header reads never touch the payload and keep working.
        final header = await storage.fetchOldestHeader();
        expect(header?.sessionId, 'future-session');
      });
    });

    group('Session Expiry Methods', () {
      test('updateSessionExpiry stores expiry timestamps', () async {
        final session = Session(
          id: 'session1',
          startTime: DateTime.fromMillisecondsSinceEpoch(1000000, isUtc: true),
          status: SessionStatus.active,
        );
        await storage.createSessionMetadata(session);

        final updated = await storage.updateSessionExpiry(
          sessionId: 'session1',
          idleExpiresMs: 5000000,
          maxExpiresMs: 9000000,
        );

        expect(updated, isTrue);
        final metadata = await storage.getLatestSessionMetadata();
        expect(metadata, isNotNull);
        expect(metadata!['session_id'], 'session1');
        expect(metadata['idle_expires'], 5000000);
        expect(metadata['max_expires'], 9000000);
      });

      test('updateSessionExpiry is no-op for non-existent session', () async {
        // Should not throw
        final updated = await storage.updateSessionExpiry(
          sessionId: 'non-existent',
          idleExpiresMs: 5000000,
          maxExpiresMs: 9000000,
        );

        expect(updated, isFalse);
        final metadata = await storage.getLatestSessionMetadata();
        expect(metadata, isNull);
      });

      test('updateSessionExpiry overwrites previous expiry', () async {
        final session = Session(
          id: 'session1',
          startTime: DateTime.fromMillisecondsSinceEpoch(1000000, isUtc: true),
          status: SessionStatus.active,
        );
        await storage.createSessionMetadata(session);

        await storage.updateSessionExpiry(
          sessionId: 'session1',
          idleExpiresMs: 5000000,
          maxExpiresMs: 9000000,
        );
        await storage.updateSessionExpiry(
          sessionId: 'session1',
          idleExpiresMs: 7000000,
          maxExpiresMs: 12000000,
        );

        final metadata = await storage.getLatestSessionMetadata();
        expect(metadata!['idle_expires'], 7000000);
        expect(metadata['max_expires'], 12000000);
      });

      test('getLatestSessionMetadata returns null when empty', () async {
        final metadata = await storage.getLatestSessionMetadata();
        expect(metadata, isNull);
      });

      test(
        'getLatestSessionMetadata returns session with highest start time',
        () async {
          final older = Session(
            id: 'session-old',
            startTime: DateTime.fromMillisecondsSinceEpoch(
              1000000,
              isUtc: true,
            ),
            status: SessionStatus.active,
          );
          final newer = Session(
            id: 'session-new',
            startTime: DateTime.fromMillisecondsSinceEpoch(
              2000000,
              isUtc: true,
            ),
            status: SessionStatus.active,
          );

          // Insert older first, then newer
          await storage.createSessionMetadata(older);
          await storage.createSessionMetadata(newer);

          final metadata = await storage.getLatestSessionMetadata();
          expect(metadata, isNotNull);
          expect(metadata!['session_id'], 'session-new');
          expect(metadata['session_start_time'], 2000000);
        },
      );

      test('getLatestSessionMetadata includes all fields', () async {
        final session = Session(
          id: 'session1',
          startTime: DateTime.fromMillisecondsSinceEpoch(1000000, isUtc: true),
          status: SessionStatus.active,
        );
        await storage.createSessionMetadata(session);
        await storage.updateSequenceNumber('session1', 42);
        await storage.updateSessionExpiry(
          sessionId: 'session1',
          idleExpiresMs: 5000000,
          maxExpiresMs: 9000000,
        );

        final metadata = await storage.getLatestSessionMetadata();
        expect(metadata, isNotNull);
        expect(metadata!['session_id'], 'session1');
        expect(metadata['session_start_time'], 1000000);
        expect(metadata['last_sequence_number'], 42);
        expect(metadata['idle_expires'], 5000000);
        expect(metadata['max_expires'], 9000000);
      });
    });

    group('Upload scope', () {
      Future<void> addEvent(IndexedDbEventQueue queue, String sessionId) =>
          queue.add(
            SessionReplayEvent(
              sessionId: sessionId,
              distinctId: 'user-1',
              timestamp: DateTime.utc(2025),
              type: EventType.interaction,
              payload: InteractionPayload(interactionType: 1, x: 1, y: 2),
            ),
          );

      Future<IndexedDbEventQueue> openOtherTab() async {
        final otherTab = IndexedDbEventQueue(
          token: token,
          ownerId: 'other-tab',
          logger: MixpanelLogger(LogLevel.none),
        );
        await otherTab.initialize();
        addTearDown(otherTab.dispose);
        return otherTab;
      }

      test('skips events of a live session recorded by another tab', () async {
        // GIVEN another tab recording a live session whose events are the
        // oldest in the shared store, followed by this tab's own event
        final otherTab = await openOtherTab();
        await otherTab.createSessionMetadata(
          Session(
            id: 'other-live',
            startTime: DateTime.utc(2025),
            status: SessionStatus.active,
          ),
        );
        final future = DateTime.now().millisecondsSinceEpoch + 3600000;
        await otherTab.updateSessionExpiry(
          sessionId: 'other-live',
          idleExpiresMs: future,
          maxExpiresMs: future,
        );
        await addEvent(otherTab, 'other-live');
        await storage.createSessionMetadata(
          Session(
            id: 'mine',
            startTime: DateTime.utc(2025),
            status: SessionStatus.active,
          ),
        );
        await addEvent(storage, 'mine');

        // THEN this tab only sees its own session, like mixpanel-js where a
        // tab never drains another tab's live replay
        expect((await storage.fetchOldestHeader())?.sessionId, 'mine');
        expect((await storage.fetchNewestHeader())?.sessionId, 'mine');
        expect((await storage.fetchOldestHeader())?.sessionId, 'mine');
        // AND the other tab sees only its own
        expect((await otherTab.fetchOldestHeader())?.sessionId, 'other-live');
      });

      test(
        'a live session stays blocked while its stored deadline lags',
        () async {
          // GIVEN another tab recording a session whose persisted idle
          // deadline has just passed. Its in-memory deadline is newer: the
          // owning tab persists activity at most once per write debounce.
          final otherTab = await openOtherTab();
          await otherTab.createSessionMetadata(
            Session(
              id: 'other-lagging',
              startTime: DateTime.utc(2025),
              status: SessionStatus.active,
            ),
          );
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          await otherTab.updateSessionExpiry(
            sessionId: 'other-lagging',
            idleExpiresMs: nowMs - 1000,
            maxExpiresMs: nowMs + 3600000,
          );
          await addEvent(otherTab, 'other-lagging');

          // THEN this tab does not start draining a replay that may still be
          // recording
          expect(await storage.fetchOldestHeader(), isNull);
        },
      );

      test('another tab may drain a session once it has expired', () async {
        // GIVEN a session another tab recorded whose deadlines have passed,
        // by more than the owning tab's deadline write debounce
        final otherTab = await openOtherTab();
        await otherTab.createSessionMetadata(
          Session(
            id: 'other-expired',
            startTime: DateTime.utc(2025),
            status: SessionStatus.active,
          ),
        );
        final past =
            DateTime.now().millisecondsSinceEpoch -
            expiryWriteDebounce.inMilliseconds -
            1000;
        await otherTab.updateSessionExpiry(
          sessionId: 'other-expired',
          idleExpiresMs: past,
          maxExpiresMs: past,
        );
        await addEvent(otherTab, 'other-expired');

        // THEN its leftovers are eligible for this tab
        expect((await storage.fetchOldestHeader())?.sessionId, 'other-expired');
      });

      test('orphaned events without metadata are always eligible', () async {
        await addEvent(storage, 'no-metadata');

        expect((await storage.fetchOldestHeader())?.sessionId, 'no-metadata');
      });

      test('metadata rebuilt as ended is eligible for any tab', () async {
        // GIVEN the uploader in another tab rebuilt metadata for an orphaned
        // backlog
        final otherTab = await openOtherTab();
        await addEvent(otherTab, 'rebuilt');
        await otherTab.createSessionMetadata(
          Session(
            id: 'rebuilt',
            startTime: DateTime.utc(2025),
            status: SessionStatus.ended,
          ),
        );

        expect((await storage.fetchOldestHeader())?.sessionId, 'rebuilt');
      });

      test(
        'a young session with no deadlines yet stays with its tab',
        () async {
          // GIVEN another tab created metadata moments ago and has not yet
          // written its first deadline
          final otherTab = await openOtherTab();
          await otherTab.createSessionMetadata(
            Session(
              id: 'other-fresh',
              startTime: DateTime.now().toUtc(),
              status: SessionStatus.active,
            ),
          );
          await addEvent(otherTab, 'other-fresh');

          expect(await storage.fetchOldestHeader(), isNull);
        },
      );
    });

    group('Cross-tab upload lease', () {
      test(
        'prunes expired lease rows while preserving active claims',
        () async {
          // GIVEN an abandoned expired claim and a still-active upload
          await storage.acquireUploadLease(
            ownerId: 'closed-tab',
            sessionId: 'expired-session',
            ttl: Duration.zero,
          );
          await storage.acquireUploadLease(
            ownerId: 'active-tab',
            sessionId: 'active-session',
            ttl: const Duration(days: 1),
          );
          expect(
            await _readCoordinationKeys(_dbNameForToken(token)),
            contains('upload_lease:expired-session'),
          );

          // WHEN initialization-time retention cleanup runs, leases use their
          // own expiry rather than the five-day event retention cutoff
          await storage.pruneExpiredData(
            DateTime.now().subtract(const Duration(days: 5)),
          );

          // THEN the expired row is physically removed, but the active claim
          // and shared quota bookkeeping remain
          expect(
            await _readCoordinationKeys(_dbNameForToken(token)),
            unorderedEquals(['storage_size', 'upload_lease:active-session']),
          );
          expect(
            await storage.acquireUploadLease(
              ownerId: 'another-tab',
              sessionId: 'active-session',
              ttl: const Duration(minutes: 2),
            ),
            isFalse,
          );
        },
      );

      test('allows only one queue instance to own the lease', () async {
        final secondTab = IndexedDbEventQueue(
          token: token,
          logger: MixpanelLogger(LogLevel.none),
        );
        await secondTab.initialize();
        addTearDown(secondTab.dispose);

        expect(
          await storage.acquireUploadLease(
            ownerId: 'tab-1',
            sessionId: 'shared-session',
            ttl: const Duration(minutes: 1),
          ),
          isTrue,
        );
        expect(
          await secondTab.acquireUploadLease(
            ownerId: 'tab-2',
            sessionId: 'shared-session',
            ttl: const Duration(minutes: 1),
          ),
          isFalse,
        );

        await storage.releaseUploadLease(
          ownerId: 'tab-1',
          sessionId: 'shared-session',
        );

        expect(
          await secondTab.acquireUploadLease(
            ownerId: 'tab-2',
            sessionId: 'shared-session',
            ttl: const Duration(minutes: 1),
          ),
          isTrue,
        );
      });

      test('leases for different sessions do not block each other', () async {
        final secondTab = IndexedDbEventQueue(
          token: token,
          logger: MixpanelLogger(LogLevel.none),
        );
        await secondTab.initialize();
        addTearDown(secondTab.dispose);

        expect(
          await storage.acquireUploadLease(
            ownerId: 'tab-1',
            sessionId: 'session-a',
            ttl: const Duration(minutes: 1),
          ),
          isTrue,
        );
        expect(
          await secondTab.acquireUploadLease(
            ownerId: 'tab-2',
            sessionId: 'session-b',
            ttl: const Duration(minutes: 1),
          ),
          isTrue,
        );
      });

      test(
        'expired lease can be taken over by another queue instance',
        () async {
          final secondTab = IndexedDbEventQueue(
            token: token,
            logger: MixpanelLogger(LogLevel.none),
          );
          await secondTab.initialize();
          addTearDown(secondTab.dispose);

          expect(
            await storage.acquireUploadLease(
              ownerId: 'stale-tab',
              sessionId: 'shared-session',
              ttl: Duration.zero,
            ),
            isTrue,
          );
          expect(
            await secondTab.acquireUploadLease(
              ownerId: 'replacement-tab',
              sessionId: 'shared-session',
              ttl: const Duration(minutes: 1),
            ),
            isTrue,
          );
        },
      );
    });

    test('enforces quota across concurrently open tabs', () async {
      final quotaToken = 'cross-tab-quota';
      final firstTab = IndexedDbEventQueue(
        token: quotaToken,
        quotaMB: 1,
        logger: MixpanelLogger(LogLevel.none),
      );
      final secondTab = IndexedDbEventQueue(
        token: quotaToken,
        quotaMB: 1,
        logger: MixpanelLogger(LogLevel.none),
      );
      await firstTab.initialize();
      await secondTab.initialize();
      addTearDown(firstTab.dispose);
      addTearDown(secondTab.dispose);
      addTearDown(() => _deleteDatabase(_dbNameForToken(quotaToken)));

      SessionReplayEvent screenshot(int timestamp) => SessionReplayEvent(
        sessionId: 'session1',
        distinctId: 'user1',
        timestamp: DateTime.fromMillisecondsSinceEpoch(timestamp, isUtc: true),
        type: EventType.screenshot,
        payload: ScreenshotPayload(imageData: Uint8List(600000)),
      );

      await firstTab.add(screenshot(100));
      await secondTab.add(screenshot(200));

      final stored = await firstTab.fetchBatch(
        sessionId: 'session1',
        distinctId: 'user1',
        maxBytes: 5000000,
        maxCount: 100,
      );
      expect(stored, hasLength(1));
      expect(stored.single.timestamp.millisecondsSinceEpoch, 100);
    });

    test('persists events and metadata after closing and reopening', () async {
      const reopenToken = 'reopen-persistence';
      final first = IndexedDbEventQueue(
        token: reopenToken,
        logger: MixpanelLogger(LogLevel.none),
      );
      await first.initialize();
      await first.createSessionMetadata(
        Session(
          id: 'session1',
          startTime: DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
          status: SessionStatus.active,
        ),
      );
      await first.updateSequenceNumber('session1', 3);
      await first.add(
        SessionReplayEvent(
          sessionId: 'session1',
          distinctId: 'user1',
          timestamp: DateTime.fromMillisecondsSinceEpoch(2000, isUtc: true),
          type: EventType.screenshot,
          payload: ScreenshotPayload(
            imageData: Uint8List.fromList(<int>[1, 2, 3]),
          ),
        ),
      );
      await first.dispose();

      final reopened = IndexedDbEventQueue(
        token: reopenToken,
        logger: MixpanelLogger(LogLevel.none),
      );
      await reopened.initialize();
      addTearDown(reopened.dispose);
      addTearDown(() => _deleteDatabase(_dbNameForToken(reopenToken)));

      expect(await reopened.getLastSequenceNumber('session1'), 3);
      expect(
        (await reopened.getSessionMetadata(
          'session1',
        ))?.startTime.millisecondsSinceEpoch,
        1000,
      );
      final batch = await reopened.fetchBatch(
        sessionId: 'session1',
        distinctId: 'user1',
        maxBytes: 5000000,
        maxCount: 1,
      );
      expect(batch, hasLength(1));
      expect((batch.single.payload as ScreenshotPayload).imageData, <int>[
        1,
        2,
        3,
      ]);
    });

    test(
      'atomically removes an uploaded batch and advances its sequence',
      () async {
        const sessionId = 'atomic-session';
        await storage.createSessionMetadata(
          Session(
            id: sessionId,
            startTime: DateTime.utc(2025),
            status: SessionStatus.active,
          ),
        );
        await storage.add(
          SessionReplayEvent(
            sessionId: sessionId,
            distinctId: 'user-1',
            timestamp: DateTime.utc(2025),
            type: EventType.interaction,
            payload: InteractionPayload(interactionType: 1, x: 10, y: 20),
          ),
        );
        final batch = await storage.fetchBatch(
          sessionId: sessionId,
          distinctId: 'user-1',
          maxBytes: 1024,
          maxCount: 10,
        );

        await storage.commitUploadedBatch(
          events: batch,
          sessionId: sessionId,
          sequenceNumber: 4,
        );

        expect(await storage.fetchOldestHeader(), isNull);
        expect(await storage.getLastSequenceNumber(sessionId), 4);
      },
    );

    test('a stale commit never moves the sequence number backwards', () async {
      // GIVEN a session another tab already advanced to sequence 5
      const sessionId = 'stale-commit-session';
      await storage.createSessionMetadata(
        Session(
          id: sessionId,
          startTime: DateTime.utc(2025),
          status: SessionStatus.active,
        ),
      );
      await storage.add(
        SessionReplayEvent(
          sessionId: sessionId,
          distinctId: 'user-1',
          timestamp: DateTime.utc(2025),
          type: EventType.interaction,
          payload: InteractionPayload(interactionType: 1, x: 10, y: 20),
        ),
      );
      final batch = await storage.fetchBatch(
        sessionId: sessionId,
        distinctId: 'user-1',
        maxBytes: 1024,
        maxCount: 10,
      );
      await storage.updateSequenceNumber(sessionId, 5);

      // WHEN a tab whose lease expired commits an older sequence number
      await storage.commitUploadedBatch(
        events: batch,
        sessionId: sessionId,
        sequenceNumber: 4,
      );

      // THEN the batch is removed but the newer sequence number is kept
      expect(await storage.fetchOldestHeader(), isNull);
      expect(await storage.getLastSequenceNumber(sessionId), 5);
    });

    test(
      'removes an uploaded batch when session metadata is missing',
      () async {
        // GIVEN queued events whose session metadata is missing
        await storage.add(
          SessionReplayEvent(
            sessionId: 'missing-metadata',
            distinctId: 'user-1',
            timestamp: DateTime.utc(2025),
            type: EventType.interaction,
            payload: InteractionPayload(interactionType: 1, x: 10, y: 20),
          ),
        );
        final batch = await storage.fetchBatch(
          sessionId: 'missing-metadata',
          distinctId: 'user-1',
          maxBytes: 1024,
          maxCount: 10,
        );

        // WHEN the server has accepted the batch
        await storage.commitUploadedBatch(
          events: batch,
          sessionId: 'missing-metadata',
          sequenceNumber: 4,
        );

        // THEN accepted events cannot be selected for another upload
        expect(await storage.fetchOldestHeader(), isNull);
        expect(await storage.getLastSequenceNumber('missing-metadata'), -1);
      },
    );

    test(
      'prunes expired events and only unreferenced old session metadata',
      () async {
        final cutoff = DateTime.utc(2026, 1, 10);
        final expiredSession = Session(
          id: 'expired-session',
          startTime: DateTime.utc(2026, 1, 1),
          status: SessionStatus.ended,
        );
        final activeSession = Session(
          id: 'active-session',
          startTime: DateTime.utc(2026, 1, 1),
          status: SessionStatus.active,
        );
        await storage.createSessionMetadata(expiredSession);
        await storage.createSessionMetadata(activeSession);

        for (final event in <SessionReplayEvent>[
          SessionReplayEvent(
            sessionId: expiredSession.id,
            distinctId: 'user-1',
            timestamp: DateTime.utc(2026, 1, 2),
            type: EventType.screenshot,
            payload: ScreenshotPayload(imageData: Uint8List(1024)),
          ),
          SessionReplayEvent(
            sessionId: activeSession.id,
            distinctId: 'user-1',
            timestamp: DateTime.utc(2026, 1, 3),
            type: EventType.interaction,
            payload: InteractionPayload(interactionType: 1, x: 1, y: 2),
          ),
          SessionReplayEvent(
            sessionId: activeSession.id,
            distinctId: 'user-1',
            timestamp: DateTime.utc(2026, 1, 11),
            type: EventType.interaction,
            payload: InteractionPayload(interactionType: 2, x: 3, y: 4),
          ),
        ]) {
          await storage.add(event);
        }

        final result = await storage.pruneExpiredData(cutoff);

        expect(result.removedEvents, 2);
        expect(result.removedSessions, 1);
        expect(await storage.getSessionMetadata(expiredSession.id), isNull);
        expect(await storage.getSessionMetadata(activeSession.id), isNotNull);
        final remaining = await storage.fetchBatch(
          sessionId: activeSession.id,
          distinctId: 'user-1',
          maxBytes: 1024,
          maxCount: 10,
        );
        expect(remaining, hasLength(1));
        expect(remaining.single.timestamp, DateTime.utc(2026, 1, 11));
      },
    );

    runQuotaEnforcementTests(() async {
      final quotaToken = 'test-token-quota';
      final quotaStorage = IndexedDbEventQueue(
        token: quotaToken,
        quotaMB: 1,
        logger: MixpanelLogger(LogLevel.none),
      );
      await quotaStorage.initialize();
      addTearDown(() => _deleteDatabase(_dbNameForToken(quotaToken)));
      return quotaStorage;
    });
  });

  group('Connection recovery', () {
    const token = 'connection-recovery';
    late IndexedDbEventQueue storage;

    SessionReplayEvent interaction(int timestampMs) => SessionReplayEvent(
      sessionId: 'session-1',
      distinctId: 'user-1',
      timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMs, isUtc: true),
      type: EventType.interaction,
      payload: InteractionPayload(interactionType: 1, x: 0, y: 0),
    );

    setUp(() async {
      await _deleteDatabase(_dbNameForToken(token));
      storage = IndexedDbEventQueue(
        token: token,
        logger: MixpanelLogger(LogLevel.none),
      );
      await storage.initialize();
    });

    tearDown(() async {
      await storage.dispose();
      await _deleteDatabase(_dbNameForToken(token));
    });

    test('reopens after another tab deletes the database', () async {
      // GIVEN a queue whose database another tab deletes, which closes this
      // tab's connection through versionchange
      await storage.add(interaction(100));
      await _deleteDatabase(_dbNameForToken(token));

      // WHEN the next event is queued
      await storage.add(interaction(200));

      // THEN the connection is reopened on a fresh database and keeps working
      final oldest = await storage.fetchOldestHeader();
      expect(oldest?.timestamp.millisecondsSinceEpoch, 200);
    });

    test('fails operations while a newer schema is installed', () async {
      // GIVEN another tab upgrades the database past this SDK's schema
      final upgraded = Completer<void>();
      final request = web.window.indexedDB.open(_dbNameForToken(token), 99);
      request.onsuccess = (web.Event event) {
        ((event.target as web.IDBRequest).result as web.IDBDatabase).close();
        upgraded.complete();
      }.toJS;
      await upgraded.future;

      // WHEN events are queued, THEN each fails with a StateError rather
      // than a null-connection crash, so the recorder can drop them
      await expectLater(storage.add(interaction(100)), throwsStateError);
      await expectLater(storage.add(interaction(200)), throwsStateError);
    });
  });
}
