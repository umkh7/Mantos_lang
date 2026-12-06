# Codex for iOS

Native iOS shell for the Codex AI panel (https://gpt.umkh7.com).

Every push to `main` builds an unsigned `Codex.ipa` with GitHub Actions and publishes it in **Releases**.
Install it with Sideloadly / AltStore (they sign it with your Apple ID).

## Mantos Dev AI (Chat / Work)

В приложении есть нативный раздел **Mantos Dev AI** (ручка с иконкой процессора у правого края экрана):
Chat, Work (задания агента Aider на сервере), статистика сервера и настройки (адрес сервера + API-ключ в Keychain).

* Контракт серверного API: [`docs/MANTOS_API.md`](docs/MANTOS_API.md), машиночитаемый — [`docs/openapi.yaml`](docs/openapi.yaml).
* Ядро (клиент, SSE, очередь/переподключение, история) — Swift-пакет `Packages/MantosKit`, тесты: `cd Packages/MantosKit && swift test`.
* Пока сервер не настроен или недоступен, приложение так и пишет — «Нет подключения к серверу Mantos»; демо-данных нет.
