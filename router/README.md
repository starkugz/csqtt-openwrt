# CSQTT для OpenWrt

```sh
wget -T 30 -qO- https://raw.githubusercontent.com/starkugz/csqtt-openwrt/main/install.sh | ash
```

Меню предлагает **ядро CSQTT 2.5.3** и **панель CSQTT 3.0**, только ядро, только панель или
удаление компонентов. Архитектура и линия OpenWrt определяются автоматически,
SHA-256 пакетов и установщика проверяются, конфигурация и профили сохраняются.
Пакеты APK/IPK находятся в [актуальном выпуске](https://github.com/starkugz/csqtt-openwrt/releases/latest),
состав — в [MANIFEST.txt](../docs/v2.5/MANIFEST.txt). Подробности —
[инструкция](../docs/v2.5/install.md), [обновление и откат](../docs/v2.5/update.md).
