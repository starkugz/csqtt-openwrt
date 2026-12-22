[![Поддержать проект · USDT](https://img.shields.io/badge/%D0%9F%D0%BE%D0%B4%D0%B4%D0%B5%D1%80%D0%B6%D0%B0%D1%82%D1%8C%20%D0%BF%D1%80%D0%BE%D0%B5%D0%BA%D1%82-USDT-e83e8c?style=for-the-badge&logo=tether&logoColor=white)](https://github.com/starkugz/csqtt-openwrt/blob/main/docs/common/support.md)

| Сеть | Адрес USDT |
|---|---|
| <img src="https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/ton/info/logo.png" width="18" height="18" alt="TON"> TON | `UQBnHRqEArYe9Bcr9IEnowbUIMbqhqFXaazyexZ526-UFmFq` |
| <img src="https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/tron/info/logo.png" width="18" height="18" alt="Tron / TRC-20"> Tron / TRC-20 | `TPRwuz9935hxvKWHDoaP8ZLNA4zxj5N9kH` |
| <img src="https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/ethereum/info/logo.png" width="18" height="18" alt="Ethereum / ERC-20"> Ethereum / ERC-20 | `0x7AF71AE59473950C35Cbbe0C5bdE1EA2F0760AdF` |
| <img src="https://raw.githubusercontent.com/trustwallet/assets/master/blockchains/solana/info/logo.png" width="18" height="18" alt="Solana / SPL"> Solana / SPL | `4QAEDtzTnX57vah1cG7j7XTAqei6j1opZw9Kb5LLH9bH` |

# CSQTT для OpenWrt

[![Release](https://img.shields.io/github/v/release/starkugz/csqtt-openwrt?label=release&color=2583e9)](https://github.com/starkugz/csqtt-openwrt/releases/latest)
[![OpenWrt](https://img.shields.io/badge/OpenWrt-24.10%20%7C%2025.12-00a6c4)](docs/v2.5/install.md#пакеты-openwrt)
[![Architectures](https://img.shields.io/badge/CPU-AArch64%20%7C%20ARMv7%20%7C%20x86--64%20%7C%20MIPSel-6366f1)](docs/v2.5/install.md#пакеты-openwrt)
[![License](https://img.shields.io/badge/License-PolyForm%20Noncommercial-80a820)](LICENSE)

Туннель CSQTT для OpenWrt с панелью LuCI. Ядро CSQTT 2.5.3. Панель CSQTT 3.0.
Сервер CSQTT 2.5.3 для Linux/VPS. Настройка серверов, управление подключением
и обновления в LuCI.

**VK Teams и VK Auto** — выберите основной и резервный источники TURN в панели 3.0.
При сбоях ядро 2.5.3 может переключиться на резерв и автоматически вернуться к основному источнику.

[Возможности панели и примеры настройки](docs/v2.5/luci.md) · [Обновление и откат](docs/v2.5/update.md)

## Роутер OpenWrt

Выполните по SSH от root. В меню можно выбрать ядро, панель или комплект.
Сервер на роутер не устанавливается.

**Текущий комплект: ядро CSQTT 2.5.3 и панель CSQTT 3.0.**

```sh
wget -T 30 -qO- https://raw.githubusercontent.com/starkugz/csqtt-openwrt/main/install.sh | ash
```

Выберите **пункт 1** для установки или обновления панели 3.0 вместе с ядром 2.5.3.
VK Teams работает на стороне клиента. Если у вас уже есть совместимый сервер CSQTT 2.5.3, для VK Teams его переустанавливать не нужно.

Установить только панель 3.0 при уже установленном ядре:

```sh
wget -T 30 -qO- https://raw.githubusercontent.com/starkugz/csqtt-openwrt/main/install.sh | ash -s -- 3.0
```

Обновить ядро и панель без меню с автоматическим подтверждением:

```sh
wget -T 30 -qO- https://raw.githubusercontent.com/starkugz/csqtt-openwrt/main/install.sh | ash -s -- update --set both --yes
```

[Инструкция CSQTT 2.5.3](docs/v2.5/README.md) · [Диагностика установки и импорта](docs/v2.5/troubleshooting.md#установка-и-импорт-профиля).

## Сервер Linux / VPS

Выполните от root на Linux с systemd. Сервер CSQTT 2.5.3 ставится отдельно
от клиента; установщик предложит подходящую версию сервера.

```sh
curl -fsSL https://raw.githubusercontent.com/starkugz/csqtt-openwrt/main/install.sh | sh
```

Если вы вошли обычным пользователем и используете `sudo`, замените `| sh` на `| sudo sh`.

[Инструкция OpenWrt](docs/v2.5/install.md) ·
[Инструкция VPS](docs/v2.5/server.md) ·
[Все инструкции](docs/README.md) ·
[Пакеты APK/IPK](https://github.com/starkugz/csqtt-openwrt/releases/latest)

Ядро — amurcanov.
[Лицензия](LICENSE) · [Уведомления](NOTICE.md)
