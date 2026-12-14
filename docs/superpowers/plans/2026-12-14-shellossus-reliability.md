# Shellossus Reliability Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Устранить воспроизведённые на `09374db` ошибки записи, выполнения инструментов и передачи контекста, сохранив совместимость существующих сессий и JSONL.

**Architecture:** Серия независимых изменений с отдельной проверкой каждого коммита. Файловые операции используют существующий журнал и проверку конфликтов. Правила валидации применяются до исполнения пакета, а размер ответов инструментов ограничивается по бюджету следующего запроса.

**Tech Stack:** Windows PowerShell 5.1, PowerShell 7+, `ConstrainedLanguage` (CLM), штатные командлеты и тесты проекта.

**Spec:** [CONSTITUTION.md](../../../CONSTITUTION.md), статьи I–VIII, [AGENTS.md](../../../AGENTS.md), [границы операций](../../security.md), [контекст](../../customization.md), [CLI](../../cli.md).

## Результаты локальной проверки

Все этапы прошли полный `tests/smoke.ps1` на macOS 27.0.1 с PowerShell 7.6.9. Проверки CLM выполнялись в отдельных дочерних процессах. Для ранних наборов до D1 запуск завершался без отдельного счётчика. Каждый следующий результат включает обычные и дополнительные запуски CLM.

| Этапы | Результат |
|---|---|
| A1–A4, B1–B3, C1 | Все восемь полных прогонов прошли |
| D1, E1, F1 | По 67 успешных запусков |
| F2, F3, F4, F5 | 69, 71, 73 и 75 |
| G1, H1 | 77 и 78 |
| I1, I2, I3 | 80, 82 и 85 |
| D2 | 87 успешных запусков из 87 |

Проверка собранного CLI с локальной подменой HTTP подтвердила откат перемещения при ошибке удаления, защиту предыдущей записи, отказ всего некорректного пакета до первого инструмента, продолжение чтения при 4k и 8k и продолжение обоих видов поиска при 8k. Интерактивная проверка с подменой ввода охватывает просмотр журнала, контрольную точку и многошаговый откат. Проверены 80 сочетаний числовых границ и типов, сохранение временных меток в JSONL и воспроизведение результата поиска после загрузки сессии.

Пути и примеры ниже относятся к началу соответствующей задачи. После D1, E1 и D2 фактические расположения модулей и тестов описаны в [карте проекта](../../architecture.md). Сборка исключена из индекса без изменения старых коммитов. Набор из 30 заданий протестирован на локальных ответах, оценку реальной модели не проводили.

Матрица [CI](../../../.github/workflows/check.yml) включает Windows PowerShell 5.1 и PowerShell 7 на Windows, Linux и macOS. Запуск на Windows и Linux, проверка политик WDAC и AppLocker и запросы к реальному API в локальную приёмку не входили.

## Global Constraints

- Сохранить поддержку Windows PowerShell 5.1 и PowerShell 7+, включая CLM. Без новых зависимостей, `Add-Type` и вызовов, заблокированных в CLM.
- Все `.ps1` строго 7-bit ASCII, LF. Менять `src/` и тесты. Корневой `shellossus.ps1` обновлять только через `.\build.ps1`.
- Сохранить границы workspace, проверку ссылок, защиту конфигурации, режимы разрешений и подтверждения. Сетевые вызовы в регрессионных тестах имитировать.
- Максимумы `read_file` составляют 300 строк и 20 000 символов. Лимиты файлов и памяти составляют соответственно 1 МиБ и 256 КиБ **на диске**, включая BOM.
- Сохранить один итоговый `turn_end` верхнего уровня после фиксации или попытки отката. Существующие JSONL-сессии должны загружаться.
- Актуализировать профильную документацию и `CHANGELOG.md`, раздел `Unreleased`. Номер версии и публикация релиза в план не входят.

## Review Focus

1. **A1** — отказ удаления после замены назначения. Обе исходные версии доступны, чужие изменения не затёрты.
2. **A2** — совпадение начинается внутри пары CRLF. Сохранить один CR и один LF на каждый перенос.
3. **B1** — второй вызов пакета имеет правильный тип, но значение за пределами диапазона. Первый вызов не выполняется.
4. **B2** — локальные правила поменялись после успешного чтения или сжатия. Перед записью модель получает новую версию.
5. **F4** — на несколько результатов инструментов остаётся мало места. Запрос укладывается в окно, продолжение выдачи не теряет данных.

---

## Порядок и проверка

Работать по порядку **A1–A4 → B1–B3 → C1 → D1 → E1 → F1–F5 → G1 → H1 → I1–I3 → D2**. Внутри A сначала закрыть риск потери данных. После каждого этапа возможна отдельная поставка. Все пути ниже указаны от корня проекта.

| Этап | Ответственность исходников | Основные проверки |
|---|---|---|
| [A](#stage-a) | `src/tools/Files.ps1`, `Undo.ps1`, `Memory.ps1`, `Dispatch.ps1`, `Agents.ps1` и `src/cli/Turn.ps1` — запись и откат | `tests/Reliability.Tests.ps1`, `tests/Tools.Tests.ps1` |
| [B](#stage-b) | `src/tools/Schemas.ps1`, `Validation.ps1`, `src/cli/Turn.ps1` и `src/context/Compaction.ps1` — пакет, правила, история | `tests/Reliability.Tests.ps1`, `tests/Cli.Tests.ps1`, `tests/Context.Tests.ps1`, `tests/Tools.Tests.ps1` |
| [F](#stage-f) | `src/tools/Search.ps1`, `Dispatch.ps1`, `src/cli/Http.ps1`, `Turn.ps1`, `Repl.ps1`, `src/context/Compaction.ps1` и `src/ui/Ansi.ps1` — страницы, транспорт, бюджет | `tests/Tools.Tests.ps1`, `tests/Context.Tests.ps1`, `tests/Theme.Tests.ps1`, `tests/Reliability.Tests.ps1` |

**Цикл для каждой задачи.** Добавить сценарий в существующий набор с `New-TestEnvironment` и `Assert-True` из `tests/TestHelpers.ps1`. Изолировать подмены команд в локальной области видимости, возвращать настройки и удалять временные данные в `finally`. Код ниже фиксирует ключевые утверждения тестов, имена переменных описаны в шагах.

1. До изменений в `src/` выполнить `.\tests\smoke.ps1 -Filter '*Reliability*'`, подставив набор из задачи. Проверить, что сбой связан с ожидаемым дефектом.
2. После правки выполнить из корня проекта следующий цикл, подставив тот же фильтр.

```powershell
.\build.ps1
.\tests\smoke.ps1 -Filter '*Reliability*'
.\tests\smoke.ps1
git diff --check
```

3. Успех означает `build.ps1 -Check passed`, `All smoke checks passed.` и отсутствие ошибок в diff. Сверить изменения с границами задачи. Готовить отдельный коммит на каждую задачу с тестом, исходниками, сборкой и документацией. Не смешивать с чужими изменениями.

<a id="stage-a"></a>
## A. Сохранность файлов

### Task A1. Откатить частичное перемещение

**Файлы** — `src/tools/Files.ps1`, `src/tools/Undo.ps1`, `src/tools/Dispatch.ps1`, `src/tools/Agents.ps1`, `src/cli/Turn.ps1`, `tests/Reliability.Tests.ps1`, `docs/security.md`.

- [x] **Тест `MoveFailureAfterDestinationReplace`.** Взять за основу сценарий `turn-end.txt` в Reliability. Через CLI с `-Mode json -NoSession -Permission AutoEdit -Prompt` и имитацией `Invoke-WebRequest` запросить `move_file` с `overwrite=true`, затем ответить `stop`. Подменить `Remove-Item` только для исходника, остальные вызовы переслать штатному командлету. Исходные данные `SOURCE` и `DESTINATION`.

```powershell
Assert-True ($toolResult.error -and $srcText -ceq 'SOURCE') 'Expected failed source removal'
Assert-True ($dstText -ceq 'DESTINATION') 'Failed move replaced destination'
Assert-True ($ends.Count -eq 1) 'Expected a single terminal event'
```

- [x] Запустить `*Reliability*`. Сейчас после ошибки оба файла содержат `SOURCE`.
- [x] Выделить из `Invoke-AgentUndo` в `Undo.ps1` функцию `Undo-AgentFileOperations([hashtable]$UndoEntry)` без возвращаемого значения. Переиспользовать обе фазы проверки и восстановления, признаки `undone` и защиту копий. Восстановление диалога, доски и разрешений оставить в полном откате.
- [x] В `Invoke-AgentMoveFile` запомнить начальную длину `$script:CurrentTurnWrites`. При ошибке после замены откатить только записи этого вызова в обратном порядке. После успеха убрать только этот хвост и очистить его копии. Вернуть ошибку инструмента. При отсутствии старого назначения удалить созданный файл и только созданные этой операцией пустые каталоги.
- [x] При конфликте оставить журнал и копии, пометить незавершённые записи `rollback_required = $true`. Проверять маркер после вызова инструмента в `Invoke-AgentTurn`, включая возврат из `run_agent`. В `Dispatch.ps1` и обработчике pipeline в `Agents.ps1` не подавлять такой сбой. Прекратить ход до следующего инструмента и сохранения сессии, передать управление штатному `Undo-AgentTurnTransaction`. Если и он не удался, использовать его `recovery_manifest`.
- [x] Проверить отдельные варианты с новым назначением, с ранее успешной правкой в том же ходе и с ручной заменой назначения на `MANUAL` перед отказом удаления. Последний повторить через `run_agent`. При конфликте ожидаются сохранённые копии и единственный `turn_end` со статусом `error`.

```powershell
Assert-True ($dstText -ceq 'MANUAL' -and $end.status -eq 'error') 'Manual edit lost'
Assert-True ((Test-Path -LiteralPath $end.recovery_manifest) -and $backupExists) 'Recovery data lost'
```

- [x] Описать границу частичного отката в `docs/security.md`. Завершить цикл `*Reliability*`, включая CLM. Коммит `fix(files): roll back incomplete moves`.

### Task A2. Сохранить CRLF при замене с ведущим LF

**Файлы** — `src/tools/Files.ps1`, `tests/Reliability.Tests.ps1`.

- [x] **Тест `EditLeadingLfInsideCrlf`.** На `first\r\nsecond\r\nthird\r\n` вызвать `edit_file` с `old_text="\nsecond"` и `new_text="\nupdated"`. Проверить точный результат на диске и хеш после `/undo`.

```powershell
Assert-True ($actual -ceq "first`r`nupdated`r`nthird`r`n") 'Extra CR after edit'
Assert-True ((Get-AgentFileContentDigest -LiteralPath $path) -ceq $originalHash) 'Undo changed bytes'
```

- [x] Запустить `*Reliability*`. До правки появляется `\r\r\n`.
- [x] В `Find-EditMatch([string]$Content,[string]$OldText)` исключить точные совпадения, разрезающие CRLF. Для них искать нормализованный фрагмент целиком. Сохранять `index`, `length`, `matched_text` в координатах оригинала. Сохранить отказ при неоднозначности и пересечении `edits[]`.
- [x] Добавить удаление с пустым `new_text`, явный CRLF, чистый LF, повторяющуюся строку и пакет двух замен. Проверить неизменность остальных байтов и отсутствие изменений при неоднозначности.
- [x] Завершить цикл `*Reliability*`. Коммит `fix(files): keep CRLF pairs intact in edit matches`.

### Task A3. Считать размер результата в байтах

**Файлы** — `src/tools/Files.ps1`, `tests/Reliability.Tests.ps1`, `docs/security.md`.

- [x] **Тест `EncodedWriteLimit`.** Создать UTF-16 LE с BOM из `('a' * 524280) + 'target'`. Изменить `target` на `a little longer`. До вызова записать хеш и число записей журнала.

```powershell
Assert-True ($result.error -like '*1 MiB*') 'Oversized staged file accepted'
Assert-True ((Get-AgentFileContentDigest -LiteralPath $path) -ceq $beforeHash) 'Original replaced'
Assert-True ($script:CurrentTurnWrites.Count -eq $countBefore) 'Unexpected undo entry'
```

- [x] Запустить `*Reliability*`. Сейчас размер меняется с 1 048 574 до 1 048 592 байт, последующий `read_file` отклоняет файл.
- [x] В `Invoke-AgentStagedWrite` после `Set-AgentEditableContent` проверить `(Get-Item -LiteralPath $stageFile.FullName -Force -ErrorAction Stop).Length` до создания копий, каталогов и записи в журнал. Разрешать файлы размером до `1MB` включительно. Сохранить раннюю проверку заведомо большого текста и очистку `finally`.
- [x] Проверить `edit_file` и `write_file` с перезаписью UTF-16 BE, UTF-8 с BOM и многобайтовым UTF-8. Для проверки границы использовать короткий запрос редактирования, чтобы не задеть отдельный лимит аргументов. Ровно 1 МиБ читается, превышение на один байт для UTF-8 отклоняется.
- [x] Уточнить лимит в `docs/security.md`. Завершить цикл `*Reliability*`. Коммит `fix(files): enforce byte limit on encoded staged output`.

### Task A4. Сохранить формат существующего MEMORY.md

**Файлы** — `src/tools/Memory.ps1`, `src/tools/Files.ps1`, `tests/Tools.Tests.ps1`, `tests/Reliability.Tests.ps1`, `docs/customization.md`.

- [x] **Тест `MemoryPreservesEncodingAndNewlines`.** Создать `MEMORY.md` в UTF-16 LE с BOM из строк `# Project Memory` и `- older`, обе завершить CRLF. После `append` с текстом `another` прочитать снимок через `Read-AgentEditableFile -Path $path`.

```powershell
Assert-True ($snapshot.encoding -eq 'Unicode') 'Memory encoding changed'
Assert-True ($snapshot.text -ceq "# Project Memory`r`n- older`r`n- another`r`n") 'Mixed line endings'
```

- [x] Запустить `*Tools*`. Сейчас получается UTF-8 без BOM со смешанными переносами.
- [x] Для `append` и `set` использовать существующие `Read-AgentEditableFile`, `ConvertTo-ExistingLineEndings` и `Set-AgentEditableContent`. Сначала ограничить исходник `AgentMaxMemoryBytes`, проверить размер подготовленного файла с BOM до замены. Новый файл сохранять в UTF-8 без BOM с LF. `clear` оставить удалением.
- [x] При изменении во время подтверждения `append` пересобрать текст на проверенном свежем снимке вместе с его кодировкой. Для `set` и `clear` отказаться при изменении исходника. Перед заменой повторно проверить хеш. Сохранить фиксированные пути, подтверждение и различие между ручным `/memory` и журналируемым инструментом.
- [x] Проверить UTF-8 с BOM и без, UTF-16 LE/BE, глобальную и проектную память, `set`, конфликт и восстановление исходного хеша через `/undo`. Добавить проверку превышения 256 КиБ после кодирования в Reliability.
- [x] Описать формат в `docs/customization.md`. Завершить цикл `*Tools*` и `*Reliability*`. Коммит `fix(memory): preserve encoding and line endings on update`.

<a id="stage-b"></a>
## B. Вызовы инструментов и достоверность истории

### Task B1. Проверять числовые границы до первого вызова

**Файлы** — `src/tools/Schemas.ps1`, `src/tools/Validation.ps1`, `tests/Reliability.Tests.ps1`, `tests/Tools.Tests.ps1`, `docs/security.md`.

- [x] **Тест `RejectRangeBeforeWrite`.** Добавить в `$cases` рядом с `batch-write.txt` пару из существующего `$write` и следующего вызова. Воспроизвести тот же ответ через SSE с `[DONE]`. Использовать текущие проверки отказа, числа запросов и отсутствия событий исполнения.

```powershell
$bad = @{ id = 'bad-range'; type = 'function'; function = @{
    name = 'read_file'; arguments = '{"path":"batch-write.txt","max_lines":301}'
} }
$cases += @{ calls = @($write, $bad); error = '*Call 2*max_lines*' }
```

- [x] Запустить `*Reliability*`. Сейчас первая запись выполняется до ошибки второго вызова.
- [x] В `Get-AgentToolSpecifications` задать `minimum` и `maximum` для целых чисел. В `Test-AgentToolArguments([string]$Name,$Arguments)` сравнивать значение после нормализации и проверки типа, до приведения к `[int]`. Вход валидации для обычного JSON и SSE общий. Использовать таблицу ниже также для тестов граничных значений.

| Инструмент | Проверяемые поля и включительные границы |
|---|---|
| `list_files` | `limit` 1–500 |
| `read_file` | `max_lines`, `limit` 1–300. `offset`, `start_line`, `start_char` 1–2147483647 |
| `find_files` | `limit` 1–1000. `file_offset` 0–2147483647 |
| `grep_files` | `limit` 1–500. `context_lines` 0–5. `file_offset` 0–2147483647. `start_line` 1–2147483647 |
| `run_command`, `run_agent` | `timeout_sec` 1–600 и `max_steps` 1–50 соответственно |
| `fetch_url`, `web_search` | `max_chars` 500–50000 и `limit` 1–20 соответственно |

- [x] Перенести в предварительную проверку также существующие ограничения длины `command` (8000) и шаблонов поиска (4096) с прежними правилами обработки пробелов. Не делать файловых и сетевых обращений при проверке схем. Сохранить проверки на месте исполнения для прямых вызовов, старые записи загружать через `-Replay`.
- [x] Проверить минимум, максимум, выход на единицу с обеих сторон, `filePath`, строковое число и допустимые нули. Проверить схему с полным набором инструментов при 4k. Уточнить границу предварительной проверки в `docs/security.md`.
- [x] Завершить цикл `*Reliability*` и `*Tools*`. Коммит `fix(tools): validate static limits before batch dispatch`.

### Task B2. Показывать актуальные вложенные AGENTS.md

**Файлы** — `src/cli/Turn.ps1`, `tests/Cli.Tests.ps1`, `tests/Reliability.Tests.ps1`, `docs/customization.md`.

- [x] **Тест `ChangedScopedRulesRequireRetry`.** В первом ходе прочитать `lib/prior.txt` после получения `RULE_OLD`. Между ходами записать `RULE_NEW` в `lib/AGENTS.md`. Во втором ходе запросить `write_file lib/new.txt`. В имитации следующего POST проверить последний результат до повторного вызова.

```powershell
Assert-True ($notice.status -eq 'instructions_required' -and $notice.instructions.Contains('RULE_NEW')) 'Stale rules'
Assert-True (-not (Test-Path -LiteralPath $newPath)) 'Write preceded rules'
```

- [x] Запустить `*Cli*`. Сейчас файл записывается сразу. Повторить с отсутствующим в первом ходе `AGENTS.md`.
- [x] В `Turn.ps1` заменить предположение «читали путь, значит видели текущие правила» проверкой `Test-ScopedInstructionsDelivered([string]$Instructions,[string[]]$PriorToolContents) -> [bool]`. Учитывать только доставленные до текущего пакета сообщения `instructions_required` активной ветки и её предков. Для того же набора каталогов сравнивать поле `instructions` последнего уведомления целиком и с учётом регистра. Порядок ключей JSON не важен. Проверить возврат к первой редакции после второй. Не считать содержимое файла, перечитанное сегодня, доказательством прошлой доставки.
- [x] Для `move_file` сверять полный упорядоченный набор правил обоих путей. Удалить из этого решения зависимость от `$priorScopedPaths` и кэша старых путей. Проверить ветвление, `/compact`, `-NoContextFiles`, параллельные вызовы одного пакета и повтор после уведомления без штрафа за цикл. Неизменные правила в текущей ветке не требуют повторного показа.
- [x] Перенести минимальный пример в Reliability для CLM. Уточнить поведение в `docs/customization.md`. Завершить цикл `*Cli*` и `*Reliability*`. Коммит `fix(context): match delivered scoped instructions by content`.

### Task B3. Связать результаты вызовов с конкретным ответом модели

**Файлы** — `src/context/Compaction.ps1`, `tests/Context.Tests.ps1`, `tests/Reliability.Tests.ps1`, `docs/architecture.md`.

- [x] **Тест `ReusedCallIdAcrossResponses`.** Два последовательных ответа с `id=call_1`. Первый записал `a.txt`, второй получил `cancelled` для `b.txt`. Использовать массив сообщений `$messages` с полными парами assistant/tool.

```powershell
Assert-True (Test-ValidConversationBoundary -Messages $messages) 'Valid ID reuse rejected'
$ops = Get-CompactionFileOperations -Messages $messages
Assert-True (($ops.modified_files -join ',') -ceq 'a.txt') 'Write lost across batches'
```

- [x] Запустить `*Context*`. Сейчас список изменённых файлов пуст.
- [x] В `Get-CompactionFileOperations([array]$Messages)` заменить общую таблицу результатов индексом в рамках очередного assistant-сообщения и следующих подряд tool-сообщений. Использовать регистрозависимое сопоставление ID, как в `Get-AgentToolCallIdSet`. Проверять только завершённые пары. Разбирать аргументы через `ConvertFrom-AgentJson`. Сохранить агрегирование `read_files`, `modified_files`, `xml` и данных субагентов.
- [x] Проверить обратный порядок успеха и отмены, переставленные результаты одного пакета, разные `Call` и `call`, отчёт fork-субагента и повторную компактизацию. Дубликат ID внутри одного ответа по-прежнему отклоняется.
- [x] Описать область уникальности ID в `docs/architecture.md`. Завершить цикл `*Context*` и `*Reliability*`. Коммит `fix(context): pair tool results within each assistant response`.

### Task C1. Локальная сборка и выпуск

Убрать из индекса только корневой артефакт. Сборка в CI и release до проверок, чистый клон, README и конституция. Без переписывания истории и публикаций.

### Task D1. Разделить тестовые наборы

Тематические файлы, автоматическое обнаружение, фильтры, изолированные окружения, счётчики и время. Сохранить регрессии и прогоны CLM.

### Task E1. Разделить крупные модули

Разнести функции по назначению, сохранить порядок сборки и проверить эквивалентность исполняемого кода. Синхронизировать карту модулей.

<a id="stage-f"></a>
## F. Чтение и бюджет контекста

### Task F1. Не разделять символ между страницами

**Файлы** — `src/tools/Search.ps1`, `tests/Tools.Tests.ps1`, `tests/Reliability.Tests.ps1`, `docs/architecture.md`.

- [x] **Тест `UnicodePageBoundary`.** Создать строку ниже. Прочитать её через `read_file` по возвращённым координатам. Для каждой страницы выполнить сериализацию сообщения через `ConvertTo-AsciiJson` и обратный разбор `ConvertFrom-AgentJson` внешнего запроса и содержимого инструмента.

```powershell
$original = ('a' * 19999) + [char]0xD83D + [char]0xDE00 + 'end'
Assert-True ($first.next_start_line -eq 1 -and $first.next_start_char -eq 20000) 'Unsafe cursor'
Assert-True (($first.text + $second.text) -ceq $original) 'Unicode did not round-trip'
```

- [x] Запустить `*Tools*`. Сейчас первая страница заканчивается старшей половиной пары, после разбора появляются два `U+FFFD`.
- [x] В `Search.ps1` выделить `Get-ReadPagePrefixLength([string]$Text,[int]$Limit) -> [int]`. Если последним возвращаемым элементом UTF-16 становится старший суррогат перед младшим, сократить длину на один. Для `Invoke-AgentReadFile` вычислять `next_start_char` по фактически выданной длине. При нулевой длине из-за малого бюджета перейти к обработке нехватки места, не возвращать бесконечный курсор.
- [x] Проверить позиции 19 998, 19 999, 20 000 перед парой, вторую длинную страницу, затем обычную строку. Сохранить чтение через `-ReadCount 500` и отсчёт координат с единицы.
- [x] Уточнить единицы смещения в `docs/architecture.md`. Завершить цикл `*Tools*` и `*Reliability*`. Коммит `fix(search): keep Unicode pairs together across read pages`.

### Task F2. Убрать повтор списка find_files только из запросов к модели

**Файлы** — `src/cli/Http.ps1`, `tests/Reliability.Tests.ps1`, `tests/Tools.Tests.ps1`, `docs/architecture.md`.

- [x] **Тест `FindWireProjection`.** Создать 201 файл с именами `example-0001.txt` и далее. Ограничить выдачу 200 совпадениями. Сопоставить результат `$local` в JSONL, сохранённый результат в сессии и `$wire` из следующего POST.

```powershell
Assert-True ($local.files.Count -eq 200 -and $local.matches.Count -eq 200) 'Local contract changed'
Assert-True ($wire.matches.Count -eq 200 -and $null -eq $wire.files) 'Duplicate list in API request'
Assert-True ($wire.next_file_offset -eq $local.next_file_offset -and $wire.truncated) 'Continuation changed'
```

- [x] Запустить `*Reliability*`. Сейчас обе копии уходят в API.
- [x] В `ConvertTo-AgentApiMessages([array]$Messages)` связать tool-сообщение с `find_files` по текущему пакету и каноническому имени. В `Get-FindApiContent([string]$Content) -> [string]` удалять `files` только из копии при равных массивах, сохраняя `matches` и всю метаинформацию. При ошибке парсинга, разных массивах, старом формате или отсутствии пары передать оригинал. Хранимые сообщения не менять.
- [x] Проверить повторную отправку после сохранения и возобновления сессии, чужой инструмент с полем `files` и сохранение дат как строк. Измерить длину обеих версий JSON. Для 200 однотипных путей размер передаваемого результата должен уменьшиться хотя бы на 40%.
- [x] Описать различие API и JSONL в `docs/architecture.md`. Завершить цикл `*Reliability*` и `*Tools*`. Коммит `perf(context): send one copy of find results to the model`.

### Task F3. Согласовать оценку запроса с /status и индикатором REPL

**Файлы** — `src/cli/Turn.ps1`, `src/context/Compaction.ps1`, `src/cli/Repl.ps1`, `src/ui/Ansi.ps1`, `tests/Context.Tests.ps1`, `tests/Reliability.Tests.ps1`, `tests/Theme.Tests.ps1`, `docs/cli.md`.

- [x] **Тест `UiMatchesRequestBudget`.** В пустом временном проекте взять одинаковые `State`, `ModelId` и 15 активных инструментов, без серверного usage. Для `4k` и `8k` сверить показания с оценкой фактического тела POST. Повторить с `-NoTools`. Второе утверждение ниже проверяет отдельный запуск с `-ContextWindow 8k -MaxTokens 512`.

```powershell
$expected = Get-AgentRequestEstimatedTokens -Body $body -MessageCount $state.messages.Count
Assert-True ($stats.request_tokens -eq $expected) 'UI omitted request overhead'
Assert-True ($stats.reply_reserve -eq 512 -and $stats.input_limit -eq 7488) 'Wrong explicit reserve at 8k'
```

- [x] Запустить `*Reliability*`. Без серверного usage текущая оценка интерфейса учитывает только текст сообщений и вызовы.
- [x] Выделить из `New-AgentTurnRequest` в `Turn.ps1` чистую функцию `Measure-AgentTurnRequest($State,[string]$ModelId,[array]$Tools) -> [hashtable]`. Вернуть `body`, `request_tokens`, `reply_reserve`, `input_limit`, `used_stream_options`. Считать по сериализованному телу до ASCII-экранирования. Брать максимум оценки тела и доступной оценки по usage. По умолчанию резерв `min(window / 8, 4096)` с текущим округлением. Явный `MaxTokens` имеет приоритет.
- [x] В `Compaction.ps1` отделить подсчёт истории `Get-AgentHistoryStats($State)` от `Get-ContextStats($State,[string]$ModelId)`. Первый сохраняет старые `chars` и `est_tokens`, второй дополняет их результатами `Measure-AgentTurnRequest` без `body`. Измеритель вызывает только первый, не запускает HTTP, сжатие или изменение состояния. Для отображения при некорректном резерве показать предупреждение. При отправке сохранить ранний отказ.
- [x] В `Repl.ps1` и `Ansi.ps1` передавать активную модель и показывать `request_tokens`, в `/status` дополнительно выводить резерв. Проверить смену инструментов, модели, режима, отсутствие двойного учёта usage и отсутствие побочных эффектов при каждом показе строки ввода. Проверить стандартный резерв 500 при 4k и 4096 при 128k.
- [x] Обновить `docs/cli.md`. Завершить цикл `*Reliability*`, `*Context*` и `*Theme*`. Коммит `fix(context): share request estimates with the terminal`.

### Task F4. Подбирать размер страницы read_file под оставшееся окно

**Файлы** — `src/cli/Turn.ps1`, `src/tools/Search.ps1`, `src/tools/Dispatch.ps1`, `tests/Reliability.Tests.ps1`, `tests/Tools.Tests.ps1`, `docs/cli.md`, `docs/architecture.md`.

**Зависимости** — граница символа из F1, API-представление из F2 и `Measure-AgentTurnRequest` из F3. Для поиска в F5 использовать тот же механизм передачи бюджета.

- [x] **Тест `SmallWindowDefaultRead`.** Создать UTF-8 файл из 300 строк по 78 символов `x` с LF. В чистом workspace с `Ask`, всеми инструментами и `-ContextWindow 8k` запросить `read_file` без `max_lines`, затем `stop`. Захватить реальные тела запросов и результат первого чтения. Повторить с `4k`, `8192`, `16k` и `128k`. Для больших окон сохранить прежнюю полную страницу.

```powershell
Assert-True ($end.status -eq 'completed' -and $chat.Count -eq 2) 'Read aborted the turn'
Assert-True ($page.text.Length -gt 0 -and $page.truncated) 'No useful first page'
Assert-True ($page.next_start_line -gt 1 -or $page.next_start_char -gt 1) 'No forward progress'
Assert-True ($estimated + $reserve -le $window) 'Next POST exceeds context window'
```

- [x] Запустить `*Reliability*`. При 8k обычное чтение заполняет больше доступного места, второго чат-запроса нет.
- [x] В `Turn.ps1` вычислять остаток через `Measure-AgentTurnRequest` для временной копии текущего запроса с уже принятыми результатами и минимальными корректными ответами на оставшиеся вызовы. Делить свободный объём между оставшимися страницами. Оценивать прирост в байтах по тому же сериализованному телу, что использует F3. Не добавлять заглушки в реальную историю. Передавать внутренний необязательный параметр `[int]$ResultBudgetBytes = -1` через `Invoke-AgentTool` в `Invoke-AgentReadFile`. `-1` означает обычные лимиты, `0` означает отсутствие места. Параметр модели не публиковать.
- [x] В `Search.ps1` выбирать максимальный помещающийся префикс полных строк. У первой слишком длинной строки использовать F1. Учитывать расходы на JSON, экранирование внешнего сообщения и курсор. Проверять итоговую оценку перед отправкой. Не урезать пользовательский запрос, результаты записи и сообщения об ошибках. Если минимальная осмысленная страница не помещается, сохранить штатное сжатие и диагностируемый отказ без отправки слишком большого запроса.
- [x] Проверить многобайтовый текст, кавычки и два чтения в одном ответе. Сравнить собранные по курсорам страницы с исходными строками. Проверить отсутствие разрыва пары assistant/tool при сжатии. Описать адаптивный размер чтения в `docs/cli.md` и `docs/architecture.md`. Завершить цикл `*Reliability*` и `*Tools*`. Коммит `fix(context): size read pages for the next request`.

### Task F5. Сохранить продолжение поиска при ограниченном бюджете

**Файлы** — `src/cli/Turn.ps1`, `src/tools/Dispatch.ps1`, `src/tools/Search.ps1`, `tests/Reliability.Tests.ps1`, `tests/Tools.Tests.ps1`, `docs/architecture.md`, `docs/cli.md`.

**Зависимость** — параметр `ResultBudgetBytes` из F4 и представление результатов из F2.

- [x] **Тест `SmallWindowSearchContinuation`.** На 201 файле с длинными именами и несколькими совпадениями на файл пройти все страницы `find_files` и `grep_files` при 8k. Сравнить последовательность путей и номеров строк с обычным проходом без дополнительного бюджета.

```powershell
Assert-True (($actualKeys -join '|') -ceq ($expectedKeys -join '|')) 'Missing or repeated hits'
Assert-True ($progress -and $fits) 'Invalid continuation or oversized result'
```

- [x] Запустить `*Reliability*`. Убедиться, что переполнение вызвано результатом поиска. Расширить передачу `ResultBudgetBytes` на `Invoke-AgentFindFiles` и `Invoke-AgentGrepFiles`. Для каждого совпадения сохранить исходный индекс кандидата и номер строки до обрезки. Возвращать курсор первого невыданного совпадения, `truncated=true`, `truncation_reason='context_budget'`. Для `find_files` ограничивать оба локальных массива одинаково. Сохранить прежние причины остановки при достижении лимита обхода, таймаута или числа совпадений, если бюджет не сократил выдачу.
- [x] Проверить отсутствие пропусков для `file_offset=0`, середины одного файла, исключённых файлов и совпадений на границе страницы. Описать курсоры и новое значение причины усечения в `docs/architecture.md` и `docs/cli.md`. Завершить цикл `*Reliability*` и `*Tools*`. Коммит `fix(search): paginate results within the request budget`.

### Task G1. Сократить общее изменяемое состояние

Сгруппировать активную сессию и передавать её явно при входе и выходе субагентов. Проверить восстановление после исключений.

### Task H1. Измерять качество

Добавить запускаемые отдельно эталонные задачи и метрики качества, времени, числа шагов и токенов. Тестировать локально без отправки запросов на реальные шлюзы.

### Task I1. Просмотр изменений

Добавить /changes, /diff и /diff all по текущему журналу, без внешнего Git. /usage показывает накопленные токены.

### Task I2. Многошаговый откат

/undo N проверяет всю цепочку до первого изменения диска. Защитить ручные правки и историю.

### Task I3. Контрольные точки

/checkpoint и /restore работают в пределах доступного локального журнала с обязательной проверкой конфликтов.

### Task D2. Завершить разбиение оставшихся тестовых файлов

Вынести отдельные регрессии из Theme и Session, а также вспомогательные функции live-e2e. Сохранить все проверки, фильтры и точку запуска. Сверить число и состав утверждений до и после переноса.

## Приёмка и следующие работы

- [x] Для каждого этапа записать результаты полного `.\tests\smoke.ps1`, версии PowerShell и хост. Перед релизом сверить матрицу [check.yml](../../../.github/workflows/check.yml) для Windows PowerShell 5.1 и PowerShell 7 на Windows, Linux и macOS. Отдельно указать, какие окружения реально проверены.
- [x] На итоговой сборке повторить A1, B1, F4 и F5 через `.\shellossus.ps1 -Mode json -Prompt` с локальными подменами HTTP. Сверить JSONL с фактическим состоянием диска. Проверить `/undo` в интерактивной сессии и отсутствие оставшихся временных файлов.
- [x] Сверить `CHANGELOG.md` и профильные документы с результатами. Зафиксировать остаточные ограничения и отдельно отметить, выполнялись ли реальные испытания с API и в средах WDAC/AppLocker.

Реальные испытания в корпоративной Windows и с платными моделями фиксируются отдельно.
