# Supermicro X9DRW-7/iTPF: исправление `ACPI_BIOS_ERROR` для Windows Server 2025

Плата: **Supermicro X9DRW-7/iTPF rev 1.01**, BIOS **3.3** (11/09/2018).
Проверенная конфигурация: 2 × Intel Xeon E5-2697 v2, Windows Server 2025, загрузка в **native UEFI**.

Windows Server 2012/2016/2019/2025 на штатных таблицах ACPI этой платы падают с
`ACPI_BIOS_ERROR` (`0x000000A5`). Причина — невалидные конструкции в DSDT/SSDT BIOS 3.3,
которые Windows 8+ проверяет строже, чем Windows 7/2008 R2.

**BIOS не прошивается и не изменяется.** Исправленные таблицы ACPI подставляются
загрузчиком **OpenCore 1.0.8** до старта Windows. OpenCore ставится на внутренний
EFI System Partition (ESP), `Windows Boot Manager` и BCD при этом остаются на месте;
в UEFI добавляется отдельная запись `OpenCore`, которая ставится первой.

> Важно: Windows должна быть установлена в режиме **UEFI/GPT**, а загрузка должна идти
> **через OpenCore**. Прямой запуск `Windows Boot Manager` из firmware обходит патч ACPI
> и снова приводит к `0x000000A5`. Режим Legacy/CSM для этого решения не нужен.

---

## Что лежит в репозитории

```text
opencore/EFI/BOOT/BOOTX64.EFI       загрузчик OpenCore (UEFI launcher)
opencore/EFI/OC/                    OpenCore 1.0.8 + config.plist + драйверы + ACPI
opencore/EFI/OC/ACPI/DSDT.aml       исправленный DSDT (42020 байт)
opencore/EFI/OC/ACPI/SSDT-CpuPm.aml исправленный CpuPm SSDT (808353 байта)
opencore/LICENSE.txt                лицензия OpenCore (BSD-3-Clause)
acpi/DSDT.aml, acpi/SSDT-CpuPm.aml  те же ACPI-таблицы отдельно
acpi/DSDT-fixed.dsl, SSDT-fixed.dsl исходники для аудита
scripts/install-opencore-on-system-disk.ps1  установка OpenCore на внутренний ESP
scripts/configure-opencore-default.ps1       Timeout=2, выбор записи по умолчанию, BootOrder
scripts/patch-acpi.py               повторное применение ACPI-патчей к свежему acpidump
checksums.txt                       SHA-256 основных файлов
```

`opencore/EFI` — готовый к копированию набор. В `config.plist` уже включены:

- `ACPI -> Add`: `DSDT.aml`, `SSDT-CpuPm.aml`;
- `ACPI -> Delete`: оригинальный SSDT `CpuPm`;
- драйверы: `OpenRuntime.efi`, `OpenNtfsDxe.efi`;
- `Misc -> Boot -> Timeout = 2`;
- `Misc -> Security -> AllowSetDefault = true`;
- `UEFI -> Quirks -> RequestBootVarRouting = true`;
- `ScanPolicy = 0`, Secure Boot model отключён.

Конфиг проверен `ocvalidate` 1.0.8: ошибок нет.

---

## Что было не так в ACPI

Таблицы сняты с живой платы (`/sys/firmware/acpi/tables`) и разобраны `iasl`.

| Проблема | Кол-во | Почему ломает Windows 8+ |
|---|---:|---|
| `Name (_UID, "PCI0-CP000")` внутри `Processor()` | 120 | Для `Processor._UID` требуется целое число. |
| `_PLD` как `Package (0x10)` из 16 чисел | 16 | Windows 8+ USB-стек ожидает `Buffer`; старый Package приводит к `ACPI_BIOS_ERROR`. |
| `_PSS` с `Return (Package (0x01) { Zero })` | 48 | Мёртвая ветка, но таблица формально невалидна. |
| `Length = 0xFDFC0000` при `Min=0x02000000`, `Max=0xFFDFFFFF` | 2 | Длина больше окна `_CRS`; исправлено на `0xFDE00000`. |
| `HEC2._INI` → `LoadTable("PRAD", ...)` | 1 | На Windows 8+ `_OSC`/`_OSI("Processor Aggregator Device")` выставляет `PURE=1`, после чего `HEC2._INI` пытается загрузить отсутствующую таблицу `PRAD`. Windows получает `STATUS_OBJECT_NAME_NOT_FOUND` (`0xC0000034`) и падает в `0xA5` с Parameter 1 = `0x03`, Parameter 4 = `_INI`. |

Исправления в `scripts/patch-acpi.py`:

- все 120 `Processor._UID` заменены на целые (`ProcID`);
- 16 необязательных блоков `_PLD` удалены;
- 48 методов `_PSS` теперь всегда возвращают валидный `NPSS`;
- две длины placeholder-ов исправлены на `0xFDE00000`;
- метод `MOSC` обнулён (`Return (Zero)`), чтобы `PURE` оставался `0` и `HEC2._INI`
  не вызывал `LoadTable("PRAD", ...)`.

OEM ID/Table ID сохранены: DSDT — `SUPERM` / `SMCI--MB`, SSDT — `INTEL` / `CpuPm`.

---

## Установка: пошагово

### Что понадобится

- USB-флешка (лучше 16 ГБ и больше) для установщика Windows Server 2025.
- Образ Windows Server 2025 (ISO).
- Доступ к серверу и его UEFI boot menu (F11 на Supermicro).
- Secure Boot лучше держать **выключенным** (OpenCore не подписан).

### Шаг 1. Подготовить USB с установщиком Windows и OpenCore

1. Создайте загрузочный UEFI/GPT USB с Windows Server 2025, например через Rufus:
   - схема разделов **GPT**, целевая система **UEFI (non-CSM)**, файловая система **FAT32**.
   - Если `install.wim` больше 4 ГБ, разделите его в `sources` на `install.swm` + `install2.swm`
     (в Windows это делает `dism /Split-Image /ImageFile:... /SWMFile:... /FileSize:3800`,
     после чего `install.wim` на флешке нужно убрать, оставив `.swm`).
2. Скопируйте на USB:
   - `opencore\EFI\OC` → `\EFI\OC`
   - `opencore\EFI\BOOT\BOOTX64.EFI` → `\EFI\BOOT\BOOTX64.EFI`
     (заменяет стандартный загрузчик установщика Microsoft на флешке).
3. Не трогайте на USB `\EFI\Microsoft\Boot\bootmgfw.efi` и `\EFI\Microsoft\Boot\BCD` —
   через них OpenCore запускает установщик Windows.

Можно также скопировать папку `scripts\` с этого репозитория на флешку — она понадобится
позже из Windows.

### Шаг 2. Загрузиться с OpenCore USB и установить Windows

1. В BIOS/UEFI включите **native UEFI** (Legacy/CSM не нужен), Secure Boot — Disabled.
2. При включении сервера откройте boot menu (F11) и выберите загрузку с USB в режиме **UEFI**
   (например `UEFI: SanDisk ...`).
3. Появится текстовое меню OpenCore. Выберите запись установщика Windows
   (`Windows` / `Windows Boot Manager` с USB). Если записей Windows несколько — попробуйте
   ту, которая запускает `Windows Setup`; после установки на внутреннем диске появится ещё
   одна запись Windows, уже установленной системы.
4. Установите Windows Server 2025 в режиме **UEFI/GPT**:
   - «Выборочная установка»;
   - при необходимости Shift+F10 → `diskpart` → `clean` → `convert gpt`
     (⚠️ `clean` уничтожает данные на выбранном диске);
   - создайте разделы и продолжите установку.
5. После первой перезагрузки снова загрузитесь с **OpenCore USB** (F11 → UEFI USB) и выберите
   в меню OpenCore уже установленную Windows на внутреннем диске. Не давайте firmware
   загрузить `Windows Boot Manager` с диска напрямую — на этом этапе в Windows ещё не
   установлен OpenCore, и прямой запуск может снова дать `0x000000A5`.

### Шаг 3. Установить OpenCore на внутренний ESP из Windows

Загрузитесь в Windows **через OpenCore USB** (USB оставьте подключённой). Откройте
PowerShell от имени администратора.

Если скрипты скопированы на USB (например, `D:`):

```powershell
powershell -ExecutionPolicy Bypass -File D:\scripts\install-opencore-on-system-disk.ps1
powershell -ExecutionPolicy Bypass -File D:\scripts\configure-opencore-default.ps1
```

`install-opencore-on-system-disk.ps1`:

- сам находит флешку с `EFI\OC\OpenCore.efi`, `config.plist`, `ACPI\DSDT.aml`,
  `SSDT-CpuPm.aml`, `EFI\BOOT\BOOTX64.EFI` (при необходимости укажите флешку:
  `-SourceDrive D:`);
- находит и временно монтирует EFI System Partition системного диска;
- копирует `EFI\OC` и `EFI\BOOT\BOOTX64.EFI` на внутренний ESP;
- не трогает `\EFI\Microsoft\Boot\bootmgfw.efi` и BCD;
- создаёт/переиспользует UEFI-запись `OpenCore`, прописывает ей путь
  `\EFI\BOOT\BOOTX64.EFI` и ставит первой в BootOrder.

`configure-opencore-default.ps1`:

- ставит в `config.plist`: `Timeout = 2`, `ShowPicker = true`, `AllowSetDefault = true`,
  `RequestBootVarRouting = true`;
- выставляет порядок UEFI: `OpenCore`, затем `Windows Boot Manager`, затем остальные.

Оба скрипта рассчитаны на Windows PowerShell 5.1+ и требуют прав администратора.

### Шаг 4. Первая загрузка без флешки и выбор рабочей записи

1. Выньте USB-флешку.
2. Перезагрузите сервер. Должно появиться меню OpenCore (текстовое).
3. **Сразу нажмите стрелку** (вверх/вниз), чтобы остановить 2-секундный отсчёт.
4. Выберите запись Windows, которая реально загружается (ту, что вы проверяли), и нажмите
   `Ctrl+Enter`. Если `Ctrl` не определяется — зажмите `=` и нажмите `Enter`.
5. OpenCore запомнит выбранную запись как запись по умолчанию. Дальше при каждом включении
   будет 2 секунды и автоматическая загрузка этой Windows.

Если после вынимания флешки осталась одна запись Windows, она и так загрузится через
2 секунды; `Ctrl+Enter` всё равно полезно нажать один раз для явного сохранения выбора.

### Проверка

- В PowerShell: `bcdedit /enum firmware` — запись `OpenCore` должна быть первой
  (в `displayorder`), путь `\EFI\BOOT\BOOTX64.EFI`.
- На ESP должны лежать `\EFI\OC\...` и `\EFI\BOOT\BOOTX64.EFI`, а
  `\EFI\Microsoft\Boot\bootmgfw.efi` и BCD — остаться на месте.
- После перезагрузки без USB должно появляться меню OpenCore и через 2 секунды стартовать
  Windows Server 2025 без `ACPI_BIOS_ERROR`.

---

## Частые проблемы

### В меню OpenCore две записи Windows, первая не запускается

Обычно вторая запись — это загрузчик установщика с USB (`\EFI\Microsoft\Boot\bootmgfw.efi`
на флешке) или старая запись. Выньте USB. Выберите рабочую Windows и нажмите `Ctrl+Enter`
(или `=` + `Enter`) — OpenCore сохранит её как запись по умолчанию.

### `Ctrl+Enter` не срабатывает

Используйте альтернативу: зажмите клавишу `=` (она же `+`) и нажмите `Enter`.
Это штатный способ OpenCore для firmware, где модификаторы не определяются.

### После обновления Windows пропал OpenCore

Windows обновляет `\EFI\Microsoft\Boot\bootmgfw.efi`, но обычно не трогает
`\EFI\BOOT\BOOTX64.EFI`. Если запись OpenCore пропала из boot order — загрузитесь
с OpenCore USB и снова запустите `install-opencore-on-system-disk.ps1`.

### Снова `0x000000A5` (`ACPI_BIOS_ERROR`)

Проверьте, что загрузка идёт именно через OpenCore (в UEFI BootOrder первая запись
`OpenCore`), а в `EFI\OC\config.plist` включены оба ACPI-файла и удаление `CpuPm`.
Если меняли BIOS или процессоры — таблицы нужно пересобрать из свежего `acpidump`
(см. ниже).

---

## Пересборка ACPI из свежего дампа

Патчи рассчитаны на **BIOS 3.3** и текущую конфигурацию (2 × E5-2697 v2). При смене
BIOS/CPU снимите таблицы заново, например из Linux:

```bash
sudo acpidump -b
iasl -d dsdt.dat
iasl -d ssdt.dat
python3 scripts/patch-acpi.py dsdt.dsl ssdt.dsl --out-dir out
```

`patch-acpi.py` пишет `out/DSDT-fixed.dsl` и `out/SSDT-fixed.dsl`. Скомпилируйте их `iasl`
в `DSDT.aml` и `SSDT-CpuPm.aml` и положите в `opencore/EFI/OC/ACPI/` (и на ESP,
если OpenCore уже установлен). После изменений проверьте конфиг:

```bash
ocvalidate opencore/EFI/OC/config.plist
```

---

## Ограничения

- BIOS не изменяется; при загрузке напрямую через `Windows Boot Manager` (без OpenCore)
  проблемы ACPI возвращаются.
- Решение проверено на BIOS 3.3 и 2 × E5-2697 v2; для другого CPU/BIOS таблицы нужно
  пересобрать.
- OpenCore и входящие в него файлы распространяются по лицензии BSD-3-Clause
  (`opencore/LICENSE.txt`), исходный проект: <https://github.com/acidanthera/OpenCorePkg>.
- Это не «ACPI override внутри Windows»: патч применяется загрузчиком до старта
  `bootmgfw.efi`.
