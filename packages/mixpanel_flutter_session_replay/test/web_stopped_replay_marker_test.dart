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

  test('keeps the most recent stopped replays up to the limit', () {
    final marker = WebStoppedReplayMarker('token-a');
    final total = WebStoppedReplayMarker.maxEntries + 5;
    for (var i = 0; i < total; i++) {
      marker.mark('replay-$i');
    }

    expect(marker.isStopped('replay-0'), isFalse);
    expect(marker.isStopped('replay-${total - 1}'), isTrue);
    expect(
      marker.isStopped('replay-${total - WebStoppedReplayMarker.maxEntries}'),
      isTrue,
    );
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
