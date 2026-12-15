# Установка Tachyon Proxy на iPhone и iPad (iOS / iPadOS 15–27)

`tachyon-proxy-ios.ipa` устанавливается на обычные (стоковые) устройства **без джейлбрейка** и поддерживается на актуальных версиях **iOS / iPadOS 15–27**.

---

## 1. Технические требования и сертификат подписи

Внутри `tachyon-proxy-ios.ipa` находятся два компонента:
- `Runner.app` — основной пользовательский интерфейс приложения;
- `PacketTunnelExtension.appex` — системное сетевое расширение `NEPacketTunnelProvider`, создающее виртуальный интерфейс `utun`.

Для запуска системного туннеля Apple требует, чтобы оба бинарных компонента были подписаны сертификатом (`.p12`) и профилем подготовки (`.mobileprovision`), в которых присутствует право:

```text
com.apple.developer.networking.networkextension = ["packet-tunnel-provider"]
```

Что это означает на практике:
1. **Бесплатный Apple ID (Personal Team)** не выдаёт право `packet-tunnel-provider`. При установке с бесплатным профилем приложение откроется, но система не позволит запустить туннель.
2. Для полноценной работы нужен один из вариантов:
   - сертификат `.p12` + `.mobileprovision` от собственного аккаунта **Apple Developer** (до 100 устройств на год);
   - индивидуальный сертификат подписи под конкретный **UDID** устройства (`.p12` + `.mobileprovision`) с включённым правом `Network Extensions`;
   - **TrollStore** (только для совместимых версий iOS 14.0–16.6.1 и 17.0, где работают встроенные ad-hoc права).
3. Право `com.apple.security.application-groups` (`group.app.tachyon.proxy`) **не обязательно**. Если его нет в вашем `.mobileprovision`, `tachyon-ios-installer` автоматически исключит его из `entitlements`, а приложение переключится на передачу конфигурации и списков `.trs` через `NETunnelProviderProtocol.providerConfiguration` и `sendProviderMessage`.


iOS ограничивает размер сохраняемого VPN-профиля (`NETunnelProviderProtocol.providerConfiguration`) 512 КиБ. При отсутствии App Groups крупные списки `.trs` автоматически передаются расширению чанками через `sendProviderMessage` и кэшируются локально внутри расширения, не переполняя системный профиль. Если сама JSON-конфигурация превышает 512 КиБ, приложение покажет точную подсказку по её уменьшению.

При сборке со своей командой Apple Developer рекомендуется добавить один и тот же App Group в права Runner и PacketTunnelExtension и пересоздать профили подготовки для обоих компонентов. Если идентификатор группы отличается от `group.app.tachyon.proxy`, добавьте строковый ключ `TachyonAppGroupIdentifier` с этим идентификатором в оба `Info.plist` перед сборкой и подписью. Приложение передаст расширению пути к спискам в общем контейнере без копирования по IPC.

---

## 2. Установка через `tachyon-ios-installer` (рекомендуемый способ)

`tachyon-ios-installer` — универсальный кроссплатформенный установщик любых `.ipa` для Windows, macOS и Linux в фирменном интерфейсе Tachyon (тёмная и светлая темы). Он работает как с `tachyon-proxy` (быстрый пресет в один клик), так и с любыми сторонними `.ipa`:
- автоматически разбирает `Info.plist`, вложенные расширения (`PlugIns/*.appex`) и определяет, нужно ли приложению право `NetworkExtension`;
- позволяет изменить имя на экране и `Bundle ID` (для установки клона или под явный профиль), включить доступ к документам в «Файлах» (`UIFileSharingEnabled`), снять ограничение `UISupportedDevices` и при необходимости удалить вложенные расширения (`PlugIns`);
- хранит локальные комплекты сертификатов (`.p12` + `.mobileprovision`) в менеджере профилей, чтобы не выбирать файлы при каждой установке;
- показывает установленные пользовательские приложения на iPhone с поиском и удалением.

> Для **обычных** сторонних `.ipa` (без сетевого туннеля) подойдёт любой действующий сертификат и профиль без `NetworkExtension`. Право `com.apple.developer.networking.networkextension` необходимо только пакетам с `NEPacketTunnelProvider` (включая `tachyon-proxy`).

### Шаг 1. Скачайте установщик

- **Windows (`x86_64`):** `https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-ios-installer-windows-x86_64.exe`
- **macOS (`arm64`):** `https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-ios-installer-macos-arm64`
- **Linux (`x86_64`):** `https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-ios-installer-linux-x86_64`

На macOS и Linux выдайте права на запуск:

```bash
chmod +x tachyon-ios-installer-*
```

### Шаг 2. Установка системного драйвера (автоматически)

Если драйвер ещё не установлен, `tachyon-ios-installer` покажет вверху кнопку **«Установить драйвер автоматически»** (или выполните команду `tachyon-ios-installer setup-driver`):
- **Windows:** установщик сам скачает официальный пакет Apple, извлечёт из него только системные драйверы `AppleApplicationSupport64.msi` + `AppleMobileDeviceSupport64.msi` (без самого iTunes) и установит их в один запрос UAC.
- **Linux:** установит пакет `usbmuxd` через системный пакетный менеджер и запустит службу.
- **macOS:** поддержка встроена в систему, дополнительная установка не требуется.

### Шаг 3. Выбор способа подписи в интерфейсе

1. **Apple ID (авто)** — введите логин и пароль (плюс 6-значный код 2FA). Сертификат создаётся автоматически:
   - на бесплатном Apple ID подходит для **любых обычных `.ipa`** (до 3 приложений, срок 7 дней; право `NetworkExtension` не выдаётся, для частых установок лучше использовать запасной аккаунт);
   - на платном Apple Developer (\$99/год) подпись действует 1 год и поддерживает `NetworkExtension`.
2. **App Store Connect API (`.p8`)** — во вкладке «Сертификаты» можно один раз указать Issuer ID, Key ID и файл `AuthKey_*.p8` от своего аккаунта Apple Developer: установщик сам зарегистрирует UDID подключённого iPhone, выпустит `.p12` + `.mobileprovision` (включая `NetworkExtension` для `Tachyon Proxy`) и сохранит комплект локально.
3. **Готовый `.p12` + `.mobileprovision`** — загрузка индивидуального сертификата под UDID вручную или выбор сохранённого комплекта.

### Шаг 3. Подключите iPhone и выполните установку

1. Запустите `tachyon-ios-installer` (на Windows можно двойным кликом — откроется локальный веб-интерфейс в браузере по адресу `http://127.0.0.1:<порт>`).
2. Подключите iPhone или iPad кабелем USB и разблокируйте экран.
3. Если на iPhone появился запрос **«Доверять этому компьютеру?»**, нажмите **«Доверять»** и введите код-пароль. В интерфейсе установщика при необходимости нажмите **«Доверять (Pair)»**.
4. В блоке устройства отобразится модель, версия iOS и **UDID** (можно скопировать одной кнопкой, если нужно выпустить профиль под этот UDID).
5. В блоке пакета оставьте вариант **«Последний релиз с GitHub»** или укажите локальный `.ipa`.
6. Выберите файлы `.p12` (введите пароль, если он задан) и `.mobileprovision`.
   - Если у вас **один wildcard-профиль** (`*`), второго файла не требуется.
   - Если профиль **явный** (выписан на конкретный Bundle ID без `*`), раскройте блок **«Дополнительные параметры»** и укажите второй `.mobileprovision` для расширения (с идентификатором `<BundleID>.PacketTunnel`).
7. Нажмите **«Проверить»**, чтобы убедиться, что:
   - сертификат совпадает с профилем и не истёк;
   - UDID устройства включён в профиль;
   - присутствует право `packet-tunnel-provider`.
8. Нажмите **«Подписать и установить на iPhone»** и дождитесь завершения передачи пакета.

### Шаг 4. Включите «Режим разработчика» (iOS 16–27)

Если после установки при открытии приложения система просит включить Режим разработчика:
1. Откройте на iPhone **Настройки → Конфиденциальность и безопасность → Режим разработчика** (если пункт скрыт, нажмите в установщике кнопку **«Показать Режим разработчика»** или переподключите устройство).
2. Включите переключатель и подтвердите перезагрузку iPhone.
3. После перезагрузки подтвердите включение на экране устройства.

### Шаг 5. Первый запуск

Откройте **Tachyon Proxy**, добавьте профиль подключения или подписку и включите туннель. При первом запуске iOS запросит разрешение на добавление конфигурации VPN — подтвердите его код-паролем или Face ID / Touch ID.

---

## 3. Установка и обновления с iPhone через Feather / ESign (`apps.json`)

Если у вас уже установлен **Feather**, **ESign**, **AltStore** или **SideStore** с настроенным сертификатом подписи (поддерживающим `NetworkExtension`), добавьте источник репозитория в приложение:

```text
https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/apps.json
```

При каждом выходе новой версии в релизах `tachyon-proxy` файл `apps.json` обновляется автоматически.

---

## 4. Установка через TrollStore (iOS 14.0–16.6.1 / 17.0)

1. Скачайте [`tachyon-proxy-ios.ipa`](https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-proxy-ios.ipa) прямо на устройство.
2. Откройте файл в **TrollStore** и подтвердите установку.
3. Переподпись не требуется: в бинарники уже вшиты ad-hoc entitlements для `Runner.app` и `PacketTunnelExtension.appex`.

---

## 5. Справочник CLI `tachyon-ios-installer`

Все операции доступны также из терминала (удобно для автоматизации или скриптов):

```bash
# Запустить веб-интерфейс (поведение по умолчанию без аргументов)
tachyon-ios-installer ui --port 8080

# Автоматически установить системный драйвер Apple (Windows / Linux)
tachyon-ios-installer setup-driver

# Показать метаданные и расширения внутри любого .ipa файла
tachyon-ios-installer ipa-info app.ipa

# Войти по Apple ID (без .p12) и сразу установить любой .ipa на iPhone
tachyon-ios-installer apple-id-install --email user@icloud.com --ipa app.ipa

# Выпустить и сохранить комплект .p12 + .mobileprovision через App Store Connect (.p8)
tachyon-ios-installer asc-provision --issuer-id <ISSUER_UUID> --key-id <KEY_ID> --p8 AuthKey.p8 --with-network-extension --remember-password

# Показать подключённые устройства, UDID и статус Режима разработчика
tachyon-ios-installer devices

# Список приложений на подключённом iPhone и удаление по Bundle ID
tachyon-ios-installer apps
tachyon-ios-installer uninstall --bundle-id com.example.app

# Выполнить сопряжение (Trust / Pair)
tachyon-ios-installer pair

# Показать или активировать Режим разработчика
tachyon-ios-installer devmode --reveal
tachyon-ios-installer devmode --enable

# Проверить .p12 и .mobileprovision без установки (опционально — для конкретного .ipa)
tachyon-ios-installer inspect --p12 cert.p12 --profile app.mobileprovision --ipa app.ipa --udid <UDID>

# Подписать любой .ipa (или релиз Tachyon Proxy, если --ipa не указан) и сохранить в файл
tachyon-ios-installer sign --p12 cert.p12 --profile app.mobileprovision --ipa app.ipa --output signed.ipa --file-sharing --remove-device-limit

# Подписать и сразу установить на подключённый iPhone (с удалением вложенных расширений --strip-plugins)
tachyon-ios-installer install --p12 cert.p12 --profile app.mobileprovision --ipa app.ipa --strip-plugins
```

---

## 6. Решение типовых проблем

| Сообщение / симптом | Причина и действие |
|:---|:---|
| `Служба usbmuxd недоступна` | На Windows установите «Устройства Apple» / iTunes; на Linux запустите `sudo systemctl enable --now usbmuxd`. Переподключите USB-кабель. |
| `Устройство не сопряжено` / `PasswordProtected` | Разблокируйте экран iPhone, нажмите «Доверять этому компьютеру» и выполните `Pair`. |
| `UDID устройства не найден в профиле` | Текущий `.mobileprovision` выписан без UDID этого iPhone. Перевыпустите профиль с добавлением UDID из карточки устройства. |
| `Отсутствует право packet-tunnel-provider` | Сертификат или профиль создан без `NetworkExtension`. Приложение без этого права не сможет поднять системный туннель. |
| `DeveloperModeDisabled` | Включите **Настройки → Конфиденциальность и безопасность → Режим разработчика** и перезагрузите iPhone. |
| `ApplicationVerificationFailed` (`0xE8008015` / `0xE8008016`) | Сертификат отозван, истёк срок действия, либо для явного (не wildcard) профиля не передан второй `.mobileprovision` для `<BundleID>.PacketTunnel`. |
| `Не совпадают Bundle ID` | Основное приложение и `PacketTunnelExtension.appex` обязаны иметь префикс вида `com.example.app` и `com.example.app.PacketTunnel` соответственно. |
