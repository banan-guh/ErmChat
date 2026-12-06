import 'package:ermchat/util/layout_density.dart';
import 'package:ermchat/util/prefs.dart';
import 'package:ermchat/util/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('layoutDensity pref', () {
    test('unknown stored value falls back to auto', () async {
      SharedPreferences.setMockInitialValues({'layout_density': 'huge'});
      await Prefs.load();
      expect(Settings.layoutDensity.value, LayoutDensity.auto);
    });
  });
}
