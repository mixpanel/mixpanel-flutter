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
  late JSObject? initConfig;
  late List<Object?> registered;

  setUp(() {
    final plugin = MixpanelFlutterPlugin();
    initConfig = null;
    registered = [];
    previousMixpanel = globalContext.getProperty<JSAny?>('mixpanel'.toJS);
    final sdk = <String, Object?>{}.jsify() as JSObject;
    sdk.setProperty(
      'init'.toJS,
      ((JSString token, JSObject config) {
        initConfig = config;
      }).toJS,
    );
    sdk.setProperty(
      'register'.toJS,
      ((JSAny? properties, [JSAny? options]) {
        registered.add(properties?.dartify());
      }).toJS,
    );
    globalContext.setProperty('mixpanel'.toJS, sdk);
    // The mock channel hands every call to the real web plugin, so the
    // public API drives the same plugin code an app would reach.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, plugin.handleMethodCall);
  });

  /// Reads one option from the config object mixpanel-js received.
  Object? option(String key) =>
      initConfig?.getProperty<JSAny?>(key.toJS)?.dartify();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    globalContext.setProperty('mixpanel'.toJS, previousMixpanel);
  });

  test('should pass the opt-out default to the JS init config', () async {
    // WHEN the app initializes with tracking off by default.
    await Mixpanel.init(
      'test-token',
      trackAutomaticEvents: false,
      optOutTrackingDefault: true,
    );

    // THEN mixpanel-js starts opted out.
    expect(option('opt_out_tracking_by_default'), true);
  });

  test('should leave the JS default alone when the opt-out default is false',
      () async {
    // WHEN the app initializes with the default arguments.
    await Mixpanel.init('test-token', trackAutomaticEvents: false);

    // THEN the option is not set, so mixpanel-js keeps its own default.
    expect(initConfig, isNotNull);
    expect(initConfig!.has('opt_out_tracking_by_default'), isFalse);
  });

  test('should let an explicit config value take precedence', () async {
    // WHEN the app passes the JS option directly in config.
    await Mixpanel.init(
      'test-token',
      trackAutomaticEvents: false,
      optOutTrackingDefault: true,
      config: {'opt_out_tracking_by_default': false},
    );

    // THEN the explicit config value is used.
    expect(option('opt_out_tracking_by_default'), false);
  });

  test('should register super properties passed to init', () async {
    // WHEN the app initializes with super properties.
    await Mixpanel.init(
      'test-token',
      trackAutomaticEvents: false,
      superProperties: {'plan': 'pro'},
    );

    // THEN they are registered after init.
    expect(registered, [
      {'plan': 'pro'}
    ]);
  });

  test('should not register anything when no super properties are passed',
      () async {
    // WHEN the app initializes without super properties.
    await Mixpanel.init('test-token', trackAutomaticEvents: false);

    // THEN no registration happens.
    expect(registered, isEmpty);
  });
}
