@TestOn('browser')

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mixpanel_flutter/mixpanel_flutter.dart';
import 'package:mixpanel_flutter/mixpanel_flutter_web.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('mixpanel_flutter');
  late JSAny? previousMixpanel;

  setUp(() {
    previousMixpanel = globalContext.getProperty<JSAny?>('mixpanel'.toJS);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            channel, MixpanelFlutterPlugin().handleMethodCall);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    globalContext.setProperty('mixpanel'.toJS, previousMixpanel);
  });

  Future<void> expectCallsIgnored(Mixpanel mixpanel) async {
    await mixpanel.track('event');
    await mixpanel.identify('user');
    expect(await mixpanel.hasOptedOutTracking(), isNull);
    expect(await mixpanel.getFeatureFlags().areFlagsReady(), isFalse);
    expect(await mixpanel.getFeatureFlags().isEnabled('flag', true), isTrue);
    await mixpanel.getFeatureFlags().updateContext({'plan': 'pro'});
  }

  // Their result would be wrong if they were ignored, so they throw instead.
  Future<void> expectResultCallsThrow(Mixpanel mixpanel) async {
    await expectLater(
        mixpanel.getDistinctId(), throwsA(isA<PlatformException>()));
    await expectLater(mixpanel.getFeatureFlags().loadFlags(),
        throwsA(isA<PlatformException>()));
  }

  test('should complete init and ignore calls when mixpanel.js is blocked',
      () async {
    globalContext.setProperty('mixpanel'.toJS, null);

    final mixpanel = await Mixpanel.init('token', trackAutomaticEvents: false);

    await expectCallsIgnored(mixpanel);
    await expectResultCallsThrow(mixpanel);
  });

  test('should ignore calls when made before init', () async {
    // Before init, the snippet only defines `init`.
    final snippet = JSObject();
    snippet.setProperty('init'.toJS, ((JSAny? token, JSAny? config) {}).toJS);
    globalContext.setProperty('mixpanel'.toJS, snippet);

    final mixpanel = Mixpanel('token');
    await expectCallsIgnored(mixpanel);
    await expectResultCallsThrow(mixpanel);
  });

  test('should queue track in the snippet when the full library is loading',
      () async {
    final tracked = <String>[];
    final snippet = JSObject();
    snippet.setProperty('init'.toJS, ((JSAny? token, JSAny? config) {}).toJS);
    snippet.setProperty(
        'track'.toJS,
        ((JSString name, JSAny? properties) {
          tracked.add(name.toDart);
        }).toJS);
    globalContext.setProperty('mixpanel'.toJS, snippet);

    final mixpanel = await Mixpanel.init('token', trackAutomaticEvents: false);
    await mixpanel.track('event');

    expect(tracked, ['event']);
    expect(await mixpanel.getFeatureFlags().areFlagsReady(), isFalse);
    await expectResultCallsThrow(mixpanel);
    await expectLater(mixpanel.getFeatureFlags().updateContext({'plan': 'pro'}),
        throwsA(isA<PlatformException>()));
  });
}
