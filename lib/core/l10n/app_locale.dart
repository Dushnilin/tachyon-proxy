import 'package:flutter/foundation.dart';

/// Лёгкая локализация RU / EN без внешних зависимостей.
class AppLocale {
  AppLocale._();

  static final ValueNotifier<String> localeNotifier = ValueNotifier<String>('ru');

  static String get current => localeNotifier.value;
  static bool get isEn => localeNotifier.value == 'en';

  static void setLocale(String code) {
    final norm = code.trim().toLowerCase() == 'en' ? 'en' : 'ru';
    if (localeNotifier.value != norm) {
      localeNotifier.value = norm;
    }
  }

  static String tr(String ru, String en) => isEn ? en : ru;
}
