import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'cancellation_token.dart';
import 'core_bridge.dart';

typedef DeltaApplier = Future<Uint8List?> Function(Uint8List base, Uint8List patch);

/// Каталог списков правил `tachyon-lists`.
///
/// Файлы лежат в репозитории и разложены по форматам: приложению нужен `.trs`
/// — родной формат ядра. Каталог `catalog.json` содержит описание списков,
/// рекомендованное действие и контрольную сумму.
class ListsRepository {
  ListsRepository({
    required this.directory,
    HttpClient? client,
    this.baseUrl = repoRoot,
    this.deltaApplier,
  })  : _client = client ?? HttpClient(),
        _hasCustomClient = client != null;

  static const repoRoot = 'https://raw.githubusercontent.com/Dushnilin/tachyon-lists/main';
  static const catalogUrl = '$repoRoot/release/catalog.json';

  /// Приватный каталог приложения: сюда кладутся скачанные списки.
  final String directory;

  /// Базовый URL корня `tachyon-lists`.
  final String baseUrl;

  /// Опциональный обработчик бинарных TDLT-патчей (для тестов и мостов).
  final DeltaApplier? deltaApplier;

  final HttpClient _client;
  final bool _hasCustomClient;

  /// Каталог списков, полученный с сервера.
  ListsCatalog? _catalog;

  /// Загруженный каталог.
  ListsCatalog? get catalog => _catalog;

  /// Каталог списков: описание, группа и рекомендованное действие.
  List<ListsEntry> get entries => _catalog?.entries ?? const [];

  /// Проверяет, слушает ли локальный mixed-прокси ядра (127.0.0.1:2080).
  Future<bool> _isLocalProxyAlive() async {
    try {
      final s = await Socket.connect(
        '127.0.0.1',
        2080,
        timeout: const Duration(milliseconds: 220),
      );
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Выполняет GET-запрос сначала через активный локальный туннель (`127.0.0.1:2080`),
  /// а при его отсутствии или сбое — напрямую.
  Future<List<int>> _getBytesWithTunnelFallback(
    Uri uri, {
    Duration timeout = const Duration(seconds: 30),
    CancellationToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
    if (_hasCustomClient) {
      final request = await _client.getUrl(uri).timeout(timeout);
      cancelToken?.throwIfCancelled();
      final response = await request.close().timeout(timeout);
      cancelToken?.throwIfCancelled();
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        cancelToken?.throwIfCancelled();
        bytes.addAll(chunk);
      }
      return bytes;
    }

    final useProxy = await _isLocalProxyAlive();
    cancelToken?.throwIfCancelled();
    final modes = useProxy ? const [true, false] : const [false];
    Object? lastError;

    for (final viaProxy in modes) {
      cancelToken?.throwIfCancelled();
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10)
        ..idleTimeout = const Duration(seconds: 5);
      if (viaProxy) {
        client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
      } else {
        client.findProxy = null;
      }
      void abortClient() {
        try {
          client.close(force: true);
        } catch (_) {}
      }

      cancelToken?.onCancel(abortClient);
      try {
        final request = await client.getUrl(uri).timeout(timeout);
        cancelToken?.throwIfCancelled();
        final response = await request.close().timeout(timeout);
        cancelToken?.throwIfCancelled();
        if (response.statusCode != 200) {
          await response.drain<void>();
          lastError = HttpException('HTTP ${response.statusCode}');
          continue;
        }
        final bytes = <int>[];
        await for (final chunk in response.timeout(timeout)) {
          cancelToken?.throwIfCancelled();
          bytes.addAll(chunk);
        }
        if (bytes.isNotEmpty) {
          return bytes;
        }
      } on OperationCancelledException {
        rethrow;
      } catch (e) {
        if (cancelToken?.isCancelled == true) {
          throw const OperationCancelledException();
        }
        lastError = e;
      } finally {
        cancelToken?.removeListener(abortClient);
        client.close(force: true);
      }
    }
    cancelToken?.throwIfCancelled();
    throw lastError ?? const HttpException('не удалось загрузить ресурс');
  }

  /// Скачивает каталог. Ошибка не критична: приложение работает и без него.
  Future<ListsCatalog> refreshCatalog({CancellationToken? cancelToken}) async {
    cancelToken?.throwIfCancelled();
    final targetUrl = baseUrl == repoRoot ? catalogUrl : '$baseUrl/release/catalog.json';
    final bytes = await _getBytesWithTunnelFallback(
      Uri.parse(targetUrl),
      timeout: const Duration(seconds: 20),
      cancelToken: cancelToken,
    );
    cancelToken?.throwIfCancelled();
    final body = utf8.decode(bytes, allowMalformed: true);
    _catalog = ListsCatalog.fromJson(jsonDecode(body) as Map<String, dynamic>);
    return _catalog!;
  }

  /// Путь, куда кладётся список с данным идентификатором.
  String pathFor(String id) => '$directory/lists/$id.trs';

  /// Скачивает список в формате `.trs` (с инкрементальной TDLT-дельтой при наличии локальной базы).
  ///
  /// Возвращает путь к файлу или текст ошибки.
  Future<String> download(String id, {CancellationToken? cancelToken}) async {
    cancelToken?.throwIfCancelled();
    final listsDir = Directory('$directory/lists');
    if (!await listsDir.exists()) {
      await listsDir.create(recursive: true);
    }

    final entry = _catalog?.entryById(id);
    final file = File(pathFor(id));

    // Пробуем инкрементальное обновление `.trs.delta`, если локальный `.trs` уже существует.
    if (entry != null && await file.exists()) {
      final deltaAppliedPath = await _tryApplyDelta(file, entry, cancelToken: cancelToken);
      if (deltaAppliedPath != null) {
        return deltaAppliedPath;
      }
    }
    cancelToken?.throwIfCancelled();

    // Полное скачивание `.trs` (основной путь и автоматический fallback при несовпадении дельты).
    final relative = (entry != null && entry.trsPath.isNotEmpty)
        ? entry.trsPath
        : 'release/tachyon/$id.trs';
    final url = '$baseUrl/$relative';
    final List<int> bytes;
    try {
      bytes = await _getBytesWithTunnelFallback(
        Uri.parse(url),
        timeout: const Duration(seconds: 45),
        cancelToken: cancelToken,
      );
    } on OperationCancelledException {
      rethrow;
    } on HttpException catch (e) {
      return 'список недоступен: ${e.message}';
    } catch (e) {
      return 'список недоступен: $e';
    }
    cancelToken?.throwIfCancelled();
    if (bytes.length < 4) {
      return 'файл пустой';
    }
    // Формат `.trs` начинается с сигнатуры TSRS: это дешёвая проверка, что
    // скачалось именно то, а не HTML-страница с ошибкой.
    final signature = String.fromCharCodes(bytes.take(4));
    if (signature != 'TSRS') {
      return 'файл не похож на список правил';
    }

    // Контрольная сумма сверяется до записи: повреждённый или подменённый
    // список ядру не отдаём.
    final expected = entry?.sha256Trs ?? '';
    if (expected.isNotEmpty) {
      final actual = sha256.convert(bytes).toString();
      if (actual != expected.toLowerCase()) {
        return 'контрольная сумма не совпала: ожидали $expected, получили $actual';
      }
    }

    // Файл подменяется целиком: сначала рядом пишется временный, затем
    // он переименовывается. Прерванная загрузка не портит рабочую версию.
    final temporary = File('${file.path}.part');
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename(file.path);
    return file.path;
  }

  /// Пытается применить `.trs.delta` к локальному `.trs`.
  /// Возвращает путь к файлу при успехе/актуальности либо `null` для fallback на полный `.trs`.
  Future<String?> _tryApplyDelta(
    File localFile,
    ListsEntry entry, {
    CancellationToken? cancelToken,
  }) async {
    try {
      cancelToken?.throwIfCancelled();
      final baseBytes = await localFile.readAsBytes();
      if (baseBytes.length < 4 || String.fromCharCodes(baseBytes.take(4)) != 'TSRS') {
        return null;
      }
      final localDigest = sha256.convert(baseBytes).toString().toLowerCase();
      final targetDigest = entry.sha256Trs.trim().toLowerCase();
      if (targetDigest.isNotEmpty && localDigest == targetDigest) {
        return localFile.path;
      }
      if (entry.trsDeltaPath.isEmpty || entry.baseSha256TrsDelta.isEmpty) {
        return null;
      }
      if (localDigest != entry.baseSha256TrsDelta.trim().toLowerCase()) {
        return null;
      }

      final patchBytes = await _getBytesWithTunnelFallback(
        Uri.parse('$baseUrl/${entry.trsDeltaPath}'),
        timeout: const Duration(seconds: 30),
        cancelToken: cancelToken,
      );
      cancelToken?.throwIfCancelled();
      if (patchBytes.length < 4 || String.fromCharCodes(patchBytes.take(4)) != 'TDLT') {
        return null;
      }
      final expectedPatchDigest = entry.sha256TrsDelta.trim().toLowerCase();
      if (expectedPatchDigest.isNotEmpty) {
        final actualPatchDigest = sha256.convert(patchBytes).toString().toLowerCase();
        if (actualPatchDigest != expectedPatchDigest) {
          return null;
        }
      }

      final applier = deltaApplier ?? CoreBridge.instance.applyDelta;
      final patched = await applier(
        Uint8List.fromList(baseBytes),
        Uint8List.fromList(patchBytes),
      );
      cancelToken?.throwIfCancelled();
      if (patched == null || patched.length < 4) {
        return null;
      }
      if (String.fromCharCodes(patched.take(4)) != 'TSRS') {
        return null;
      }
      if (targetDigest.isNotEmpty) {
        final patchedDigest = sha256.convert(patched).toString().toLowerCase();
        if (patchedDigest != targetDigest) {
          return null;
        }
      }

      final temporary = File('${localFile.path}.part');
      await temporary.writeAsBytes(patched, flush: true);
      await temporary.rename(localFile.path);
      return localFile.path;
    } on OperationCancelledException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  /// Размер скачанного файла; 0, если его нет.
  Future<int> sizeOf(String id) async {
    final file = File(pathFor(id));
    if (!await file.exists()) return 0;
    return file.length();
  }

  /// Закрывает HTTP-клиент.
  void close() => _client.close(force: true);
}

/// Каталог списков с сервера.
class ListsCatalog {
  const ListsCatalog({
    required this.generatedAt,
    required this.repository,
    required this.entries,
  });

  final String generatedAt;
  final String repository;
  final List<ListsEntry> entries;

  /// Список по идентификатору.
  ListsEntry? entryById(String id) {
    for (final entry in entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  /// Списки, сгруппированные по назначению, в порядке каталога.
  Map<String, List<ListsEntry>> get grouped {
    final groups = <String, List<ListsEntry>>{};
    for (final entry in entries) {
      groups.putIfAbsent(entry.group, () => []).add(entry);
    }
    return groups;
  }

  static ListsCatalog fromJson(Map<String, dynamic> json) {
    final entries = ((json['lists'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(ListsEntry.fromJson)
        .toList(growable: false);
    return ListsCatalog(
      generatedAt: (json['generated_at'] as String?) ?? '',
      repository: (json['repository'] as String?) ?? '',
      entries: entries,
    );
  }
}

/// Описание одного списка правил.
class ListsEntry {
  const ListsEntry({
    required this.id,
    required this.group,
    required this.kind,
    required this.title,
    required this.description,
    required this.recommendedAction,
    required this.domainCount,
    required this.subnetCount,
    this.trsPath = '',
    this.sha256Trs = '',
    this.sizeTrs = 0,
    this.trsDeltaPath = '',
    this.baseSha256TrsDelta = '',
    this.sha256TrsDelta = '',
    this.sizeTrsDelta = 0,
  });

  final String id;
  final String group;

  /// `domains`, `subnets` или `mixed`.
  final String kind;
  final String title;
  final String description;

  /// `proxy`, `direct` или `block`.
  final String recommendedAction;

  final int domainCount;
  final int subnetCount;

  /// Путь к файлу `.trs` относительно корня репозитория.
  final String trsPath;

  /// Ожидаемая SHA-256 файла `.trs`.
  final String sha256Trs;

  /// Размер файла `.trs` в байтах.
  final int sizeTrs;

  /// Путь к файлу бинарной дельты `.trs.delta` относительно корня репозитория.
  final String trsDeltaPath;

  /// Ожидаемая SHA-256 локальной базы `.trs`, от которой собрана дельта.
  final String baseSha256TrsDelta;

  /// Ожидаемая SHA-256 самого патча `.trs.delta`.
  final String sha256TrsDelta;

  /// Размер патча `.trs.delta` в байтах.
  final int sizeTrsDelta;

  /// Человеческое название группы.
  String get groupLabel => switch (group) {
        'ai' => 'ИИ-сервисы',
        'block' => 'Блокировки',
        'direct' => 'Напрямую',
        'gaming' => 'Игры',
        'infra' => 'Инфраструктура',
        'internal' => 'Внутренние',
        'media' => 'Медиа',
        'other' => 'Прочее',
        'regional' => 'Регион',
        'social' => 'Соцсети',
        'tech' => 'Технологии',
        _ => group,
      };

  /// Рекомендованное действие переводится в действие конфигурации.
  String get routeAction => switch (recommendedAction) {
        'direct' => 'direct',
        'block' => 'block',
        _ => 'proxy',
      };

  static ListsEntry fromJson(Map<String, dynamic> json) {
    final counts = (json['counts'] as Map<String, dynamic>?) ?? const {};
    final files = json['files'] as Map<String, dynamic>?;
    return ListsEntry(
      id: (json['id'] as String?) ?? '',
      group: (json['group'] as String?) ?? 'other',
      kind: (json['kind'] as String?) ?? 'domains',
      title: (json['title'] as String?) ?? '',
      description: (json['description'] as String?) ?? '',
      recommendedAction: (json['recommended_action'] as String?) ?? 'proxy',
      domainCount:
          ((counts['domain'] as num?)?.toInt() ?? 0) +
          ((counts['domain_suffix'] as num?)?.toInt() ?? 0),
      subnetCount:
          ((counts['ipv4_cidr'] as num?)?.toInt() ?? 0) +
          ((counts['ipv6_cidr'] as num?)?.toInt() ?? 0),
      trsPath: (files?['trs'] as String?) ?? '',
      sha256Trs: (json['sha256_trs'] as String?) ?? '',
      sizeTrs: (json['size_trs'] as num?)?.toInt() ?? 0,
      trsDeltaPath: (files?['trs_delta'] as String?) ?? '',
      baseSha256TrsDelta: (json['base_sha256_trs_delta'] as String?) ?? '',
      sha256TrsDelta: (json['sha256_trs_delta'] as String?) ?? '',
      sizeTrsDelta: (json['size_trs_delta'] as num?)?.toInt() ?? 0,
    );
  }
}
