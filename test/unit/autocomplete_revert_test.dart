import 'package:ermchat/composer/autocomplete_revert.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

TextEditingValue _value(String text, int offset) => TextEditingValue(
  text: text,
  selection: TextSelection.collapsed(offset: offset),
);

void main() {
  group('AutocompleteRevertFormatter', () {
    test('restores the typed token on a single backspace after the region', () {
      final cases = [
        ('Kappa ', 'Kappa ', 6, 'Kappa', 5, 'Kapp'),
        ('Kappa', 'Kappa world', 5, 'Kapp world', 4, 'Kapp world'),
      ];
      for (final (replacement, oldText, oldAt, newText, newAt, want) in cases) {
        final formatter = AutocompleteRevertFormatter()
          ..markReplaced(start: 0, original: 'Kapp', replacement: replacement);
        final result = formatter.formatEditUpdate(
          _value(oldText, oldAt),
          _value(newText, newAt),
        );
        expect(result.text, want, reason: oldText);
        expect(result.selection.baseOffset, 4);
      }
    });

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
