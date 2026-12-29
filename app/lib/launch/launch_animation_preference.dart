import 'package:shared_preferences/shared_preferences.dart';

/// Read by startup before it requests the native launch frame. The choice is
/// independent of the custom artwork so toggling it never discards that artwork.
abstract final class LaunchAnimationPreference {
  static const key = 'launch_animation_enabled';

  static Future<bool> load() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(key) ?? true;
    } on Object {
      return true;
    }
  }

  static Future<bool> save(bool enabled) async => (await SharedPreferences.getInstance()).setBool(key, enabled);
}
