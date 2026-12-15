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

  test('a later stop replaces the earlier marker', () {
    // GIVEN a stopped replay
    final marker = WebStoppedReplayMarker('token-a');
    marker.mark('replay-1');

    // WHEN a new replay is started and later stopped
    marker.mark('replay-2');

    // THEN the newest stopped replay is the one recorded
    expect(marker.isStopped('replay-2'), isTrue);
  });
}
