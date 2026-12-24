import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/widgets/qr_code_view.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import 'vps_inventory.dart';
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
  int _publicPort = 443;
  VpsResult? _subscriptions;
  VpsAdminInfo? _admin;
  List<VpsHost> _servers = [];

  static String _tr(String ru, String en) => AppLocale.tr(ru, en);

  @override
  void initState() {
    super.initState();
    unawaited(_loadServers());
  }

  Future<void> _loadServers() async {
    final directory = widget.controller.filesDirPath;
    if (directory.isEmpty) return;
    try {
      final servers = await VpsInventory(directory).read();
      if (mounted && !_busy) setState(() => _servers = servers);
    } on VpsFailure catch (failure) {
      if (mounted && !_busy) {
        setState(() => _message = _failureMessage(failure.code));
      }
    }
  }

  void _selectServer(VpsHost host) {
    _address.text = host.address;
    _login.text = host.login;
    _port.text = '${host.port}';
    _editHost('');
  }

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

  Future<void> _run(VpsAction action, {bool replaceChangedKey = false}) =>
      _withHost((host, client) async {
        if (action == VpsAction.status || action == VpsAction.install) {
          _status = null;
          _subscriptions = null;
          _admin = null;
        }
        final asset = await rootBundle.load('assets/vps/deploy.sh');
        final result = await client.run(
          host: host,
          password: _password.text,
          action: action,
          replaceChangedKey: replaceChangedKey,
          publicPort: action == VpsAction.install ? _publicPort : null,
          installer: asset.buffer.asUint8List(
            asset.offsetInBytes,
            asset.lengthInBytes,
          ),
          confirmHostKey: (fingerprint) => _verifyHost(host, fingerprint),
          onStep: _onStep,
        );
        if (!mounted) return;
        if (result.status != VpsStatus.subscriptions) _status = result.status;
        _publicPort = result.publicPort;
        if (result.primary case final String primary) {
          _subscriptions = result;
          await widget.controller.importVpsSubscription(
            primary,
            binding: result.binding(VpsSubscriptionRole.primary),
            previousUrl: result.previous,
            existingOnly: true,
          );
        }
        if (result.backup case final String backup) {
          await widget.controller.importVpsSubscription(
            backup,
            binding: result.binding(VpsSubscriptionRole.backup),
            existingOnly: true,
          );
        }
        if (result.previous != null) {
          _message = _tr('Выпущена новая ссылка.', 'A new link was issued.');
        }
        if (_status == VpsStatus.healthy || _status == VpsStatus.unhealthy) {
          _servers = await VpsInventory(
            widget.controller.filesDirPath,
          ).remember(host);
        }
      });

  Future<bool> _verifyHost(VpsHost host, String fingerprint) => _confirm(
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
  );

  void _onStep(String step) {
    if (mounted) setState(() => _step = step);
  }

  Future<void> _withHost(Future<void> Function(VpsHost, VpsSsh) task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _keyChanged = false;
      _message = '';
      _step = 'ssh';
    });
    try {
      final host = VpsHost(_address.text, _login.text, _port.text);
      if (!host.isPublicAddress) throw const VpsFailure('address');
      await task(host, VpsSsh(VpsHostKeys(widget.controller.filesDirPath)));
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

  Future<void> _manage(
    VpsAdminAction action, [
    String argument = 'none',
  ]) async {
    VpsAdminInfo? result;
    await _withHost((host, client) async {
      final installer = await rootBundle.loadString('assets/vps/deploy.sh');
      final adminScript = await rootBundle.loadString('assets/vps/admin.sh');
      Future<VpsAdminInfo> request(VpsAdminAction operation, String value) =>
          client.administer(
            host: host,
            password: _password.text,
            action: operation,
            argument: value,
            installer: installer,
            adminScript: adminScript,
            confirmHostKey: (fingerprint) => _verifyHost(host, fingerprint),
            onStep: _onStep,
          );
      if (action != VpsAdminAction.issue) _admin = null;
      result = await request(action, argument);
      if (action == VpsAdminAction.list) {
        _admin = result;
      } else if (action != VpsAdminAction.issue) {
        _admin = await request(VpsAdminAction.list, 'none');
        _message = result!.current
            ? _tr(
                'На сервере уже актуальное ядро.',
                'The server core is already current.',
              )
            : _tr('Изменения применены.', 'Changes applied.');
      }
    });
    final url = result?.guestUrl;
    if (url == null || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(argument),
        content: SingleChildScrollView(child: QrCodeView(data: url, size: 210)),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: url)),
            child: Text(_tr('Скопировать ссылку', 'Copy subscription')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_tr('Готово', 'Done')),
          ),
        ],
      ),
    );
  }

  Future<void> _guestInput(VpsAdminAction action) async {
    final restore = action == VpsAdminAction.restore;
    var value = '';
    final accepted = await _confirm(
      title: restore
          ? _tr('Перенести список гостей', 'Move guest roster')
          : _tr('Выдать доступ гостю', 'Create guest access'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            restore
                ? _tr(
                    'Вставьте имена через запятую. Сервер выпустит новые ключи. Соединения прервутся на время перезапуска.',
                    'Paste comma-separated names. The server will issue new keys. Connections will drop during the restart.',
                  )
                : _tr(
                    'Имя до 31 знака. Используйте латиницу, цифры, дефис или подчёркивание. Соединения прервутся на время перезапуска.',
                    'Use up to 31 ASCII letters, digits, hyphens or underscores. Connections will drop during the restart.',
                  ),
          ),
          Text(
            _tr(
              'Для счётчиков гостей Tachyon настроит защищённый локальный Clash API, если на сервере ещё нет контроллера. Адрес 127.0.0.1:29090.',
              'For guest counters, Tachyon will configure a protected local Clash API at 127.0.0.1:29090 if the server does not already have a controller.',
            ),
          ),
          TextField(
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (text) => value = text,
          ),
        ],
      ),
      accept: restore
          ? _tr('Выпустить новые ключи', 'Issue new keys')
          : _tr('Выдать доступ', 'Create access'),
    );
    if (!accepted || !mounted) return;
    final input = restore
        ? value.split(',').map((name) => name.trim()).join(',')
        : value.trim();
    await _manage(action, input);
  }

  Future<void> _confirmAdmin(
    VpsAdminAction action, [
    String argument = 'none',
  ]) async {
    final revoke = action == VpsAdminAction.revoke;
    if (await _confirm(
      title: revoke
          ? _tr('Отозвать доступ $argument?', 'Revoke access for $argument?')
          : _tr('Обновить серверное ядро?', 'Update the server core?'),
      content: Text(
        revoke
            ? _tr(
                'Ссылка и ключи этого гостя перестанут работать. Соединения прервутся на время перезапуска.',
                'This guest’s link and keys will stop working. Connections will drop during the restart.',
              )
            : _tr(
                'Будет установлена версия из комплекта приложения. Соединения прервутся на время перезапуска.',
                'The version bundled with this app will be installed. Connections will drop during the restart.',
              ),
      ),
      accept: revoke
          ? _tr('Отозвать доступ', 'Revoke access')
          : _tr('Обновить ядро', 'Update core'),
    )) {
      await _manage(action, argument);
    }
  }

  String _traffic(VpsBytes traffic) {
    final rx = traffic.received >> 20;
    final tx = traffic.sent >> 20;
    return '↓ $rx MiB · ↑ $tx MiB';
  }

  List<Widget> _adminControls(VpsAdminInfo info) => [
    const Divider(),
    Text(_tr('Серверное ядро ${info.core}', 'Server core ${info.core}')),
    if (info.interfaceBytes case final VpsBytes traffic)
      Text(
        _tr(
          'Интерфейс VPS · ${_traffic(traffic)}',
          'VPS interface · ${_traffic(traffic)}',
        ),
      ),
    if (info.guests.isEmpty) Text(_tr('Гостей пока нет', 'No guests yet')),
    for (final guest in info.guests)
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(guest),
        subtitle: Text(
          info.usage[guest] == null
              ? _tr('Трафик гостя недоступен', 'Guest traffic unavailable')
              : _tr(
                  '${_traffic(info.usage[guest]!)} · с запуска ядра',
                  '${_traffic(info.usage[guest]!)} · since core start',
                ),
        ),
        trailing: Wrap(
          children: [
            IconButton(
              tooltip: _tr('Показать QR', 'Show QR'),
              onPressed: _busy
                  ? null
                  : () => _manage(VpsAdminAction.issue, guest),
              icon: const Icon(Icons.qr_code),
            ),
            IconButton(
              tooltip: _tr('Отозвать доступ', 'Revoke access'),
              onPressed: _busy
                  ? null
                  : () => _confirmAdmin(VpsAdminAction.revoke, guest),
              icon: const Icon(Icons.person_remove_outlined),
            ),
          ],
        ),
      ),
    if (info.guests.length < 32)
      OutlinedButton(
        onPressed: _busy ? null : () => _guestInput(VpsAdminAction.add),
        child: Text(_tr('Выдать доступ гостю', 'Create guest access')),
      ),
    OutlinedButton(
      onPressed: _busy ? null : () => _confirmAdmin(VpsAdminAction.update),
      child: Text(_tr('Обновить серверное ядро', 'Update server core')),
    ),
    TextButton(
      onPressed: _busy
          ? null
          : info.guests.isEmpty
          ? () => _guestInput(VpsAdminAction.restore)
          : () => Clipboard.setData(ClipboardData(text: info.guests.join(','))),
      child: Text(
        info.guests.isEmpty
            ? _tr('Перенести список гостей', 'Move guest roster')
            : _tr('Скопировать имена гостей', 'Copy guest names'),
      ),
    ),
  ];

  Future<void> _install() async {
    if (await _confirm(
      title: _tr('Установить Tachyon?', 'Install Tachyon?'),
      content: Text(
        _tr(
          'Tachyon будет использовать порт $_publicPort по TCP и UDP. Мастер настроит Nginx, выпустит TLS-сертификат и включит автозапуск.',
          'Tachyon will use port $_publicPort over TCP and UDP. Setup configures Nginx, issues a TLS certificate and enables startup at boot.',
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
    'guestNames' => _tr(
      'Проверьте имена гостей. Допустимо до 32 уникальных имён.',
      'Check the guest names. Use up to 32 unique names.',
    ),
    'address' => _tr('Введите IPv4-адрес VPS.', 'Enter the VPS IPv4 address.'),
    'login' => _tr('Проверьте SSH-логин.', 'Check the SSH username.'),
    'port' => _tr(
      'Порт должен быть от 1 до 65535.',
      'Use a port from 1 to 65535.',
    ),
    'password' => _tr('Введите SSH-пароль.', 'Enter the SSH password.'),
    'storage' => _tr(
      'Не удалось прочитать или сохранить данные VPS.',
      'Could not read or save VPS settings.',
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
    'existing_tachyon' => _tr(
      'На VPS уже есть Tachyon. Мастер пока не поддерживает подключение этой установки к управлению.',
      'Tachyon is already installed. This wizard cannot yet take over this installation.',
    ),
    'existing_config' => _tr(
      'На VPS найдены файлы или службы, которые конфликтуют с установкой Tachyon.',
      'Existing server files or services conflict with Tachyon setup.',
    ),
    'unsupported_platform' => _tr(
      'Для установки требуется Linux x86‑64 с systemd.',
      'Setup requires x86‑64 Linux with systemd.',
    ),
    'unsupported_os' => _tr(
      'Поддерживаются Ubuntu 24.04 и 26.04, Debian 12 и 13.',
      'Supported versions are Ubuntu 24.04 and 26.04, and Debian 12 and 13.',
    ),
    'missing_tools' => _tr(
      'На VPS отсутствуют системные утилиты, необходимые для проверки.',
      'The VPS is missing system tools required for verification.',
    ),
    'ip_not_assigned' => _tr(
      'Введённый IPv4 не назначен сетевому интерфейсу VPS.',
      'The entered IPv4 address is not assigned to a VPS network interface.',
    ),
    'mismatched_ip' => _tr(
      'Установка Tachyon на VPS привязана к другому IPv4.',
      'The Tachyon installation is bound to another IPv4 address.',
    ),
    'busy' => _tr(
      'На VPS выполняется другая операция Tachyon. Повторите проверку позже.',
      'Another Tachyon operation is in progress. Try again later.',
    ),
    'unmanaged' => _tr(
      'Управляемая установка Tachyon на VPS не найдена.',
      'No managed Tachyon installation was found on the VPS.',
    ),
    'tcp_ports_busy' => _tr(
      'На VPS занят один из нужных TCP-портов (8448, 8459, 27710, 19443).',
      'A required TCP port is busy (8448, 8459, 27710 or 19443).',
    ),
    'udp_ports_busy' => _tr(
      'На VPS занят UDP-порт 27710.',
      'UDP port 27710 is busy on the VPS.',
    ),
    'http_port_busy' => _tr(
      'TCP-порт 80 на VPS занят службой, отличной от Nginx.',
      'TCP port 80 is used by a service other than Nginx.',
    ),
    'public_port_busy' => _tr(
      'Выбранный порт уже занят. Проверьте VPS ещё раз, чтобы подобрать порт.',
      'The selected port is now busy. Check the VPS again to select a port.',
    ),
    'no_alternative_port' => _tr(
      'Порт 443 занят, и мастер не нашёл свободный порт среди проверенных.',
      'Port 443 is busy, and no free port was found among the alternatives.',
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
    VpsStatus.ready =>
      _publicPort == 443
          ? _tr(
              'VPS готов к установке. Будет использован порт 443 по TCP и UDP.',
              'The VPS is ready. Setup will use port 443 over TCP and UDP.',
            )
          : _tr(
              'Порт 443 занят. Для установки доступен порт $_publicPort по TCP и UDP.',
              'Port 443 is busy. Port $_publicPort is available over TCP and UDP.',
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
      _publicPort = 443;
      _subscriptions = null;
      _admin = null;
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
              if (_servers.isNotEmpty)
                PopupMenuButton<VpsHost>(
                  enabled: !_busy,
                  onSelected: _selectServer,
                  itemBuilder: (_) => [
                    for (final host in _servers)
                      PopupMenuItem(
                        value: host,
                        child: Text('${host.login}@${host.endpoint}'),
                      ),
                  ],
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.dns_outlined),
                    title: Text(_tr('Сохранённые VPS', 'Saved servers')),
                    trailing: const Icon(Icons.arrow_drop_down),
                  ),
                ),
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
                  child: Text(
                    _publicPort == 443
                        ? _tr('Установить Tachyon', 'Install Tachyon')
                        : _tr(
                            'Установить на порту $_publicPort',
                            'Install on port $_publicPort',
                          ),
                  ),
                ),
              if (managed) ...[
                OutlinedButton(
                  onPressed: _busy ? null : () => _run(VpsAction.subscriptions),
                  child: Text(_tr('Получить подписки', 'Get subscriptions')),
                ),
                OutlinedButton(
                  onPressed: _busy ? null : () => _manage(VpsAdminAction.list),
                  child: Text(_tr('Управление VPS', 'Manage VPS')),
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
              if (_admin case final VpsAdminInfo info) ..._adminControls(info),
            ],
          ),
        ),
      ),
    );
  }
}
