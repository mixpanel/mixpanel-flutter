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
  late Map<Object?, Object?> initConfig;
  late List<Object?> configUpdates;

  setUp(() {
    initConfig = {};
    configUpdates = [];
    previousMixpanel = globalContext.getProperty<JSAny?>('mixpanel'.toJS);
    final sdk = JSObject();
    sdk.setProperty(
        'init'.toJS,
        ((JSString token, JSObject config) {
          // Read only `ip`: the config also holds functions, which don't dartify.
          initConfig = {
            if (config.has('ip'))
              'ip': config.getProperty<JSAny?>('ip'.toJS).dartify(),
          };
        }).toJS);
    sdk.setProperty(
        'set_config'.toJS,
        ((JSAny? config) {
          configUpdates.add(config.dartify());
        }).toJS);
    sdk.setProperty('track'.toJS, ((JSAny? name, JSAny? properties) {}).toJS);
    globalContext.setProperty('mixpanel'.toJS, sdk);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            channel, MixpanelFlutterPlugin().handleMethodCall);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    globalContext.setProperty('mixpanel'.toJS, previousMixpanel);
  });

  test('should set ip when init gets useIpAddressForGeolocation', () async {
    await Mixpanel.init('token',
        trackAutomaticEvents: false, useIpAddressForGeolocation: false);

    expect(initConfig, {'ip': false});
  });

  test('should leave ip unset when init gets no useIpAddressForGeolocation', () async {
    await Mixpanel.init('token', trackAutomaticEvents: false);

    expect(initConfig, isEmpty);
  });

  test('should update ip when setUseIpAddressForGeolocation is called', () async {
    final mixpanel = await Mixpanel.init('token', trackAutomaticEvents: false);

    mixpanel.setUseIpAddressForGeolocation(false);
    await pumpEventQueue();

    expect(configUpdates, [
      {'ip': false}
    ]);
  });
}
