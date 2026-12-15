import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import 'vps_ssh.dart';

class VpsScreen extends StatefulWidget {
  const VpsScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<VpsScreen> createState() => _VpsScreenState();
}

class _VpsScreenState extends State<VpsScreen> {
  final _address = TextEditingController();
  final _port = TextEditingController(text: '22');
  final _login = TextEditingController(text: 'root');
  final _password = TextEditingController();
  bool _busy = false;
  bool _keyChanged = false;
  String _step = '';
  String _message = '';
  VpsStatus? _status;
  VpsResult? _subscriptions;

  static String _tr(String ru, String en) => AppLocale.tr(ru, en);

  @override
  void dispose() {
    _address.dispose();
    _port.dispose();
    _login.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<bool> _confirm({
    required String title,
    required Widget content,
    required String accept,
  }) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: content,
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(_tr('Отмена', 'Cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(accept),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _run(VpsAction action, {bool replaceChangedKey = false}) async {
    if (_busy) return;
    final controller = widget.controller;
    setState(() {
      _busy = true;
      _keyChanged = false;
      _message = '';
      _step = 'ssh';
    });
    try {
      final host = VpsHost(_address.text, _login.text, _port.text);
      if (!host.isPublicAddress) throw const VpsFailure('address');
      final asset = await rootBundle.load('assets/vps/deploy.sh');
      final result = await VpsSsh(VpsHostKeys(controller.filesDirPath)).run(
        host: host,
        password: _password.text,
        action: action,
        replaceChangedKey: replaceChangedKey,
        installer: asset.buffer.asUint8List(
          asset.offsetInBytes,
          asset.lengthInBytes,
        ),
        confirmHostKey: (fingerprint) => _confirm(
          title: _tr('Проверьте ключ сервера', 'Verify the server key'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _tr(
                  'Сверьте отпечаток с панелью VPS или консолью провайдера.',
                  'Compare this fingerprint with the VPS panel or provider console.',
                ),
              ),
              const SizedBox(height: 12),
              SelectableText('${host.endpoint}\n$fingerprint'),
            ],
          ),
          accept: _tr('Отпечаток совпадает', 'Fingerprint matches'),
        ),
        onStep: (step) {
          if (mounted) setState(() => _step = step);
        },
      );
      if (!mounted) return;
      if (result.status != VpsStatus.subscriptions) _status = result.status;
      if (result.primary case final String primary) {
        _subscriptions = result;
        await controller.importVpsSubscription(
          primary,
          binding: result.binding(VpsSubscriptionRole.primary),
          previousUrl: result.previous,
          existingOnly: true,
        );
      }
      if (result.backup case final String backup) {
        await controller.importVpsSubscription(
          backup,
          binding: result.binding(VpsSubscriptionRole.backup),
          existingOnly: true,
        );
      }
      if (result.previous != null) {
        _message = _tr('Выпущена новая ссылка.', 'A new link was issued.');
      }
    } on VpsFailure catch (failure) {
      _keyChanged = failure.code == 'keyChanged';
      _message = _failureMessage(failure.code);
    } on TimeoutException {
      _message = _tr(
        'Время ожидания истекло. Проверьте состояние сервера перед повторной установкой.',
        'Timed out. Check the server status before retrying setup.',
      );
    } on SocketException {
      _message = _tr(
        'SSH недоступен. Проверьте адрес, порт и правила сети VPS.',
        'SSH is unreachable. Check the address, port and VPS firewall.',
      );
    } on Object {
      _message = _tr(
        'Не удалось выполнить операцию по SSH. Проверьте логин, пароль и доступ к VPS.',
        'The SSH operation failed. Check the username, password and VPS access.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _install() async {
    if (await _confirm(
      title: _tr('Установить Tachyon?', 'Install Tachyon?'),
      content: Text(
        _tr(
          'На VPS будут установлены Tachyon и Nginx, выпущен TLS-сертификат и включён автозапуск. Установка займёт несколько минут.',
          'This installs Tachyon and Nginx, issues a TLS certificate and enables startup at boot. Setup can take several minutes.',
        ),
      ),
      accept: _tr('Установить', 'Install'),
    )) {
      await _run(VpsAction.install);
    }
  }

  Future<void> _rotate() async {
    if (await _confirm(
      title: _tr('Заменить основную ссылку?', 'Replace the primary link?'),
      content: Text(
        _tr(
          'Старая ссылка перестанет обновляться. У уже загруженных узлов ключи останутся действующими. Передайте новую ссылку другим устройствам.',
          'The old link will stop updating. Keys for nodes already downloaded will remain valid. Share the new link with other devices.',
        ),
      ),
      accept: _tr('Заменить ссылку', 'Replace link'),
    )) {
      await _run(VpsAction.rotate);
    }
  }

  Future<void> _import(String url, String binding) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _step = 'import';
      _message = '';
    });
    try {
      final controller = widget.controller;
      await controller.importVpsSubscription(url, binding: binding);
      final imported = controller.settings.subscriptions
          .where((sub) => sub.url == url)
          .firstOrNull;
      final count = imported == null
          ? 0
          : controller.settings.profilesForSubscription(imported.id).length;
      _message = count > 0
          ? _tr('Загружено узлов: $count.', 'Nodes loaded: $count.')
          : _tr(
              'Узлы пока недоступны. Проверьте HTTPS с телефона.',
              'No nodes loaded. Check HTTPS connectivity from this device.',
            );
    } on Object {
      _message = _tr(
        'Не удалось загрузить подписку.',
        'Could not load the subscription.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _failureMessage(String code) => switch (code) {
    'address' => _tr('Введите IPv4-адрес VPS.', 'Enter the VPS IPv4 address.'),
    'login' => _tr('Проверьте SSH-логин.', 'Check the SSH username.'),
    'port' => _tr(
      'Порт должен быть от 1 до 65535.',
      'Use a port from 1 to 65535.',
    ),
    'password' => _tr('Введите SSH-пароль.', 'Enter the SSH password.'),
    'storage' => _tr(
      'Не удалось сохранить доверенный ключ VPS.',
      'Could not access trusted VPS keys.',
    ),
    'keyChanged' => _tr(
      'Ключ VPS изменился. Проверьте новый отпечаток в консоли провайдера.',
      'The VPS key changed. Verify the new fingerprint in your provider console.',
    ),
    'keyRejected' => _tr(
      'Ключ VPS не подтверждён.',
      'The VPS key was not confirmed.',
    ),
    'privileges' => _tr(
      'Нужны root или sudo без запроса пароля.',
      'Use root or an account with noninteractive sudo.',
    ),
    'preflight' => _tr(
      'Проверка VPS не прошла. Проверьте дистрибутив, назначенный IPv4, свободные порты и наличие другой установки.',
      'VPS check failed. Verify the distribution, assigned IPv4, available ports and existing installations.',
    ),
    _ => _tr(
      'Не удалось завершить этап «${_stepLabel(code)}».',
      'Failed during ${_stepLabel(code)}.',
    ),
  };

  String _stepLabel(String step) => switch (step) {
    'ssh' => _tr('Подключение по SSH', 'SSH connection'),
    'dependencies' => _tr('Установка зависимостей', 'Installing dependencies'),
    'core' => _tr('Установка ядра', 'Installing the core'),
    'acme' => _tr('Выпуск TLS-сертификата', 'Issuing the TLS certificate'),
    'configuration' => _tr('Настройка узлов', 'Configuring nodes'),
    'services' => _tr('Запуск служб', 'Starting services'),
    'verification' => _tr(
      'Проверка HTTPS и портов',
      'Checking HTTPS and ports',
    ),
    'subscription' => _tr(
      'Замена ссылки подписки',
      'Replacing the subscription link',
    ),
    'import' => _tr('Загрузка подписки', 'Loading the subscription'),
    _ => _tr('Проверка сервера', 'Server verification'),
  };

  String? _statusLabel() => switch (_status) {
    VpsStatus.ready => _tr(
      'VPS готов к установке.',
      'The VPS is ready for setup.',
    ),
    VpsStatus.healthy => _tr(
      'Tachyon работает. HTTPS-подписка доступна с VPS.',
      'Tachyon is running. The HTTPS subscription is reachable from the VPS.',
    ),
    VpsStatus.unhealthy => _tr(
      'Tachyon установлен. Проверка служб или HTTPS не прошла.',
      'Tachyon is installed. A service or HTTPS check failed.',
    ),
    _ => null,
  };

  void _editHost(String _) {
    _password.clear();
    if (_status == null && _subscriptions == null && _message.isEmpty) return;
    setState(() {
      _keyChanged = false;
      _status = null;
      _subscriptions = null;
      _message = '';
    });
  }

  Widget _subscription(String title, String url, String binding) {
    final exists = widget.controller.settings.subscriptions.any(
      (sub) => sub.url == url || sub.vpsBinding == binding,
    );
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      trailing: Wrap(
        spacing: 4,
        children: [
          IconButton(
            tooltip: _tr('Копировать ссылку', 'Copy link'),
            onPressed: _busy
                ? null
                : () => Clipboard.setData(ClipboardData(text: url)),
            icon: const Icon(Icons.copy_outlined),
          ),
          TextButton(
            onPressed: _busy ? null : () => _import(url, binding),
            child: Text(
              exists ? _tr('Обновить', 'Refresh') : _tr('Импорт', 'Import'),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final status = _statusLabel();
    final managed =
        _status == VpsStatus.healthy || _status == VpsStatus.unhealthy;
    final subscriptions = _subscriptions;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: Text(_tr('Свой VPS', 'Self-hosted VPS'))),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TextField(
                controller: _address,
                enabled: !_busy,
                keyboardType: TextInputType.url,
                onChanged: _editHost,
                decoration: const InputDecoration(labelText: 'IPv4'),
              ),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _login,
                      enabled: !_busy,
                      autocorrect: false,
                      onChanged: _editHost,
                      decoration: InputDecoration(
                        labelText: _tr('SSH-логин', 'SSH username'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  SizedBox(
                    width: 90,
                    child: TextField(
                      controller: _port,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      onChanged: _editHost,
                      decoration: const InputDecoration(labelText: 'SSH port'),
                    ),
                  ),
                ],
              ),
              TextField(
                controller: _password,
                enabled: !_busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: _tr('SSH-пароль', 'SSH password'),
                ),
              ),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _busy ? null : () => _run(VpsAction.status),
                child: Text(_tr('Проверить VPS', 'Check VPS')),
              ),
              if (_keyChanged)
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _run(VpsAction.status, replaceChangedKey: true),
                  child: Text(_tr('Сверить новый ключ', 'Verify the new key')),
                ),
              if (_busy) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
                const SizedBox(height: 8),
                Text(_stepLabel(_step), semanticsLabel: _stepLabel(_step)),
              ],
              if (status != null) ...[const SizedBox(height: 12), Text(status)],
              if (_message.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(_message),
              ],
              if (_status == VpsStatus.ready)
                FilledButton.tonal(
                  onPressed: _busy ? null : _install,
                  child: Text(_tr('Установить Tachyon', 'Install Tachyon')),
                ),
              if (managed) ...[
                OutlinedButton(
                  onPressed: _busy ? null : () => _run(VpsAction.subscriptions),
                  child: Text(_tr('Получить подписки', 'Get subscriptions')),
                ),
                OutlinedButton(
                  onPressed: _busy ? null : () => _run(VpsAction.restart),
                  child: Text(_tr('Перезапустить Tachyon', 'Restart Tachyon')),
                ),
              ],
              if (subscriptions?.primary case final String primary)
                _subscription(
                  _tr('Основная подписка', 'Primary subscription'),
                  primary,
                  subscriptions!.binding(VpsSubscriptionRole.primary),
                ),
              if (subscriptions?.backup case final String backup)
                _subscription(
                  _tr('Резервная подписка', 'Backup subscription'),
                  backup,
                  subscriptions!.binding(VpsSubscriptionRole.backup),
                ),
              if (subscriptions?.primary != null)
                TextButton(
                  onPressed: _busy ? null : _rotate,
                  child: Text(
                    _tr('Заменить основную ссылку', 'Replace primary link'),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
