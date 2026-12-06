import 'package:ermchat/composer/autocomplete_revert.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

TextEditingValue _value(String text, int offset) => TextEditingValue(
  text: text,
  selection: TextSelection.collapsed(offset: offset),
);

void main() {
  group('AutocompleteRevertFormatter', () {
    test('an unrelated edit clears the mark so it cannot fire later', () {
      final formatter = AutocompleteRevertFormatter()
        ..markReplaced(start: 0, original: 'Kapp', replacement: 'Kappa ');
      final inserted = formatter.formatEditUpdate(
        _value('Kappa ', 6),
        _value('KappX ', 5),
      );
      expect(inserted.text, 'KappX ');

      final later = formatter.formatEditUpdate(
        _value('KappX ', 6),
        _value('KappX', 5),
      );
      expect(later.text, 'KappX');
    });
  });
}
