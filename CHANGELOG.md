# Changelog

## [0.2.8]
- **Стабильность Android и диагностика сбоев (`tachyon-core v0.7.7`)**:
  - Добавлен перехватчик необработанных исключений JVM и сбор системных причин завершения процесса (`ApplicationExitInfo` на Android 11+, включая сигналы завершения и трассировку) с сохранением `last-crash.log` / `last-core-panic.log` и автоматическим включением секции `crash_report` в Support Bundle.
  - Введён ограничитель цикла автоперезапуска VPN-сервиса (`START_STICKY` при более 3 перезапусков за 60 с), вынесена остановка ядра из `onDestroy()` с главного потока и устранена преждевременная потеря дескриптора TUN при таймауте остановки ядра.
  - Выполнена защита вызовов `startService` / `startForegroundService` и `TachyonCore.start` / `TachyonCore.stats` от необработанных исключений в фоне, виджете, плитке быстрых настроек и потоке ядра.
- **Инспектор пути и подборщик стратегий (`StrategyInspectorScreen`)**:
  - Объединены диагностика причин сбоев доставки трафика по доменам/IP (`TLS`, `HTTP`, прокси и задержки) и автоматический перебор параметров фрагментации и десинхронизации (`tlsrec_first`, `fake_ttl`, `quic_mode`) через локальный Clash API (`/tachyon/desync/*`) с сохранением истории отчётов и применением выбранного профиля.
- **Root-режим `eBPF` и `TPROXY` на Android (`tachyon_rootd`)**:
  - Добавлен нативный root-демон на C11 (`BPF_PROG_TYPE_CGROUP_SOCK_ADDR` + `TPROXY` fallback) для прозрачной маршрутизации трафика без использования `VpnService`, с переключателем режима в настройках и диагностикой доступности ядра eBPF.
- **Управление автоматизацией, сеть и обновления**:
  - Добавлен внешний Android Broadcast API (`BroadcastControlReceiver`) для запуска, остановки, переключения туннеля и запуска обновлений из систем автоматизации.
  - Исправлен обход локальных подсетей и трафика точки доступа (Hotspot), исключения IPv6 FakeIP и подавление дребезга при переключениях сети; добавлено раздельное обновление подписок и списков правил `.trs` с индикацией прогресса и отменой.

## [0.2.7]

### Изменения и улучшения
- **Привязка устройства через Telegram-бота и резервная выдача конфигураций (`tachyon-ui#17`)**:
  - Добавлен экран «Подключиться через Telegram» для привязки телефона к подписке без копирования постоянной ссылки: поддержка приглашений `tachyon://invite/...` и `tachyon://enroll/...`, подтверждение по 6-значному коду сверки и автоматическое обновление профиля через защищённый клиентский API.
  - Добавлена поддержка зашифрованных файлов `.tachyon-bundle` (через меню «Поделиться» и выбор файла), первичной привязки без доступа к серверу (`.tachyon-req`) и подтверждения применённой версии (`.tachyon-ack`), с проверкой подписи панели, защитой от отката версии и сохранением последнего рабочего профиля при ошибке.
  - Ключи устройства и токен доступа перенесены в системное защищённое хранилище (Android Keystore и iOS Keychain), при сохранении полной совместимости с `tachyon://ticket/` v1 и обычными ссылками подписок.

## [0.2.6]

### Изменения и улучшения
- **Исправление самопроизвольного отключения VPN сразу после запуска (Android и iOS)**:
  - **Android**: устранена гонка проверки домашнего Wi-Fi на этапе запуска VPN-сервиса, из-за которой сервис мог останавливать себя до завершения инициализации; исправлена сериализация повторных запусков и ручной запуск на доверенном Wi-Fi с явным статусом паузы вместо молчаливого отключения.
  - **iOS**: снижено пиковое потребление памяти в сетевом расширении (потоковое хеширование списков `.trs` без загрузки целиком в память и переиспользование общего HTTP-сеанса без кэша), ожидание реального отключения туннеля перед перезапуском вместо фиксированной паузы `0.35` с, увеличен таймаут синхронизации списков и добавлена передача реальной причины отключения в интерфейс.
  - **Клиент (Dart)**: добавлены защитный интервал после подключения для failover-наблюдателя и отложенное объединение перезапусков при фоновой докачке списков маршрутизации, чтобы исключить немедленные обрывы после старта.
- **Обновление встроенного ядра до `tachyon-core v0.7.7-beta.13`**:
  - Прямые сетевые DNS-серверы в Android FFI защищены от зацикливания в TUN, ограничено время ожидания остановки ядра при переподключении, добавлены улучшения пула `AnyTLS` (`#103`) и качества `Throughput`-балансировщика (`#104`).
- **Настройки профилей и маршрутизации**:
  - Расширены настройки обфускации и параметров подключения для профилей FPTN, объединённых групп серверов и единого выбора цели маршрутизации.

## [0.2.5]

### Изменения и улучшения
- **Исправление запуска туннеля и прохождения трафика на iOS (`#3`, встроенное ядро `tachyon-core v0.7.7-beta.4`)**:
  - Устранено зависание трафика в системном туннеле iOS после успешного подключения (многопоточный рантайм встроенного ядра) и исправлены ошибки запуска `PacketTunnelExtension` и синхронизации маршрутов.
- **Передача крупных списков маршрутов `.trs` на iOS без App Groups (`#2`)**:
  - Файлы `.trs` больше не сохраняются внутри `NETunnelProviderProtocol.providerConfiguration` (обход ограничения iOS 512 КиБ при `saveToPreferences`), а передаются в расширение чанками по 96 КиБ через `sendProviderMessage` с проверкой кэша по хешу и размеру.
- **Обновление встроенного ядра до `tachyon-core v0.7.7-beta.4`**:
  - Включены исправления стабильности `XHTTP / HTTP/3`, `QUIC` (`Hysteria 2`, `TUIC`), снижение потребления памяти на простаивающих соединениях и ускорение транспортов.

## [0.2.4]

### Изменения и улучшения
- **Инкрементальные дельта-обновления списков (`TDLT`)**: загрузка бинарных дельт `*.trs.delta` с проверкой SHA-256 базы/патча/результата и автоматическим откатом на полный `.trs` для экономии мобильного трафика.
- **`DNS` и корпоративные туннели**: добавлены `optimistic`, `serve_stale`, сохранение отклонённых ответов (`store_rdrc`), правила `match_response` (`response_rcode` / `response_answer`), split-DNS поверх `openvpn` / `openconnect` и поддержка профиля `OpenConnect` (`globalprotect`).
- **Доверенный Wi-Fi и маршрутизация по состоянию сети и приложениям**: нативные JNI/C-ABI перехватчики `wifi_ssid`, `wifi_bssid`, `network_type`, `network_is_expensive`, `network_is_constrained` и `uid -> package_name`, плюс правила `package_name_regex` / `process_path_regex`.
- **Динамическое управление и live-мониторинг**: переключение режимов `clash_mode` без перезапуска ядра (`PATCH /configs`), перевод экранов трафика, соединений и логов на live WebSocket-стримы (`/traffic`, `/connections`, `/logs`), а также проверка пиров Tailscale (`GET /tailscale/{name}/ping`).
- **Синхронизация с `tachyon-core 0.7.4-rc.6`**: обновлены нативные привязки `core-ffi` для Android и iOS.

## [0.2.3]

### Изменения и исправления
- **Обновление разбора каталога списков маршрутизации (`ListsEntry`)**: добавлен разбор поля `size_trs` из `catalog.json` и суммирование всех типов записей в счётчиках (`domain + domain_suffix` для доменов и `ipv4_cidr + ipv6_cidr` для подсетей).

## [0.2.2]

### Изменения и исправления
- **Прямой импорт и обновление зашифрованных ссылок подписок (`happ://crypt`..`crypt5`, `v2raytun://crypt`, `incy://crypt1`)**: ссылки теперь распознаются при вставке, автоопределении из буфера обмена и импорте из текста сообщения, и напрямую передаются в нативное ядро без отклонения проверкой `http(s)://`, с сохранением названия подписки и метаданных из заголовков сервера.
- **Паритет разбора и загрузки подписок на `iOS` (`TachyonCore.xcframework`)**: загрузка, расшифровка и разбор подписок в `AppDelegate` переведены на нативные функции `tachyon-core` наравне с `Android`.
- **Синхронизация с `tachyon-core 0.7.3`**: обновлена базовая версия ядра (включая расширенные режимы адаптивной десинхронизации и диагностики маршрута из `0.7.2` и C-FFI экспорты подписок).

## [0.2.1]

### Изменения и исправления
- **Переход встроенного ядра на клиентскую сборку (`core-ffi`)**: включена профильная конфигурация `client` по умолчанию, что убирает лишнюю серверную обвязку из мобильных сборок Android и iOS при сохранении всех клиентских протоколов и транспортов.
- **Синхронизация с `tachyon-core 0.7.0`**: обновлены зависимости ядра для поддержки `smux`/`yamux`, `ShadowTLS` `detour`, исправлений разбора JSON-подписок и снижения потребления оперативной памяти.

## [0.2.0]

### Изменения и исправления
- **Определение версии установленного приложения (`MainActivity`, `AppDelegate`, `CoreBridge`, `AppController`, `HomeTab`, `SettingsTab`)**: добавлен нативный метод `appVersion` (`PackageManager.getPackageInfo` на Android и `CFBundleShortVersionString` на iOS) и геттер `installedAppVersion`, устранено отображение устаревшей версии после обновления пакета и повторное предложение уже установленного релиза; добавлен unit-тест синхронизации `AppController.appVersion` с `pubspec.yaml`, а iOS-загрузчик подписок переведён на динамическую версию в `User-Agent`.
- **Публикация и документация для iOS (`build.yml`, `README.md`, `docs/IOS_INSTALL.md`)**: в конвейер релиза добавлена генерация манифеста `apps.json` (для Feather, SideStore, AltStore и ESign) и ссылок на установщик `tachyon-ios-installer` в `version.json`, добавлено руководство по установке на iOS / iPadOS 15–27.

## [0.1.9]

### Изменения и исправления
- **Паритет загрузки подписок с `tachyon-core` (`AppController`, `Runner/AppDelegate.swift`)**: приведён в соответствие HTTP-каскад User-Agent (включая подсказки по схеме подписки), добавлена передача заголовков `X-HWID` / `HWID` с поддержкой `X-Hwid-Not-Supported` и очисткой при кросс-доменном редиректе, заголовок `Accept-Encoding: gzip, deflate`, повторные попытки при временных сетевых сбоях и эскалация на нативный транспорт при обнаружении `Encrypt-Tag`, `happ://crypt` или отсеянных заглушек; на iOS-хосте реализован нативный загрузчик подписок с каскадом и разбором `Subscription-Userinfo`.
- **Расширение парсера URI и контейнеров (`LinkParser`)**: добавлена распаковка обёрток (`sub://`, `clash://`, `v2raytun://`, `happ://sub/`, `hiddify://import/` и вложенных URL-кодированных ссылок), разбор схем `trojan-go://`, `hy://`, `tuic5://`, `stls://`, `socks4a://`, `openvpn://` / `ovpn://` и `phobos://`, поддержка секции `"ss"` в Xray JSON и многострочных текстовых URI-контейнеров в base64 `vpn://`.
- **Межустройственный обмен и локальный поиск (`ClientTransferTicket`, `ProfilesTab`, `RulesTab`)**: добавлены экспорт и импорт единого пакета `tachyon://ticket/...` (подписки, пользовательские правила, настройки DNS и адрес роутера) с QR-диалогом, поиск роутера Tachyon в локальной сети через `/api/discovery`, калибровка Auto-TTL на экране правил и телеметрия балансировщиков `/proxies` для iOS PacketTunnel.

## [0.1.8]

### Изменения и исправления
- **Смахиваемое уведомление туннеля на Android (`TachyonVpnService`, `MainActivity`, `CoreBridge`, `SettingsTab`)**: уведомление переведено в режим `setOngoing(false)` с обработчиком `ACTION_NOTIFICATION_DISMISSED` и проверкой `activeNotifications`; после смахивания пользователем оно не возвращается при периодическом обновлении статистики на том же сервере и снова появляется при переключении сервера, повторном запуске или переходе в режим «Домашний интернет». На экране настроек для Android добавлен переход в системные настройки канала уведомлений.
- **Раздача прокси в LAN и через точку доступа (`TachyonVpnService`, `PacketTunnelProvider`, `SettingsTab`)**: при включённом `allowLan` (`0.0.0.0:2080`) на Android добавлены `builder.allowBypass()` и исключение локальных подсетей (`10.0.0.0/8`, `192.168.0.0/16`, `169.254.0.0/16`, `172.16.0.0/12` без `172.19.0.0/16` туннеля и `198.18.0.0/15` FakeIP, а также активных не-TUN IPv4-интерфейсов через `excludeRoute` на API 33+ и `subtractIpv4Cidrs` на Android < 13); на iOS аналогичные маршруты добавлены в `excludedRoutes`. В настройках при включённом `allowLan` отображаются локальные адреса `<ip>:2080` и подсказка по настройке клиентов.
- **Зашифрованные DNS URI и маскирование учётных данных (`RuntimeConfig`)**: улучшен разбор параметров `tdns://` и маскирование секретов.

## [0.1.7]

### Исправления
- **Разбор ссылок `qwdtt:/` и `qwdtt://` (`LinkParser`, `AppController`, `ProfilesTab`)**: добавлена нормализация схем с одиночным слешем и лишним двоеточием (`qwdtt:/`, `qwdtt::/`, `wdtt:/`, `csqtt:/`); устранено преждевременное поглощение параметров в `&pass=`, когда за ним следуют известные ключи (`&hashes=`, `&mode=`, `&obfs=`, `&workers=` и др.); добавлены разделение `host:port` в полях `ip`/`server`/`host`/`peer`/`addr`, поддержка `qwdtt://eyJ...` (Base64 JSON), `qwdtt://pass@host:port?...` и параметров `vk`/`call`/`turn_tcp`/`vk_auth`/`mtu`.
- **Добор `wdtt`-узлов из смешанных подписок (`AppController`)**: при пропуске строк `wdtt`/`qwdtt`/`csqtt` нативным парсером `_mergeFallbackWdttProfiles` добирает их из сырого или Base64-кодированного тела ответа без дублирования в `importProfiles` и `fetchSubscription`.
- **Резервный системный DNS и параметры WDTT (`RuntimeConfig`, `AppController`, `ProfilesTab`)**: добавлен системный резолвер `dns-local` (`type: "local"`), а `dns-bootstrap` и `dns-direct` переведены на группы `type: "group"` (`mode: "fastest"`, `timeout: "4s"`) для сохранения разрешения доменов при ограничениях внешнего UDP 53; для профилей `wdtt` добавлено ограничение `effectiveTunMtu` до `1280` (или `extra['mtu']`), оффлайн-проверка RTT не выполняет ложный прямой TCP `Socket.connect`, а в форме редактирования добавлен выбор `vk_auth_mode`.

## [0.1.6]

### Исправления
- **Балансировщики на стороне подписки (`urltest`)**: `LinkParser.parseEngineNodes`, `RuntimeConfig`, кэш `subs/<id>.txt` и UI (`HomeTab`, `ProfilesTab`) сохраняют группы `urltest` со скрытыми участниками (`urltest_members`) и разворачивают их для основного прокси, правил `profile:` и `auto:`.
- **Пинг балансировщиков**: `AppController.pingProfile` измеряет задержку участников `urltest`-группы (или берёт RTT активного узла через Clash API при запущенном туннеле), обновляя телеметрию в списке серверов.
- **Фильтрация заглушек `.invalid` и профиль `Happ/4.6.2`**: `LinkParser` и `AppController.dedupProfiles` отсеивают узлы-заглушки (`.invalid`, `invalid`, `0.0.0.0`, `::`, `127.0.0.1` с маркерами неподдерживаемого клиента), а HTTP-каскад `fetchSubscription` при обнаружении `.invalid` в ответе продолжает перебор до `Happ/4.6.2`.
- **Xray JSON парсер**: добавлена поддержка `routing.balancers`, плоских полей `settings` (`vless`, `vmess`, `trojan`, `shadowsocks`), протокола `hysteria` v2 (`hysteriaSettings.auth` и `finalmask.udp` `gecko`/`salamander`) и дедупликации тегов в массивах конфигураций.

## [0.1.5]

### Изменения
- **Сортировка свёрнутых подписок перетаскиванием**: на экранах «Профили» и «Туннель» добавлена возможность менять порядок свёрнутых подписок через перетаскивание за ручку `drag_indicator` или долгое нажатие на карточку подписки.
- **Слой состояния (`AppController`)**: добавлены методы `reorderSubscriptions` и `moveSubscriptionTo` с сохранением нового порядка подписок в локальных настройках.
- **UI-режимы списка (`ProfilesTab`, `HomeTab`)**: при всех свёрнутых подписках используется `SliverReorderableList` (`onReorderItem`), в смешанном режиме — `Draggable` и `DragTarget` для свёрнутых карточек.

## [0.1.4]

- **Валидация `tls.certificate_sha256` и защита QR-декодера (`RuntimeConfig`, `LinkParser`, `QrDecoder`):** добавлена функция `sanitizeCertificateSha256Pins` для проверки и канонизации 64-символьных hex и 32-байтных Base64-пинов при разборе ссылок/подписок и сборке `outbound` (повреждённые значения отбрасываются и не срывают запуск ядра); в `QrDecoder.rsDecode` добавлена повторная проверка синдромов после коррекции ошибок Рида–Соломона и строгий UTF-8 декодер в Byte mode.
- **Ускорение нативного слоя и снижение фонового энергопотребления (`native/core-ffi`, `TachyonVpnService`, `MainActivity`, `AppDelegate`, `PacketTunnelProvider`):** в `core-ffi` цикл `protectLoop` переведён с `sleep(50ms)` на POSIX `poll(2)` + wakeup-pipe (устранена задержка до 50 мс на защиту новых сокетов и фоновые пробуждения CPU), а `nativeStats` не снимает снапшот соединений при остановленном ядре; на Android `TachyonCore.check` и чтение URI вынесены с главного потока в пулы `ioExecutor`/`iconExecutor`, `wifiWatchThread` не крутится при выключенном режиме «Домашний интернет», а `statsThread` замедляется при выключенном экране и пропускает обновление виджета при его отсутствии; на iOS проверка конфига перенесена в фоновую очередь, `.trs`-файлы не дублируются в `providerConfiguration` при наличии App Group и при активном туннеле используется горячий `reload`.
- **Интерфейс, вкладки и экран соединений (`Wordmark`, `RootShell`, `HomeTab`, `ConnectionsScreen`, `AppController`):** исправлено переполнение подзаголовка в шапке главного экрана и обрезка длинных имён серверов, добавлено копирование текста ошибки; переключение вкладок переведено на `IndexedStack` с сохранением состояния; оптимизированы перерисовки `_TachyonDialPainter` и `_SparklinePainter`; экран «Соединения» переведён на `AppController.fetchLiveConnections()` (чтение `127.0.0.1:19090/connections` с фоллбэком на журнал без глобального `notifyListeners()`).
- **Безопасность обновлений и журналирования (`TachyonVpnService`, `AppController`):** удалено логирование полного JSON-конфига в Android `logcat`, возвращена стандартная проверка TLS-сертификатов при загрузке релизов и добавлена опциональная сверка `SHA-256` по `version.json`.

## [0.1.3]

- **Закрытие системного интерфейса TUN при отключении VPN на Android (`TachyonVpnService`):** устранена утечка дублированного файлового дескриптора `coreTunDescriptor` (`ParcelFileDescriptor.dup`), из-за которого системный интерфейс `tun0` и индикатор VPN в строке состояния оставались активными после нажатия «Отключить». В `closeTun()` гарантированно закрываются оба дескриптора (`coreTunDescriptor` и `tunDescriptor`), `TachyonCore.stop()` и `protectClose()` в `stopCoreAndTunOnly()` вызываются до ожидания потоков `coreThread`/`protectThread`, добавлен флаг `stopRequested` против гонки запуска/остановки и отписка `ConnectivityManager.NetworkCallback` при остановке сервиса.
- **Полная поддержка всех протоколов и эндпоинтов `tachyon-core` в приложении (`ProfilesTab`, `RuntimeConfig`, `LinkParser`, `AppController`):**
  - Добавлены создание, редактирование и импорт узлов **WDTT / CSQTT / qWDTT** (`mode`: `csqtt`, `wg`, `raw`, `csqtt_v1`, `hashes`, `obfs`, `srtp_mode`, `turn_transport`, `workers`, `mtu`, `raw_port`, `vk_token`, `device_id`) с поддержкой схем `wdtt://`, `csqtt://`, `qwdtt://`.
  - Добавлены конечные точки (`endpoints`) **OpenVPN (Static Key)** (с импортом `.ovpn` и JSON) и **Tailscale (Userspace Mesh / Exit Node)** с корректной сериализацией в `endpoints[]` для одиночного режима, цепных переходов, балансировщика и точечной маршрутизации.
  - Расширены поля редактора и сериализация URI (`Profile.toUri`) для `TewFai`, `Mieru`, `MASQUE`, `TrustTunnel`, `OpenConnect` (исправлено имя поля `username` вместо `user` и нормализация числового `mtu`), `Snell`, `ShadowTLS`, `NaiveProxy` (`QUIC/H3`), `Hysteria v1` и `Sudoku`, а также фильтры протоколов (`commonProtocolFilters`).

## [0.1.2]

- **Проверка пинга и стабильность работы с несколькими `WARP` / `WireGuard` / `AmneziaWG`:** при запуске замера задержки списка серверов больше не включается автоматическая пересортировка, порядок карточек сохраняется неизменным; исправлена дедупликация в `AppController.dedupProfiles`, чтобы несколько профилей `WARP` с одинаковым именем и конечной точкой, но разными ключами и `reserved` не удалялись; добавлены декодирование `reserved` в Base64 и запятых, нормализация `CPS`-цепочек и параметров `itime` / `server_ports` / `hop_interval`, сохранение `+` в ключах `WireGuard` при разборе URI, поля `Reserved` и `Itime` в редакторе профиля и корректный пинг узлов `WireGuard` без ложных таймаутов по TCP.
- **Сквозной `IPv6`, `FakeIPv6` (`fc00::/18`), `DNS` и обновление протоколов для `tachyon-core` `0.5.6`–`0.5.8`:** в `DnsSettings`, экран DNS, генерацию `RuntimeConfig`, `TachyonVpnService` и `PacketTunnelProvider` добавлены переключатель сквозного `IPv6` (`::/0`), `FakeIPv6`, выбор стратегии резолвера (`prefer_ipv4`, `prefer_ipv6`, `ipv4_only`, `ipv6_only`, `as_is`) и `store_dns: true`; в `DesyncSettings` добавлен `quic_desync`; расширен разбор `Mieru` (несколько портов/диапазонов без принудительного порта `443`, `traffic_pattern`, `handshake_mode`, `mtu`, `multiplexing`) и `WDTT` (`vk_auth_mode`, `vk_cookie`, `vk_client_ids`, `srtp_mode`, `vk_token`, `turn_transport`).
- **Загрузка подписок и перезапуск ядра на Android:** увеличено ожидание готовности локального прокси при старте/работе туннеля в `fetchSubscription`, сохраняется и выводится в лог реальная сетевая ошибка без лишних повторных проходов по смене `User-Agent` на неработающем маршруте; для `RestartActivity` выставлена прозрачная тема без нарушения жизненного цикла `onResume()`.
- **Нативное ядро `tachyon-core` (`0.5.8`):** исправлена изоляция временного роутера при загрузке подписок поверх активного туннеля, добавлена нормализация Base64 `reserved` для нескольких `WARP`, а также включены улучшения `BBR`, `Mieru`, `WDTT` и стабильности туннелей.

## [0.1.1]

- **Инициализация нативного движка и очистка кэшированной библиотеки (`TachyonCore.ensureInitialized`, `MainActivity`, `TachyonVpnService`, `TachyonTileService`, `BootReceiver`, `TachyonAppWidget`):** загрузка `libtachyon.so` перенесена из статического блока `init {}` в `TachyonCore.ensureInitialized(context)` с вызовом во всех точках старта процесса Android. Перед `System.load` проверяется совпадение `versionCode` и `lastUpdateTime` установленного APK со штампом в `code_cache/engine`, при несовпадении устаревший кэшированный `.so` удаляется с переходом на встроенную библиотеку из APK; в `MainActivity.handleStart` и `TachyonVpnService.startTunnel` добавлены проверки `TachyonCore.isAvailable`.
- **Устойчивость стартапа, подписок и проверки DNS (`AppController`, `CoreBridge`, `DnsBenchmark`):** фоновые шаги `_refreshStale()`, `ensureRequiredListsDownloaded()`, `runDnsBenchmark()`, `refreshWifiInfo()`, `_checkNetworkDesyncProfile()` и ветки `fetchSubscription()` изолированы от необработанных исключений; в `DnsBenchmark._probeUdp` создание `RawDatagramSocket` перенесено в `try`, добавлены `onError`/`onDone` (`cancelOnError: true`) на подписку потока сокета и безопасная отмена/закрытие в `finally`, чтобы сетевые ограничения режима Doze (`EPERM`) не утекали в корневую Zone.
- **Нативное ядро `tachyon-core` (`0.5.5`):** исправлена обработка строк с кириллицей и многобайтным UTF-8 при разборе и обновлении подписок без аварийного завершения процесса.

## [0.1.0]

- **Совместимость сериализации `outbound` и `TUN MTU` с валидатором `tachyon-core` (`Profile.toOutbound`, `RuntimeConfig.effectiveTunMtu`):** для `naive` из объекта `tls` удаляются поля `insecure` и `disable_sni` при выключенном `allowInsecure`; для `snell` поддержаны версии `4`, `5` (по умолчанию `5`) и `6` со структурированным `obfs` (`obfs_mode`, `obfs_host`) и `udp_over_tcp` на v4/v5; добавлена сериализация и экспорт в URI для `wdtt` (без блока `tls` и с поддержкой `srtp_mode` / `vk_token`); длительности `hop_interval` (`hysteria2`) и `heartbeat` (`tuic`) нормализуются в формат Go (`"Xs"`); в `effectiveTunMtu` учтены `detourProfile.extra['mtu']` и `wireguard`-кандидаты внутри `urltest` / `auto:`-групп.
- **Расширенный разбор подписок, URI и конфигураций в `LinkParser` (`parse`, `parseMany`, `_parseClashYaml`, `_parseJsonPayload`):** добавлены распаковщик контейнеров Amnezia `vpn://` (`qCompress`, zlib, gzip, raw deflate, Base64), разбор схем `wdtt://`, `qwdtt://`, `csqtt://`, `sudoku://` и однострочных правил Surge / Quantumult X, декодирование SNI из FakeTLS-секретов `mtproto` с префиксом `ee`, параметры `gecko`/`packetsize`/`finalmask` для `hysteria2`, `reduce-rtt`/`fast-open`/`heartbeat-interval`/`udp_over_stream` для `tuic`, структурированный `obfs` и `uot` для `snell`, рекурсивная распаковка JSON-обёрток (`data`, `result`, `response`, `payload`, `configs`, `nodes`, `proxies`, `items`, `awg_config`, `wg_config` и Clash-массивов внутри JSON), поддержка `dialer-proxy` и удаление висячих ссылок `detour`.
- **Загрузка подписок, кэш `subs/*.txt` и измерение задержки узлов (`AppController.fetchSubscription`, `pingProfile`, `testUrlPing`):** добавлен каскад `User-Agent` с заголовками `X-HWID` / `X-Device-OS` / `X-Ver-OS` / `X-Device-Model`, чтение метаданных подписки из комментариев тела ответа (`#profile-title`, `#subscription-userinfo`, `#support-url`, `#profile-web-page-url` в plain-text и Base64) и дедупликация тегов с сохранением `chain_outbounds` в кэше `subs/$subId.txt`. В `pingProfile` IPv4-адреса сортируются перед IPv6 с проверкой до двух адресов (устраняет сбои на dual-stack узлах с недоступным AAAA), в `_buildTlsClientHello` добавлено расширение ALPN (`h2`, `http/1.1`), при активном туннеле добавлен фолбэк замера через Clash API, а `testUrlPing()` обновляет пинг выбранного узла `auto:`-балансировщика через статистику ядра.

## [0.0.20]

- **Мульти-URL балансировщик с независимым выбором и закреплением сервера под каждый сервис (`BalancerSettings.multiServiceEnabled`, `multiServices`, `RuntimeConfig.toJson`, `AppController._syncBalancerTelemetry`, `HomeTab`, `ProfilesTab`):** добавлен режим многоцелевой балансировки по сервисам (`YouTube`, `Telegram`, `Discord`, `Instagram`, `ChatGPT`, `HTTPS`). При его активации в `RuntimeConfig.toJson()` для каждого выбранного сервиса создаётся отдельная `urltest`-группа `urltest-svc-<id>` со своим проверочным `URL` и соответствующее правило маршрутизации, а на главном экране отображается карточка живого статуса по каждому сервису с выбранным узлом, задержкой, транспортом и меню ручного закрепления (`sub:<id>` / `profile:<id>`) или возврата на автовыбор.
- **Отображение и синхронизация задержки серверов `NaiveProxy` в списке после подключения и `HTTP-тест` (`LinkParser`, `AppController.pingProfile`, `_syncBalancerTelemetry`, `testUrlPing`):** добавлен разбор схем `naive+h3://`, `naive+http2://`, `naive+h2://` и `Clash YAML` (`type: naive`), параллельная гонка `UDP QUIC` + `TCP TLS` в `pingProfile` для узлов `naive` (когда подписка отдаёт `naive+https://`, а балансировщик использует `QUIC`), запись замеренного RTT активного сервера в `_pings[id]` после выполнения `HTTP-тест` (`testUrlPing`) и сопоставление тегов телеметрии ядра без префикса `+` и ведущего эмодзи флага.
- **Маршрутизация `YouTube` и `Discord` через прокси-туннель по умолчанию, `MTU = 1280` для `WireGuard` и `packet_encoding: xudp` для `VLESS` (`AppSettings`, `RuntimeConfig.effectiveTunMtu`, `Profile.toWireGuardEndpoint`, `Profile.toOutbound`, `TachyonVpnService`):** в настройках по умолчанию `serviceRoutes` оставлен только `{'ru': 'direct'}` с автоматической миграцией прежнего дефолта при обновлении, чтобы при наличии прокси-сервера (`WireGuard`, `VLESS` и др.) трафик `YouTube` и `Discord` направлялся через выбранный туннель, а не в локальный `desync` мимо сервера (при отсутствии прокси-серверов в режиме `Desync` сохраняется автоматический фоллбэк на `desync`). Базовый `MTU` снижен с `9000` до `1400`, для `WireGuard` / `AmneziaWG` на `endpoint` и `tun-in` по умолчанию выставляется `1280` (исключая `PMTU blackhole` на крупных пакетах `QUIC`/`TLS`), а для `VLESS` по умолчанию включён `'packet_encoding': 'xudp'`.
- **Исправление ошибки установщика Android «Файл поврежден» при установке APK (`android/app/build.gradle.kts`, `AndroidManifest.xml`, `MainActivity.kt`, `AppController._verifyDownloadedBinary`, `.github/workflows/build.yml`):** включено сжатие нативных библиотек `packaging.jniLibs.useLegacyPackaging = true` и `android:extractNativeLibs="true"` (размер `arm64-v8a` APK снижен с `29.4 МБ` до `17.4 МБ`, устранены сбои `PackageInstaller` при прямом `mmap` несжатых `.so`), `minSdk` синхронизирован с `API 24` (`NDK` `libtachyon.so`), включены схемы подписи `v1 + v2 + v3` с выравниванием `zipalign -p -f 4`, добавлена проверка целостности ZIP/ELF перед установкой и отложенный запуск установщика в `MainActivity.onResume()` после выдачи разрешения `REQUEST_INSTALL_PACKAGES`.

## [0.0.19]

- **UDP QUIC-проверка задержки и определение транспорта для `NaiveProxy (QUIC)`, `Hysteria2`, `TUIC` и `MASQUE` (`AppController.pingProfile`, `_probeQuicLatency`, `LinkParser._outboundMapToProfile`, `Profile.fromJson`):** при разборе узлов `naive` с `"quic": true` / `"network": "udp"` из ядра и JSON-профилей, а также протоколов `hysteria2`, `hysteria`, `tuic` и `masque`, поле `transport` приводится к `'quic'` (`NAIVE · TLS · QUIC`) с обратной совместимостью для ранее сохранённых подписок. В `pingProfile` для всех QUIC-узлов вместо проверки TCP-сокета (`Socket.connect`, возвращавшего таймаут на UDP-only серверах) выполняется отправка 1200-байтного пакета `RFC 9000 QUIC Long Header` (`Version Negotiation Probe`) по `RawDatagramSocket` и замер времени прихода ответного пакета от сервера по UDP.
- **Маршрутизация списков `.trs` («Списки»), сервисов и пользовательских правил через выбранную подписку или сервер (`RuntimeConfig.toJson`, `AppController.setRuleSetAction`, `RulesTab`):** в `resolveOutbound` добавлена поддержка целей `sub:<subscriptionId>` с автоматическим формированием выделенной `urltest`-группы `sub-grp-<id>` и регистрацией серверов подписки (включая объединённые группы и каскадные `chain_outbounds`). В интерфейс вкладки «Списки» (`_RuleSetTargetChip`), «Точечно по сервисам» и «Пользовательские правила» добавлено меню выбора маршрута (`_showRouteTargetPickerSheet`) с возможностью направить любой список или правило через конкретную подписку (с автовыбором внутри неё) или отдельный сервер.
- **Готовое правило прямой маршрутизации локальной сети (`BuiltInService.catalog`, `_CustomRulesSection`):** в раздел «Правила → Пользовательские правила» и каталог сервисов добавлен переключатель `Локальная сеть (LAN / Роутер / NAS) -> Напрямую` для частных подсетей (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `169.254.0.0/16`, `127.0.0.0/8`, `fc00::/7`, `fe80::/10`) и локальных доменных зон (`.local`, `.lan`, `.home.arpa`, `.internal`, `.router`).

## [0.0.18]

- **Фильтрация нулевых параметров и валидация `session_length` в `XHTTP` (`_formatXhttpRange`, `normalizeXhttpTransport`):** при разборе XHTTP-узлов с дефолтными нулевыми полями `extra` (`"sessionLength": 0`, `{"from": 0, "to": 0}`, `"0-0"`) нулевые и неположительные диапазоны и лимиты (`session_length`, `sc_max_each_post_bytes`, `sc_min_posts_interval_ms`, `x_padding_bytes`, `sc_stream_up_server_secs`, `sc_max_concurrent_posts`, `server_max_header_bytes`, `sc_max_buffered_posts`, `xmux.max_connections`, `xmux.h_keep_alive_period`) исключаются из конфигурации транспорта вместо записи `"0"`, что устраняет ошибку валидации ядра `transport.session_length: must be above 0`. Для диапазонов вида `"0-N"` нижняя граница приводится к `1`, а при малом верхнем пределе он автоматически расширяется до минимального пространства идентификаторов сессии ядра (`>= 2^24`).
- **Объединение нескольких подписок в единую группу (`SubscriptionEntry.mergedSubscriptionIds`, `AppController.saveCombinedSubscriptionGroup`, `RuntimeConfig.resolveAutoCandidates`, `ProfilesTab`):** добавлено создание объединённых групп подписок (`Объединить подписки в группу`), позволяющее собрать серверы из выбранных подписок и/или отдельных серверов в общий список со своим балансировщиком (`auto:<groupId>`), привязкой к типу сети (`Wi-Fi` / `Мобильная`) и собственными фильтрами исключения стран, протоколов и регулярных выражений. Исходные подписки остаются на месте и продолжают работать как вместе (через объединённую группу), так и по отдельности; обновление объединённой группы обновляет все входящие в неё подписки, а её удаление не затрагивает исходные подписки и их серверы.
- **Фильтрация серверов по регулярному выражению на включение и исключение (`includeRegex`, `excludeRegex` в `SubscriptionEntry` и `BalancerSettings`):** в настройки каждой подписки, объединённой группы и глобального балансировщика добавлены поля `Включить по регулярному выражению` и `Исключить по регулярному выражению` (с проверкой по названию, хосту, `SNI` и типу узла), что позволяет оставлять в пуле мобильной сети или подписки только серверы, соответствующие заданному шаблону или ключевому слову.

## [0.0.17]

- **Изоляция замыкания `Isolate.run` при разборе подписок (`AppController.fetchSubscription`):** замыкание `parseEngineNodesAsync` вынесено в статический метод `_parseEngineNodesStatic`, не захватывающий экземпляр `AppController` (`this`) с активными таймерами `dart:async._Timer`, что устраняет ошибку `Invalid argument(s): Illegal argument in isolate message: object is unsendable - Class: _Timer` при добавлении и обновлении подписок.
- **Нормализация диапазонов и числовых параметров `XHTTP` (`normalizeXhttpTransport`):** добавлен перевод значений с плавающей точкой (`"1000000.0"`, `"30.0"`, `"100.0-500.0"`, `[20.0, 80.0]`) в целочисленные строки для `sc_max_each_post_bytes`, `sc_min_posts_interval_ms`, `x_padding_bytes`, `sc_stream_up_server_secs` и целочисленный `sc_max_concurrent_posts`, что устраняет ошибку валидации конфигурации ядром (`invalid range "1000000.0": parse "1000000.0": invalid syntax`).
- **Сохранение иконки `Wi-Fi` в строке состояния на Android 15–17 (`TachyonVpnService`):** удалены вызовы `builder.setUnderlyingNetworks(...)` и `setUnderlyingNetworks(...)` в `NetworkCallback`, из-за которых системный `ConnectivityService` на Pixel / AOSP переносил валидацию портала на интерфейс `VPN` и скрывал индикатор `Wi-Fi` в статус-баре при активном туннеле.
- **Автоматическое переключение серверов по типу сети при ручном и фоновом запуске (`AppController`, `RuntimeConfig`, `MainActivity`, `WifiSsidHelper`, `TachyonTileService`, `TachyonAppWidget`):** исправлено чтение `subscriptionId` / `subscription_id` в `Profile.fromJson` и исключена перезапись `subscriptionId` отдельных серверов первой подпиской при старте в `_dedupProfiles`, из-за которой узлы `FPTN` дублировались внутри Wi-Fi-подписок и попадали в пул чужой сети; добавлена автоматическая миграция узлов `type == 'fptn'` в группу `FPTN`. В `MainActivity.currentNetworkType()` и `WifiSsidHelper.isWifiConnected()` приоритет отдан `ConnectivityManager.activeNetwork` с проверкой `NET_CAPABILITY_INTERNET`, а запуск из плитки быстрых настроек и виджета при активном контроллере передаёт команду `"connect"` в `AppController.toggleTunnel()` вместо загрузки прошлой сессии из `last-session.json`.
- **Автоматическое восстановление сессии при перезапуске удалённого узла или роутера (`AppController._startConnectWatchdog`):** добавлен фоновый сторожевой цикл (каждые `15 с`), который при падении скорости приёма до `0 Б/с` проверяет сквозную связность через локальный прокси ядра (`127.0.0.1:2080`) и после двух последовательных ошибок выполняет горячий перезапуск туннеля (`_restartActiveTunnel`) или переключение на следующий узел балансировщика.
- **Индивидуальные интервалы автообновления, фильтры стран и протоколов и `URL` проверки балансировщика (`SubscriptionEntry`, `BalancerSettings`, `ProfilesTab`, `HomeTab`):** добавлено расписание автообновления глобально и для каждой подписки (`1 ч`, `3 ч`, `6 ч`, `12 ч`, `24 ч` или своё время в минутах/часах), фильтры исключения стран и протоколов (`excludedCountries`, `excludedProtocols`) как в настройках каждой подписки, так и в глобальном балансировщике, а также выбор и ввод собственного `URL` проверки задержки (`204`).
- **Прямая маршрутизация российских сервисов и доменных зон (`RuntimeConfig`, `ListsRepository`):** для правила `ru -> direct` объединены списки `ru_domains.trs` и `ru_only_inside.trs`, добавлены суффиксы `.ru`, `.su`, `.рф`, `xn--p1ai` в `dns-direct` и маршруты, исключены базовые российские домены из `FakeIP` (`fakeip_filter`) и добавлен список `package_name` российских приложений и банков для прямого прохождения трафика на уровне пакетов Android.
- **Адаптивная верхняя панель вкладки «Профили» (`ProfilesTab`):** ряд кнопок действий в шапке обёрнут в горизонтальный `SingleChildScrollView` с компактными отступами для экранов с узкой шириной и увеличенным системным масштабом.

## [0.0.16]

- **Обновление подписок через активный VPN-туннель (`AppController.fetchSubscription`):** так как пакет приложения исключён из системного `TUN`-интерфейса (`addDisallowedApplication(packageName)` для исключения петель маршрутизации), прямые сокеты при поднятом VPN уходили напрямую через сеть мобильного оператора и сбрасывались при активных белых списках. Теперь при работающем туннеле (`_tunnel.status.isActive`) запросы подписок в первую очередь направляются через локальный прокси ядра (`127.0.0.1:2080`) с каскадом `User-Agent`, заголовками `X-HWID` и синтезом секции `[Peer]` из HTTP-заголовков `WireGuard` / `AmneziaWG`, и переходят к прямому соединению только при недоступности прокси.
- **Обновление подписок без разрыва VPN-сессии (`refreshSubscription` и `_restartActiveTunnel`):** из `refreshSubscription` удалён двойной вызов `toggleTunnel()` с паузой `800 мс`, который принудительно отключал VPN после каждого обновления подписки. В `_restartActiveTunnel` и `TachyonVpnService.stopCoreAndTunOnly` перезапуск конфигурации выполняется на лету через `bridge.start(...)` с синхронным ожиданием завершения рабочих потоков (`coreThread.join`, `protectThread.join`) без остановки `VpnService`, и вызывается только при фактическом изменении состава или параметров серверов подписки (`nodesChanged`).
- **Виртуализация списков серверов и подписок (`HomeTab`, `ProfilesTab`):** жадная отрисовка карточек `_ProfileTile` и `_DashboardServerTile` через `Column` заменена на `CustomScrollView` с `SliverList.builder`; при раскрытии подписок на 40+ серверов строятся только видимые во viewport строки.
- **Устранение утечки слушателей анимации и изоляция перерисовки циферблата (`_PowerDialState`):** создание `CurvedAnimation` перенесено из `AnimatedBuilder` в `initState()` с освобождением в `dispose()`; `CustomPaint` обёрнут в `RepaintBoundary` с прямой подпиской `_TachyonDialPainter(repaint: Listenable.merge(...))`, а секундный таймер длительности сессии вынесен в отдельный виджет `_SessionElapsedText`.
- **Селективные нотификаторы состояния и пул пинга (`AppController`, `TachyonApp`):** `MaterialApp` подписан только на `themeModeNotifier`, карточки трафика — на `trafficRevision`, а индикаторы задержки каждого сервера — на индивидуальные `serverRevisionOf(id)` с коалесцированием групповых уведомлений раз в `160 мс`. В `pingAllProfiles()` фиксированные пачки заменены на пул из 8 параллельных воркеров с общей очередью.
- **Атомарная запись настроек, кэш `WifiSsidHelper` и фоновый `lifecycleExecutor` (`SettingsStore`, `TachyonVpnService`, `MainActivity`):** сохранение `tachyon-settings.json` переведено на последовательную очередь с записью через `.tmp` и `saveDebounced` при сворачивании подписок; настройки домашнего Wi-Fi вынесены в отдельный `tachyon-wifi.json` с кэшированием по `(mtime, size)` в памяти; запуск и остановка ядра перенесены в фоновый `lifecycleExecutor`; разбор крупных подписок вынесен в `Isolate.run`, чтение `tachyon.log` переведено на `RandomAccessFile` с ротацией при превышении 2 МБ, а статистика ядра кэшируется в `TunnelStateHolder`.
- **Асинхронная докачка списков правил при старте туннеля (`toggleTunnel`):** вызов `ensureRequiredListsDownloaded()` перенесён в фоновый режим (`unawaited`) после запуска ядра, чтобы проверка отсутствующих `.trs`-списков не блокировала поднятие VPN на сетях с ограниченной связностью.
- **Индикация обновления подписок в UI (`home_tab.dart`, `profiles_tab.dart`):** кнопки обновления подписки на главном экране и в карточке группы отображают индикатор загрузки во время запроса и выводят уведомление с количеством полученных серверов или причиной сетевой ошибки.

## [0.0.15]

- **Конфигурационные файлы `AmneziaWG` 1.5 / 2.0 / 3.0 / 3.1 (`.conf`) и выбор файла:** добавлен системный выбор файлов (`.conf`, `.fptn`, `.json`, `.txt`) через `ACTION_OPEN_DOCUMENT`, приём файлов из внешних приложений (`ACTION_VIEW` / `ACTION_SEND`) и разбор всех параметров `AmneziaWG` (`S1`–`S4`, диапазонные `H1`–`H4`, пакеты `I1`–`I5` / `J1`–`J3`, `HeaderProtectionKey`, `ContentPaddingAddition`, `ID`, `IP`, `IB`, диапазонные таймеры `RekeyAfterTime` / `RekeyTimeout` / `RejectAfterTime` / `KeepaliveTimeout` / `PersistentKeepalive`, флаги `RandomTrailers` и `DisableCookies`). Исправлена передача `persistent_keepalive_interval` и `allowed_ips` внутрь объекта `peers[0]` при формировании конфигурации `endpoints`.
- **Группировка токенов `FPTN`, выбор серверов и собственный балансировщик (`auto:<subId>`):** серверы из токенов `fptn:` / `fptnb:` и `.fptn`-конфигураций объединяются в сворачиваемую карточку подписки со встроенным балансировщиком. При обновлении токена старые серверы группы автоматически заменяются новыми, а в диалоге настройки токена можно отметить галочками отдельные серверы для включения в группу и балансировщик.
- **Списки серверов для `Wi-Fi` и мобильной сети (`networkScope`):** добавлено разделение подписок и отдельных серверов по типу активной сети (`Все сети`, `Только Wi-Fi`, `Мобильная сеть`) с фильтрацией пула `auto:` и автоматическим переключением активного профиля при смене транспорта между `Wi-Fi` и сотовой сетью.
- **Управление `X-HWID` и метка времени обновления подписки:** в карточке подписки отображается время последнего успешного обновления (`updatedAt`), а в окне редактирования подписки добавлено поле индивидуального `X-HWID` с генератором случайного идентификатора и сбросом на системный `HWID`.
- **Очистка встроенных демонстрационных узлов:** удалён генератор встроенных публичных профилей (`free-warp` / `free-shard`), приложение работает исключительно с пользовательскими конфигурациями и подписками.

## [0.0.14]

- **Проверка TLS `ClientHello` -> `ServerHello` с фактическим `SNI` при замере задержки (`AppController.pingProfile`):** для всех TLS/Reality-профилей после установки TCP-соединения отправляется стандартный `ClientHello` с `SNI` профиля и проверяется приход валидного заголовка `ServerHello` (`0x16 0x03`). Узлы, на которых транзитные сетевые фильтры пропускают TCP `SYN-ACK`, но сбрасывают или замораживают сессию при проверке `SNI`, сразу помечаются как недоступные (`-1`).
- **Охват крупных подписок в балансировщике (`RuntimeConfig.resolveAutoCandidates` и `urltest`):** лимит кандидатов для групп `auto:` увеличен с `50` до `256` узлов, а в `build_candidate_pool` нативного балансировщика убрано усечение списка до первых 64 элементов перед фильтрацией, чтобы серверы в конце больших подписок гарантированно попадали в пул выбора.
- **Защита пула `urltest` от повисших после рукопожатия сессий (`tachyon-core`):** отключена перезапись `last_rtt_ms` временем TCP-коннекта `connect_index` в активных режимах балансировки; в `TrackedStream` разделены счётчики принятых и отправленных байт и добавлен таймер ожидания первого байта ответа (`4s`) с переводом узлов без входящего трафика в карантин; в `probe_all` добавлено немедленное переключение на первый ответивший узел по мере завершения сквозных HTTP-проб.
- **Синхронизация статусов узлов в UI (`_syncBalancerTelemetry`):** при активном балансировщике статус доступности серверов берётся по актуальному `rtt_ms` сквозной пробы без подстановки устаревшего `ewma_rtt_ms`, а отбракованные и карантинные узлы сразу отображаются как недоступные.

## [0.0.13]

- **Нативные балансировщики `tachyon-core v0.3.9`:** добавлена поддержка 12 алгоритмов балансировки (`stability`, `least_test`, `sticky`, `least_load`, `weighted`, `hedged`, `throughput`, `passive`, `priority`, `quota`, `round_robin`, `failover`), настроек пула кандидатов (`pool`, `pool_tolerance`, `sticky_hash`, `quota_mib`), включения конечных точек `WireGuard` / `AmneziaWG` в пулы `auto:` и отображения живой телеметрии узлов (`EWMA RTT`, джиттер, карантин, активные соединения) через JNI и C-FFI.
- **Проверка совместимости ядра:** минимальная требуемая версия нативного движка зафиксирована на `0.3.9` (`engine_v039_plus.stamp`), загрузка более старых сборок `libtachyon.so` заблокирована.
- **Плитка быстрых настроек и ярлыки лончера (Android):** добавлен фильтр `QS_TILE_PREFERENCES` на `MainActivity` (долгое нажатие на плитку в шторке открывает приложение вместо системной карточки «О приложении») и быстрые действия на иконке приложения (`shortcuts.xml`: запуск туннеля, остановка туннеля, режим `Desync`).
- **Адаптивная вёрстка списков профилей и подписок:** устранено переполнение кнопок управления в заголовке карточки подписки на узких экранах; три отдельные кнопки действий в строке сервера объединены в компактное контекстное меню.
- **Разделение и виртуализация вкладки «Правила»:** экран разбит на 3 раздела («Маршруты и сервисы», «Десинхронизация», «Каталог списков»); каталог `tachyon-lists` переведён на ленивый `ListView.builder` со сворачиваемыми категориями без одновременной отрисовки всех карточек.
- **Компактная компоновка вкладки «Настройки»:** экран разделён на 3 вкладки («Сеть и диагностика», «Туннель и Desync», «Система и бэкап»), сервисные карточки и инструменты собраны в двухколоночную сетку, переключатель темы и проверка конфигурации вынесены в верхнюю панель.

## [0.0.12]

- **Адаптивный `desync` и `tewfai` (`tachyon-core v0.3.3`):** включён персистентный кэш `experimental.cache_file` (`cache.db` на Android и в контейнере App Group на iOS) для сохранения обученных по `eTLD+1` рецептов `AdaptiveBrain` (`desync_adaptive`) и статуса `verified_32k` (`0-RTT` fast-path) между перезапусками туннеля.
- **Новые рецепты и методы маркировки пакетов (`fooling`):** добавлена поддержка пресета `multi_disorder` (7-точечная бисекция SNI в обратном порядке) и методов `badack`, `md5_badack`, `badseq_badack_badsum`, `hopbyhop`, `datanoack` в настройках, правилах и сканере стратегий (7x), а также передача `fake_sni` (`padencap`, `rndsni`) в конфигурацию ядра.
- **Протокол `tewfai://`:** поддержка параметров адаптивного морфинга, сегментации внешнего `ClientHello` (`desync=1`), ротации сессий (`rotate_secs`, `rotate_mb`) и `mtu` при разборе и экспорте ссылок.
- **Отключение резервных узлов (`WARP` и `SHARD`):** в настройках (`Параметры туннеля и системы`) и на карточке главного экрана добавлена возможность полностью скрыть блок бесплатных узлов и очистить сгенерированные списки `free-warp` / `free-shard`, чтобы они не занимали главный экран и список профилей.

## [0.0.11]

- **Навигация и прокрутка на Android TV / Google TV:** добавлены узлы фокуса (`FocusableTap`) и визуальная рамка активного элемента для всех чипов маршрутизации, переключателей `SwitchRow`, карточек правил и пунктов настроек с автопрокруткой экрана (`Scrollable.ensureVisible`) при перемещении по списку стрелками пульта ДУ (`D-pad`).
- **Корневая оболочка (`RootShell`):** убран `IndexedStack`, чтобы скрытые вкладки не перехватывали фокус пульта ДУ на телевизорах и ТВ-приставках.

## [0.0.10]

- **Режим «Домашний интернет» (Android 12–16 / iOS):** автоматическая постановка маршрутизации на паузу при подключении к доверенным Wi-Fi сетям (`NetworkCallback(FLAG_INCLUDE_LOCATION_INFO)`, `BroadcastReceiver`, кэш `BSSID → SSID`) и автоматический запуск туннеля при выходе из домашней сети.
- **Ядро `tachyon-core v0.3.2`:** поддержка ссылок `happ://crypt5`, `v2raytun://crypt`, зашифрованных ответов с `Encrypt-Tag` и дефолт `session_table: hex` для `XHTTP` при заданном `session_length`.
- **Замер задержки (Ping):** DNS-резолвинг вынесен за пределы таймера; TCP-пинг замеряет чистый 1-RTT без TLS-рукопожатия до стороннего домена.
- **Обновление поверх установленной версии:** единая подпись APK ключом `tachyon.keystore` и сквозной `versionCode` во всех сборочных профилях.

## [0.0.7]

- **Интерфейс:** переработана главная панель и навигация в графитовой теме (`#0A0B0D` / `#121418`), табличный шрифт для счётчиков трафика и пинга, убраны фоновые анимации в режиме простоя.
- **Android TV (`Leanback`):** поддержка навигации с пульта ДУ (`D-Pad`) и локальный HTTP-сервер с QR-кодом для импорта подписок и профилей по домашней сети.
- **Обновление из приложения:** раздельные загрузчики обновления нативного ядра `libtachyon.so` и установочного пакета APK с проверкой через `FileProvider`.
- **Ядро `tachyon-core v0.3.1`:** стабильная работа `NaiveProxy` с `UDP-over-TCP (UoT)`, поддержка `Hysteria2 Salamander + Gecko` и расширенный парсер подписок.

## [0.0.6]

- **Единый конвейер сборки JNI:** библиотеки `libtachyon-arm64-v8a.so`, `libtachyon-armeabi-v7a.so` и `libtachyon-x86_64.so` собираются в основном конвейере `tachyon-core` с поддержкой инструкций `ARMv8 Crypto` и выравниванием сегментов `16 KB` под Android 15+.
- **Горячее обновление ядра:** загрузка свежего `libtachyon.so` в `code_cache/engine` с проверкой совместимости `dlopen` и автоматическим перезапуском сервиса.

## [0.0.5]

- **Загрузка и разбор подписок через `tachyon-core`:** нативный каскад `User-Agent`, передача `X-HWID`, расшифровка контейнеров `Happ` (`crypt3` / `crypt4`), `Amnezia vpn://` и `WireGuard / AmneziaWG INI`.
- **Маршрутизация по категориям `tachyon-lists`:** прямая загрузка бинарных списков `.trs` с отображением в память (`mmap`).

## [0.0.4]

- **Переход на `tachyon-core v0.2.9`:** устранена утечка памяти в пуле соединений `XHTTP (HTTP/2 / XMUX)`, исправлено согласование `VLESS + REALITY`.
- **Цепочки прокси (`detour` / `dialerProxy`):** импорт массивов конфигураций `Xray` с многозвенными маршрутами и нормализацией отпечатков `uTLS`.
