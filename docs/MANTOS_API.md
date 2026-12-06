# Mantos Dev AI — серверный API (контракт v1)

Документ описывает всё, что должен реализовать серверный шлюз (gateway), чтобы iOS-приложение работало в режимах **Chat** и **Work**. Машиночитаемая версия — `docs/openapi.yaml`. Если документ и приложение расходятся, правится документ **и** приложение вместе, версия контракта поднимается (`api_version`).

Пока шлюз не развёрнут, приложение честно показывает «Нет подключения к серверу Mantos» и не подставляет демонстрационные данные.

---

## 1. Архитектура и границы доступа

```
iPhone ──HTTPS──► nginx/Caddy (TLS 1.2+, :443) ──► Mantos Gateway (127.0.0.1:8480, пользователь mantosagent)
                                                      ├─► Ollama 127.0.0.1:11435  (через SSH-туннель к GPU V100, снаружи недоступен)
                                                      └─► Worker: Aider 0.86.2 в изолированной копии проекта
```

Что приложение **никогда** не получает и не может сделать:

| Запрещено | Как обеспечивается |
|---|---|
| root, SSH-ключи, пароли | в приложении нет ни одного такого поля; только API-ключ шлюза |
| Произвольная shell-команда | в API нет эндпоинта выполнения команд; тесты запускаются по **алиасу** (`test_profile`) из белого списка на сервере |
| Прямой доступ к Ollama | Ollama слушает только `127.0.0.1:11435`; наружу его отдаёт лишь шлюз и только в виде `/v1/chat/completions` |
| Изменение основной ветки | воркер работает в отдельной копии/ветке `mantos/<job_id>`, пуш в remote и merge отключены; результат отдаётся как patch, применяет его человек |
| Пути на сервере | клиент оперирует `workspace.id`, `file_id`, `job_id`; пути `/home/mantosagent/...` в ответах не раскрываются |

Требования к серверу (обязательны):

1. Шлюз и воркер запускаются от **непривилегированного** `mantosagent`; воркер — отдельным процессом с лимитами (`systemd-run --user -p MemoryMax=… -p CPUQuota=… -p TasksMax=…`), без сети кроме Ollama (`IPAddressAllow=127.0.0.1`).
2. Каждый job исполняется в своей копии (`git worktree add /home/mantosagent/jobs/<job_id> -b mantos/<job_id>`), удаляемой по TTL. Рабочая копия `/home/mantosagent/work` — только источник (read-only для job).
3. Aider запускается с фиксированным argv; текст задания передаётся через файл/stdin, **никогда не подставляется в строку shell**.
4. TLS обязателен, HTTP→HTTPS редирект, HSTS. CORS выключен (клиент нативный).
5. API-ключи: 256 бит случайных, на сервере хранится только SHA-256 хэш, у ключа есть `scopes` (`chat`, `work`, `stats`) и срок действия; можно отозвать. Лимиты на ключ: 60 запросов/мин (кроме потоков), 2 одновременных потока.
6. Ограничения размеров из раздела «Лимиты»; превышение → `413`.
7. Журнал аудита (кто/когда/какой job), без содержимого промптов и ключей. Ключи и токены из текста логов job маскируются (`sk-…`, `Bearer …`, `ghp_…`).
8. Отмена job: `SIGTERM` группе процессов, через 10 с `SIGKILL`; все дочерние процессы (тесты) завершаются.

---

## 2. Общие правила

* Базовый адрес задаёт пользователь (**Base URL**), например `https://mantos.example.com/api`. Все пути ниже относительны ему и начинаются с `/v1`.
* Авторизация: `Authorization: Bearer <API-ключ>` в каждом запросе. Ключ **не** передаётся в URL и query.
* Клиент добавляет `X-Request-ID: <UUID>`; сервер возвращает его же в ответе и в ошибках.
* Время — ISO-8601 UTC с долями секунды: `2026-12-06T10:15:30.123Z`.
* Идентификаторы — непрозрачные строки (`job_…`, `file_…`, `upl_…`).
* `POST /v1/work/jobs` и `POST /v1/uploads` принимают заголовок `Idempotency-Key` (UUID): повтор с тем же ключом возвращает тот же результат, а не создаёт дубликат (важно при обрыве связи).
* JSON в UTF-8, `Content-Type: application/json`. Неизвестные поля клиент игнорирует, сервер в запросах — отклоняет `422`.

### Формат ошибок

```json
{ "error": { "code": "queue_full", "message": "Очередь заданий переполнена", "request_id": "6f1c…", "retry_after": 30 } }
```

| HTTP | `code` | Когда |
|---|---|---|
| 400 | `invalid_request` | битый JSON, неверные параметры |
| 401 | `unauthorized` | нет/неверный/истёкший ключ |
| 403 | `forbidden` | у ключа нет нужного scope |
| 404 | `not_found` | нет такого job/файла |
| 409 | `conflict` | недопустимое состояние (например, отмена уже завершённого job — но см. идемпотентность в разделе Work) |
| 410 | `events_expired` | запрошены события старше срока хранения |
| 413 | `payload_too_large` | превышены лимиты |
| 422 | `validation_failed` | поля не прошли проверку |
| 429 | `rate_limited` | лимиты; есть `Retry-After` |
| 503 | `model_unavailable` / `queue_full` / `work_disabled` | модель недоступна, очередь полна, Work выключен |
| 5xx | `internal_error` | сообщение без внутренних деталей (стектрейсы и пути не отдаются) |

Клиент показывает `message`, но не выводит в интерфейс внутренние детали и не логирует тело запросов с ключами.

### Лимиты (приходят в `GET /v1/health`)

| Поле | Значение по умолчанию |
|---|---|
| `max_prompt_chars` | 200 000 (длиннее — клиент автоматически загружает текст как файл и ссылается на него) |
| `max_file_bytes` | 26 214 400 (25 МиБ) |
| `max_files_per_request` | 20 |
| `max_total_upload_bytes` | 104 857 600 (100 МиБ) |
| `max_context_chars` | 120 000 (клиент обрезает историю Chat до этого размера, сохраняя system и последние сообщения) |
| `max_concurrent_jobs` | 1 (одна V100) |
| `max_queue_length` | 20 |

---

## 3. Система

### `GET /v1/health` — scope любой

Проверка доступности, права ключа и лимиты. Клиент вызывает при запуске, при возврате из фона и раз в 30 с.

```json
{
  "status": "ok",                      // ok | degraded | down
  "api_version": "1.0",
  "server_time": "2026-12-06T10:15:30.123Z",
  "model": { "name": "qwen3.6:35b-coding", "available": true, "loaded": true },
  "work": { "enabled": true, "agent": "aider 0.86.2" },
  "scopes": ["chat", "work", "stats"],
  "limits": { "max_prompt_chars": 200000, "max_file_bytes": 26214400, "max_files_per_request": 20,
              "max_total_upload_bytes": 104857600, "max_context_chars": 120000,
              "max_concurrent_jobs": 1, "max_queue_length": 20 }
}
```

### `GET /v1/models` — scope `chat`

```json
{ "data": [ { "id": "qwen3.6:35b-coding", "name": "Qwen 3.6 35B Coding", "context_length": 32768, "capabilities": ["chat", "work"] } ] }
```

### `GET /v1/system/stats` — scope `stats`

Реальные показания; датчик недоступен → поле `null` (клиент покажет «—», а не 0 и не выдуманное число).

```json
{
  "ts": "2026-12-06T10:15:30.123Z",
  "gpu":  { "name": "Tesla V100-PCIE-32GB", "utilization_pct": 87, "memory_used_mb": 24110, "memory_total_mb": 32768,
            "temperature_c": 71, "power_w": 214 },
  "cpu":  { "utilization_pct": 23, "load1": 1.4 },
  "ram":  { "used_mb": 11820, "total_mb": 32000 },
  "disk": { "label": "work", "used_gb": 142.5, "total_gb": 500.0 },
  "model": { "name": "qwen3.6:35b-coding", "available": true, "loaded": true, "latency_ms": 38, "checked_at": "…" },
  "ollama_tunnel": { "reachable": true },
  "queue": { "running": 1, "queued": 2 }
}
```

---

## 4. Chat (scope `chat`)

История диалогов хранится **на устройстве** (шлюз не хранит содержимое чатов); при каждом запросе клиент присылает нужный контекст.

### `POST /v1/chat/completions`

Подмножество формата OpenAI Chat Completions.

```json
{
  "model": "qwen3.6:35b-coding",
  "stream": true,
  "temperature": 0.2,
  "max_tokens": 4096,
  "messages": [
    { "role": "system", "content": "Ты помогаешь с кодом." },
    { "role": "user", "content": "Объясни этот файл", "file_ids": ["file_9a1"] }
  ]
}
```

* `role`: `system` | `user` | `assistant`. `file_ids` — файлы, загруженные через раздел 6 (`purpose: "chat"`); сервер вставляет их текст в контекст (для текстовых файлов) или отвечает `422`, если тип не поддерживается.
* `stream: false` → обычный JSON:

```json
{ "id": "chatcmpl_…", "object": "chat.completion", "created": 1796587223, "model": "qwen3.6:35b-coding",
  "choices": [ { "index": 0, "message": { "role": "assistant", "content": "…" }, "finish_reason": "stop" } ],
  "usage": { "prompt_tokens": 812, "completion_tokens": 240, "total_tokens": 1052 } }
```

* `stream: true` → `Content-Type: text/event-stream`. Каждое событие — `data: <JSON>\n\n`:

```
data: {"id":"chatcmpl_1","object":"chat.completion.chunk","created":1796587223,"model":"qwen3.6:35b-coding","choices":[{"index":0,"delta":{"role":"assistant"},"finish_reason":null}]}

data: {"id":"chatcmpl_1","object":"chat.completion.chunk","created":1796587223,"model":"qwen3.6:35b-coding","choices":[{"index":0,"delta":{"content":"Привет"},"finish_reason":null}]}

data: {"id":"chatcmpl_1","object":"chat.completion.chunk","created":1796587223,"model":"qwen3.6:35b-coding","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":812,"completion_tokens":240,"total_tokens":1052}}

data: [DONE]
```

  * Каждые 15 с, если токенов нет, шлётся комментарий `: ping` (держит соединение через прокси).
  * Ошибка посреди потока: `event: error` + `data: {"error":{…}}`, затем закрытие.
  * **Остановка генерации** — клиент закрывает соединение; шлюз обязан прервать запрос к Ollama.
  * Ответ с `finish_reason: "length"` означает обрезание по `max_tokens`.
* Блоки рассуждений (`<think>…</think>`) модель может отдавать в `content`; клиент показывает их свёрнутыми.

---

## 5. Work (scope `work`)

Work выполняет задания по программированию через Aider на сервере. **Задание живёт на сервере и не зависит от приложения**: закрытие приложения, потеря связи, сон телефона job не останавливают; остановить его может только явный `cancel`.

### Состояния job

```
queued ──► running ──► succeeded
   │          │  └───► failed
   │          └─ cancel ─► stopping ─► cancelled
   └──────── cancel ───────────────► cancelled
```

### Объект Job

```json
{
  "id": "job_01HZX…",
  "title": "Добавить пагинацию в /users",
  "status": "running",                   // queued | running | stopping | succeeded | failed | cancelled
  "phase": "editing",                    // null | planning | editing | testing | finalizing
  "workspace": "default",
  "test_profile": "unit",
  "branch": "mantos/job_01HZX…",         // ветка изолированной копии; основная ветка не затрагивается
  "queue_position": null,                // число, если status == queued (1 = следующий)
  "created_at": "…", "started_at": "…", "finished_at": null,
  "last_seq": 184,                       // номер последнего события job
  "summary": null,                       // итог агента, когда завершён
  "error": null,                         // { "code": "...", "message": "..." } при failed
  "stats": { "files_changed": 3, "additions": 41, "deletions": 7,
             "tests": { "passed": 12, "failed": 0, "skipped": 1 } }
}
```

### `GET /v1/work/workspaces`

```json
{ "data": [ { "id": "default", "name": "Основной проект",
              "test_profiles": [ { "id": "unit", "title": "Юнит-тесты" }, { "id": "lint", "title": "Линтер" } ],
              "default_test_profile": "unit" } ] }
```

### `POST /v1/work/jobs` → `202` + Job

```json
{ "title": "Добавить пагинацию", "prompt": "Добавь пагинацию в GET /users …",
  "prompt_file_id": null, "file_ids": ["file_9a1"], "workspace": "default", "test_profile": "unit" }
```

* Нужно ровно одно из `prompt` / `prompt_file_id` (для больших промптов). `title` необязателен (сервер возьмёт первые слова).
* `file_ids` — файлы-вложения (`purpose: "work"`); сервер кладёт их в `attachments/` внутри копии job.
* `test_profile` — только id из `GET /workspaces`; иное → `422`.
* Очередь заполнена → `503 queue_full`.

### `GET /v1/work/jobs`

Параметры: `status=queued,running` (список через запятую), `limit` (1–100, по умолчанию 30), `cursor`, `updated_after` (ISO-время — для догрузки пропущенных изменений).

```json
{ "data": [ <Job>, … ], "next_cursor": null, "server_time": "…" }
```

Сортировка: `created_at` по убыванию.

### `GET /v1/work/jobs/{id}` → Job

### `GET /v1/work/queue`

```json
{ "running": 1, "queued": 2, "max_concurrent": 1, "max_queue_length": 20 }
```

### `POST /v1/work/jobs/{id}/cancel` → `200`/`202` + Job

Идемпотентно: для `queued` → сразу `cancelled`; для `running` → `stopping` (затем `cancelled` событием); для уже завершённого job возвращается его текущее состояние (`200`), ошибки нет. Изменения в копии job сохраняются как есть и доступны через `changes`.

### События job — основа получения пропущенных обновлений

Каждое изменение job — **событие** с номером `seq` (1, 2, 3 … без пропусков, строго возрастает внутри job). Хранятся не менее 30 дней.

```json
{ "seq": 57, "ts": "…", "type": "log", "data": { "stream": "agent", "text": "Editing app/users.py\n" } }
```

| `type` | `data` |
|---|---|
| `status` | `{ "status": "running", "queue_position": null }` |
| `phase` | `{ "phase": "testing" }` |
| `log` | `{ "stream": "agent\|stdout\|stderr\|system", "text": "…" }` (текст, может быть несколько строк) |
| `message` | `{ "role": "assistant", "text": "…" }` (реплики агента) |
| `file_change` | `{ "path": "app/users.py", "old_path": null, "change": "added\|modified\|deleted\|renamed", "additions": 12, "deletions": 3 }` |
| `test_result` | `{ "profile": "unit", "name": "tests/test_users.py::test_page", "outcome": "passed\|failed\|skipped\|error", "duration_ms": 12, "message": null }` |
| `test_summary` | `{ "profile": "unit", "passed": 12, "failed": 0, "skipped": 1, "duration_ms": 4310, "exit_code": 0 }` |
| `error` | `{ "code": "agent_failed", "message": "…" }` |
| `done` | `{ "status": "succeeded", "summary": "…" }` |

#### `GET /v1/work/jobs/{id}/events?after=<seq>&limit=<n>&types=log,status`

Обычный JSON (для догрузки и резервного опроса):

```json
{ "data": [ <Event>, … ], "last_seq": 184, "job_status": "running", "has_more": false }
```

`after` по умолчанию `0`; `limit` 1–1000 (по умолчанию 500). Если `after` старше срока хранения → `410 events_expired` (клиент перезагружает job, `changes` и `tests`).

#### `GET /v1/work/jobs/{id}/stream?after=<seq>` — SSE

```
id: 58
event: log
data: {"seq":58,"ts":"…","type":"log","data":{"stream":"stdout","text":"…"}}

: ping
```

* События строго по возрастанию `seq`, поле `id:` = `seq`.
* При переподключении клиент шлёт `Last-Event-ID: <seq>` (или `?after=`); сервер сначала досылает всё пропущенное, затем переходит к живому потоку.
* Каждые 15 с — `: ping`. После события `done` сервер шлёт `event: end` и закрывает соединение.

### Результаты

#### `GET /v1/work/jobs/{id}/changes`

```json
{ "files": [ { "path": "app/users.py", "old_path": null, "change": "modified", "additions": 12, "deletions": 3,
               "binary": false, "diff": "@@ -10,7 +10,16 @@ …", "diff_truncated": false } ],
  "total_additions": 41, "total_deletions": 7 }
```

`diff` — unified diff одного файла (без заголовка `diff --git`); длиннее 200 000 символов — обрезается, `diff_truncated: true`, полный — по `/diff?path=`.

#### `GET /v1/work/jobs/{id}/diff?path=<url-encoded path>` → `text/x-diff`
#### `GET /v1/work/jobs/{id}/patch` → `text/x-diff` — полный patch (`git apply`) для ручного переноса в основную ветку.

#### `GET /v1/work/jobs/{id}/tests`

```json
{ "runs": [ { "profile": "unit", "status": "passed", "passed": 12, "failed": 0, "skipped": 1,
              "duration_ms": 4310, "exit_code": 0, "started_at": "…",
              "cases": [ { "name": "tests/test_users.py::test_page", "outcome": "passed", "duration_ms": 12, "message": null } ],
              "output_tail": "…последние ≤ 20 000 символов вывода…" } ] }
```

#### Логи
Логи — события `type=log`; полный лог job: `GET /v1/work/jobs/{id}/events?types=log&after=0` постранично. Секреты маскируются на сервере.

---

## 6. Большие промпты и файлы (scope `chat` или `work`)

Загрузка возобновляемая и порциями — переживает обрыв связи на мобильной сети.

1. `POST /v1/uploads` — `{ "filename": "big.log", "bytes": 18350080, "purpose": "work", "sha256": "…" }` → `201` `{ "upload_id": "upl_…", "chunk_size": 1048576, "offset": 0 }`. Размер больше лимита → `413`. Имя файла нормализуется сервером (без путей, `..`, управляющих символов).
2. `PUT /v1/uploads/{upload_id}` — тело `application/octet-stream`, заголовок `Upload-Offset: <байт>`. Успех → `200` `{ "offset": <новый> }`. Несовпадение смещения → `409` с `{ "offset": <текущий> }` (клиент продолжает оттуда).
3. `GET /v1/uploads/{upload_id}` → `{ "upload_id", "offset", "bytes" }` — узнать, где остановились после обрыва.
4. `POST /v1/uploads/{upload_id}/complete` → `201` **File**:

```json
{ "id": "file_9a1", "filename": "big.log", "bytes": 18350080, "sha256": "…", "purpose": "work", "created_at": "…", "expires_at": "…" }
```

Сервер сверяет размер и `sha256`; расхождение → `422`. Файлы хранятся вне рабочей копии проекта и удаляются по TTL (`expires_at`).

Также: `GET /v1/files/{id}` (метаданные), `DELETE /v1/files/{id}`.

Большой текстовый промпт (> `max_prompt_chars`) клиент сам превращает в файл `prompt.txt` и передаёт `prompt_file_id` (Work) либо `file_ids` в сообщении (Chat).

---

## 7. Поведение клиента при сбоях

* **Поток Chat** оборван — частично полученный ответ сохраняется в истории с пометкой «прервано», его можно продолжить кнопкой «Повторить».
* **Поток Work** оборван — переподключение с паузами 1, 2, 4, 8, 16, 30 с (+случайный джиттер) и `Last-Event-ID`; пока SSE недоступен, клиент опрашивает `/events?after=` каждые 3–10 с. События дедуплицируются по `seq`; при пропуске номера клиент запрашивает недостающий диапазон.
* **Возврат из фона/после перезапуска** — клиент грузит `GET /v1/work/jobs?updated_after=<метка>` и дочитывает события каждого активного job с последнего сохранённого `seq`.
* **401** — показывается «Ключ не принят», автоповторов нет. **403** — «У ключа нет доступа к этому разделу». **429/503** — повтор через `Retry-After`.
* Содержимое job-событий кэшируется на устройстве (чтобы журнал можно было читать без связи); API-ключ в кэш и в логи не попадает никогда и хранится только в Keychain.

---

## 8. Чек-лист реализации шлюза

1. Шлюз на `127.0.0.1:8480` за nginx/Caddy с TLS; пользователь `mantosagent`.
2. Конвертер `/v1/chat/completions` ⇄ Ollama `http://127.0.0.1:11435/api/chat` (стриминг построчно, отмена при закрытии соединения).
3. Очередь заданий (SQLite/Redis), один воркер на GPU, журнал событий с `seq` в SQLite (`events(job_id, seq, ts, type, data)`).
4. Воркер: `git worktree` на job, запуск Aider с фиксированным argv, разбор вывода в события `log/file_change/message`, запуск тестов по алиасу, сбор `changes`/`tests`/`patch`.
5. `GET /v1/system/stats`: `nvidia-smi --query-gpu=…`, `/proc/meminfo`, `statvfs`, проверка Ollama (`/api/tags`, `/api/ps`).
6. Загрузки: каталог вне рабочей копии, проверка размера и sha256, TTL-очистка.
7. Ключи: хэширование, scopes, лимиты, отзыв; аудит.
8. Контрактные тесты по `docs/openapi.yaml` (например, Schemathesis) перед включением доступа с телефона.
