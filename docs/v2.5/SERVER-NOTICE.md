# Уведомления и лицензия — серверное ядро CSQTT 2.5.3

Каталог содержит снимок серверного ядра CSQTT 2.5.3 из донорского проекта
(<https://github.com/Afteroid/csqttr>, коммит
`84a2ce84dd4ac0716ceabd1b9a9ae455e6e86806`). Наши изменения перенесены по
смыслу и сохраняют происхождение и уведомления донора.

## Применимая лицензия

Применимый документ — **PolyForm Noncommercial License 1.0.0** (файл `LICENSE`
рядом с этим файлом — каноническая копия проекта). Обязательные уведомления:

> Required Notice: Copyright 2026 amurcanov.
> Required Notice: Commercial use of CSQTT requires a separate written license
> from the licensor.
> Required Notice: Redistributions and derivative works must retain attribution
> to the original CSQTT project and these notices.

Серверное ядро распространяется на тех же условиях. Лицензия относится к
проекту CSQTT и **не** является лицензией всего набора (клиент/OpenWrt/LuCI/
панель); наша работа не перелицензирует CSQTT. Коммерческие права не
предоставляются.

## Сторонние компоненты

Rust-компоненты, статически входящие в серверные исполняемые файлы,
перечислены в [`THIRD-PARTY-NOTICES.md`](https://github.com/starkugz/csqtt-openwrt/releases/download/v2.5.3-panel-3.0/THIRD-PARTY-NOTICES.md) в составе
выпуска: версия, объявленная лицензия, источник и тексты лицензий. Общие
обязательные уведомления и атрибуция — в [`NOTICE.md`](../../NOTICE.md) и
[`LICENSE`](../../LICENSE).

## Расхождение метаданных донора

`rust-server/Cargo.toml` донорского снимка объявляет `license = "Unlicense"`,
а корневой `LICENSE` — PolyForm Noncommercial 1.0.0. Расхождение существовало
до этого выпуска и сохранено как есть для правдивости происхождения; оно не
меняет применимый лицензионный документ (`LICENSE`) и не является основанием
считать серверное ядро общественным достоянием.
