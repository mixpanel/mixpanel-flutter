@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:mixpanel_flutter_session_replay/src/internal/session/web_stopped_replay_marker.dart';
import 'package:web/web.dart' as web;

void main() {
  setUp(() => web.window.sessionStorage.clear());
  tearDown(() => web.window.sessionStorage.clear());

  test('reports a marked replay as stopped', () {
    // GIVEN a marker for a token
    final marker = WebStoppedReplayMarker('token-a');

    // WHEN a replay is marked
    marker.mark('replay-1');

    // THEN that replay reads as stopped, even from a fresh instance as after
    // a reload, and other replays do not
    expect(marker.isStopped('replay-1'), isTrue);
    expect(WebStoppedReplayMarker('token-a').isStopped('replay-1'), isTrue);
    expect(marker.isStopped('replay-2'), isFalse);
  });

  test('keeps markers separate per token', () {
    // WHEN a replay is marked for one token
    WebStoppedReplayMarker('token-a').mark('replay-1');

    // THEN another token is unaffected
    expect(WebStoppedReplayMarker('token-b').isStopped('replay-1'), isFalse);
  });

  test('a later stop keeps earlier stopped replays', () {
    // GIVEN a stopped replay
    final marker = WebStoppedReplayMarker('token-a');
    marker.mark('replay-1');

    // WHEN a new replay is started and later stopped
    marker.mark('replay-2');

    // THEN both replays read as stopped
    expect(marker.isStopped('replay-1'), isTrue);
    expect(marker.isStopped('replay-2'), isTrue);
  });

  test('clear removes only the confirmed replay', () {
    // GIVEN two stopped replays
    final marker = WebStoppedReplayMarker('token-a');
    marker.mark('replay-1');
    marker.mark('replay-2');

    // WHEN the first one's expiry is confirmed
    marker.clear('replay-1');

    // THEN only the second still reads as stopped
    expect(marker.isStopped('replay-1'), isFalse);
    expect(marker.isStopped('replay-2'), isTrue);

    // AND clearing the last entry removes the record
    marker.clear('replay-2');
    expect(web.window.sessionStorage.getItem('mp_sr_stopped_token-a'), isNull);
  });

  test('a full list removes the stored tab ID instead of dropping entries', () {
    // GIVEN a stored tab ID and a full list of unconfirmed stops
    web.window.sessionStorage.setItem('mp_sr_tab_token-a', 'tab-1');
    final marker = WebStoppedReplayMarker('token-a');
    for (var i = 0; i < WebStoppedReplayMarker.maxEntries; i++) {
      marker.mark('replay-$i');
    }
    expect(web.window.sessionStorage.getItem('mp_sr_tab_token-a'), 'tab-1');
    expect(marker.isStopped('replay-0'), isTrue);

    // WHEN one more replay is stopped
    marker.mark('replay-next');

    // THEN the tab ID is gone, so the next load offers none of them, and the
    // new stop is recorded
    expect(web.window.sessionStorage.getItem('mp_sr_tab_token-a'), isNull);
    expect(marker.isStopped('replay-next'), isTrue);
  });

  test('reads a single plain ID stored by an earlier version', () {
    web.window.sessionStorage.setItem('mp_sr_stopped_token-a', 'replay-1');

    expect(WebStoppedReplayMarker('token-a').isStopped('replay-1'), isTrue);
  });

  test('removes the stored tab ID when the stop cannot be recorded', () {
    // GIVEN a stored tab ID and a full sessionStorage
    web.window.sessionStorage.setItem('mp_sr_tab_token-a', 'tab-1');
    // Fill the remaining space, halving the chunk size after each refusal.
    var size = 1024 * 1024;
    var n = 0;
    while (size > 0 && n < 10000) {
      try {
        web.window.sessionStorage.setItem('f${n++}', 'x' * size);
      } catch (_) {
        size ~/= 2;
      }
    }

    // WHEN a stop is recorded
    final marker = WebStoppedReplayMarker('token-a');
    expect(
      () => marker.mark('replay-with-a-long-identifier-' * 20),
      throwsA(anything),
    );

    // THEN the tab ID is gone, so the next load starts with a new one
    expect(web.window.sessionStorage.getItem('mp_sr_tab_token-a'), isNull);
  });
}
