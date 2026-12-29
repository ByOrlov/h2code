# План: git-guardrails — свои тулы commit/push + перехват git на уровне PATH

## Цель

Дать агенту удобные тулы `git_commit` / `git_push` и сделать так, чтобы модель
ходила в git **только через них**: прямой `git commit` / `git push` из Bash
должен блокироваться не эвристикой по строке команды, а на слое поиска
бинарника — «наш баш» вместо чистого системного bash.

Важно про ожидания: это **guardrail высокого качества, а не sandbox**.
Обход возможен только осознанный (абсолютный путь `/usr/bin/git`, подмена
PATH внутри команды, `env -i`). Жёсткая граница — только ОС-слой (контейнер,
seccomp/ptrace) или отрезанные credential'ы для push (см. раздел «Жёсткий
уровень»).

## Почему не «патченный интерпретатор» в чистом виде

Подмена бинарника шелла сама по себе не даёт контроля: bash — Turing-complete,
а всё, что запускает дочерние процессы (`./deploy.sh`, `python3 -c
"os.system('git push')"`), живёт уже вне нашего шелла. Перехват внутри шелла
(функции/алиасы через `--rcfile`) обходится `command git` и абсолютными путями.

Правильный слой перехвата — **поиск бинарника (PATH)**, а не разбор команды:

- shim-каталог с подставным `git` кладётся в начало `PATH` всем спавним
  процессам;
- ловит всех, кто ищет git по имени: из bash, из `command git`, из скриптов,
  из python-subprocess и т.д.;
- ноль форков bash, нулевая стоимость поддержки.

## Архитектура

```
Bash-тул ──> SafeShellPort ──> системный bash + PATH=<shim_dir>:$PATH
                                  │
                                  └── любая команда, зовущая `git ...`
                                        │
                                        ▼
                                  shim git: commit/push → deny (exit 1 +
                                  подсказка «use git_commit/git_push»),
                                  остальное → exec /usr/bin/git passthrough
```

### 1. Тулы `GitCommit` / `GitPush`

Новые файлы `src/tools/git_commit.cr`, `src/tools/git_push.cr` по образцу
`src/tools/curr_time.cr`:

- наследник `Tool` (`src/tools/tool.cr`), реализуют `name` / `description` /
  `parameters` (JSON Schema) / `execute`;
- исполняют git через `Process.run` + `Tool.wait_for_exit`
  (`src/tools/tool.cr:77`) — таймауты и abort уже решены;
- `GitCommit`: параметры `message` (required), `paths` (optional, пусто =
  `git add -A`), опционально `amend`;
- `GitPush`: параметры `remote` (default `origin`), `branch` (optional);
  защита от force-push — `--force*` не экспонируется вообще;
- в `description` явно указано: это единственный путь для commit/push,
  прямой вызов из Bash заблокирован (модель читает description и не пытается).

Имена-константы — в `src/tools/names.cr`. Регистрация — рядом с остальными в
композиционном корне `src/h2code.cr` (~строка 371+).

### 2. SafeShellPort (перехват на уровне PATH)

`src/shell_port.cr` — единственный шов, где решается какой бинарник спавнить
(`program` + `shell_args`). Делаем декоратор:

- новый `src/shell_port/safe.cr` — `SafeShellPort`, оборачивающий базовый
  адаптер (`UnixShellPort` / `Win32ShellPort` через `ShellPort.default`):
  - `spawn` / `env_path`: префиксует `PATH` каталогом с shim'ами;
  - `name` / `guidance`: остаются честными для модели — базовый адаптер уже
    требует честности (`src/shell_port.cr:47-57`), добавляем упоминание
    ограничений;
  - всё остальное делегируется обёрнутому адаптеру;
- `ShellPort.default` возвращает `SafeShellPort` при включённой настройке
  (см. ниже), по умолчанию поведение прежнее;
- shim-скрипты генерируются в home-каталог HCode (по образцу
  `src/h2code_home.cr`) при первом спавне: `shim_bin/git` (bash-скрипт:
  перебор `$@` на `commit|push`, deny с текстом «direct git commit/push is
  forbidden, use git_commit/git_push tools», иначе `exec <real-git> "$@"`);
  реальный git резолвится один раз и зашивается в shim, чтобы сам shim не
  попадал под свой же PATH-перехват.

Аналогично покрывается `ProcessPort` (спавн не-шелл-процессов), если там
PATH прокидывается отдельно — проверить `src/process_port/`.

### 3. Конфиг

Новая секция в `src/config/config.cr` (по образцу существующих SettingSpec):

- `security.git_guardrails`: `"on" | "off"` (default `"off"`, чтобы не
  ломать существующих пользователей; включается явным образом);
- при `"on"`: `SafeShellPort` активен + тулы `GitCommit`/`GitPush`
  регистрируются.

### 4. Альтернатива/дополнение: PreToolUse hooks (без кода)

Уже работает из коробки для тех, кто не хочет включать guardrails:

- `"hooks"` в config.json (парсится в `src/config/config.cr:733`),
  `event = "PreToolUse"`, `matcher` — regex по имени тула (`Bash`);
- hook-скрипт получает в stdin JSON `{tool_name, tool_input.command}`
  (`src/loop/tool_batch.cr:146-157`), блокирует через exit 2 или
  `{"hookSpecificOutput":{"permissionDecision":"deny"}}`;
- текст блок-решения виден модели — можно туда прямо написать «use git_commit».

Минус: та же эвристика по строке команды. Оставляем в плане как «лёгкий»
вариант, SafeShellPort — как «правильный».

### 5. Жёсткий уровень (отдельная задача, вне объёма)

Против решительного обхода guardrail не держит. Реальные границы:

- не давать агенту push-credential'ов (нет SSH-ключа, токена в env/keychain) —
  тогда любой `git push` падает сам, без всякого парсинга;
- контейнер / сетевая изоляция от remote.

Фиксируется в этом документе как явное «out of scope», чтобы не было ложных
ожиданий от guardrails.

## Файлы, которые тронем

- `src/tools/git_commit.cr` (новый)
- `src/tools/git_push.cr` (новый)
- `src/tools/names.cr` — константы имён
- `src/shell_port/safe.cr` (новый) — SafeShellPort-декоратор
- `src/shell_port.cr` — выбор адаптера в `default` под конфиг
- `src/config/config.cr` — секция `security.git_guardrails`
- `src/h2code.cr` — регистрация тулов при включённом guardrails
- `src/process_port/` — проверить/покрыть PATH-спавн не-шелл-процессов
- `spec/tools/git_commit_spec.cr`, `spec/tools/git_push_spec.cr` (новые)
- `spec/shell_port/safe_spec.cr` (новый) — PATH префиксуется, shim deny/pass-through

## Порядок работ

1. Тулы `GitCommit`/`GitPush` + спеки (работают автономно, ничего не ломают).
2. Shim-генерация + `SafeShellPort` + спеки.
3. Конфиг-флаг и проводка в `h2code.cr`.
4. Документация: `available_tools.md` / README — секция про guardrails и
   честная формулировка «это не sandbox».