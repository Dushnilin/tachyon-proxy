/// Исключение, выбрасываемое при явной отмене фоновой сетевой операции.
class OperationCancelledException implements Exception {
  const OperationCancelledException([this.message = 'операция отменена']);

  final String message;

  @override
  String toString() => message;
}

/// Токен кооперативной отмены для долгих сетевых операций и загрузок.
class CancellationToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  /// Регистрирует обработчик отмены. Если токен уже отменён, вызывает его сразу.
  void onCancel(void Function() callback) {
    if (_cancelled) {
      try {
        callback();
      } catch (_) {}
      return;
    }
    _listeners.add(callback);
  }

  /// Удаляет ранее зарегистрированный обработчик.
  void removeListener(void Function() callback) {
    _listeners.remove(callback);
  }

  /// Переводит токен в отменённое состояние и уведомляет подписчиков.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final callback in callbacks) {
      try {
        callback();
      } catch (_) {}
    }
  }

  /// Прерывает выполнение операции, если она была отменена.
  void throwIfCancelled() {
    if (_cancelled) {
      throw const OperationCancelledException();
    }
  }
}
