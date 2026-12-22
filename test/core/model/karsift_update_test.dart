import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/model/environment.dart';

void main() {
  if (const bool.fromEnvironment('karsift')) {
    test('Karšift builds disable the upstream updater for every release channel', () {
      for (final release in Release.values) {
        expect(release.allowCustomUpdateChecker, isFalse, reason: release.key);
      }
    });
  } else {
    test('standard general builds retain the upstream updater', () {
      expect(Release.general.allowCustomUpdateChecker, isTrue);
    });
  }
}
