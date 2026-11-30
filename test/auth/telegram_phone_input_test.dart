import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/settings/telegram_settings.dart';

void main() {
  test('normalizes pasted international phone numbers', () {
    expect(normalizeTelegramPhone(' +49 (151) 123-456 '), '+49151123456');
    expect(normalizeTelegramPhone('0049 151 123456'), '+49151123456');
    expect(normalizeTelegramPhone('0151 123456'), '0151123456');
    expect(normalizeTelegramPhone('+99966 12345'), '+9996612345');
  });
}
