import 'package:mixpanel_flutter/mixpanel_flutter.dart';

class MixpanelManager {
  static Mixpanel? _instance;

  static Future<Mixpanel> init() async {
    if (_instance == null) {
      _instance = await Mixpanel.init("YOUR_PROJECT_TOKEN",
          optOutTrackingDefault: false,
          trackAutomaticEvents: true,
          // Don't derive the user's location from their IP address.
          useIpAddressForGeolocation: false,
          featureFlags: FeatureFlagsConfig(enabled: true),
          autocaptureOptions: const AutocaptureOptions(
            clickOptions: ClickOptions(),
            rageClickOptions: RageClickOptions(),
            deadClickOptions: DeadClickOptions(),
          ));
      _instance?.setLoggingEnabled(true);
    }
    return _instance!;
  }
}
