# ReWhoop: импорт официальной истории WHOOP

Приложение поддерживает импорт через API v2 и локальное хранилище SQLite. Для подключения нужен собственный OAuth-сервис. В репозитории есть его исходный код.

## Как работает первая версия

В **Your data → WHOOP** пользователь указывает HTTPS origin личного сервиса,
owner pairing key и начало истории. WHOOP client secret на телефоне не вводится.
Подключение открывает официальный OAuth во внешнем браузере. После возврата
ReWhoop получает verifier-bound одноразовый handoff через HTTPS и сохраняет
broker session credential в secure storage до включения импорта.

Импортирует четыре категории: cycles/Strain, Recovery, sleep и workouts.
Запрашиваются только `read:cycles`, `read:recovery`, `read:sleep`, `read:workout`
и `offline`; profile/email/body scopes не нужны. Отдельного выбора категорий
в текущем экране нет, хотя нейтральный controller поддерживает их подмножество.

Автоматическое обновление выполняется **только пока приложение открыто**:

- Первичная загрузка идёт с выбранной даты, страницами, с сохранением прогресса.
  Повторный запуск продолжает фиксированное незавершённое окно и cursor.
- После завершения истории новые проходы охватывают последние **14 дней**;
  успешные автоматические проходы ограничены интервалом 15 минут. Продолжения
  незаконченной истории не считаются новым успешным проходом.
- Кнопка полной истории повторяет весь выбранный период. Если уже есть
  незавершённое окно, полный проход ставится следом, а не теряется.
- Один foreground batch ограничен числом страниц; продолжения имеют bound/yield.
  При уходе в фон текущая сессия приостанавливается без отзыва согласия.
  Уже отправленный HTTP-запрос может завершиться; новая страница после отмены
  не подтверждается. Нет обещания работы при закрытом приложении.
- Экран показывает источник, counts, доступные summaries, статус и время
  последнего полностью успешного прохода. 429/offline/потеря доступа не
  превращаются в успешную синхронизацию.

Отключение немедленно закрывает RAM gate и durable consent, затем отзывает
доступ. Если upstream revoke не завершён, это отдельное pending-состояние,
а не подтверждённый отзыв. Сохранённая история удаляется отдельно.

## Что доступно и какие есть границы

| Источник | Доступно | Ограничение |
|---|---|---|
| WHOOP API v2 | Официальные summaries Recovery/HRV/RHR, cycle Strain, сон, тренировки и optional fields | Нужны OAuth, разрешения и доступные записи; pending/null не равны нулю |
| Health Connect | Часть записей WHOOP, уже переданных в Android Health | Не все фирменные показатели; источник/разрешения обязательны |
| WHOOP CSV/ZIP | Существующий beta manual importer | Новый архив пользователь получает вручную |
| Прямой BLE | Новые исходные данные браслета для локальных расчётов | Не предоставляет фирменные облачные scores |

Cloud API не предоставляет continuous HR. Через стандартную схему не обещаются
сырой PPG, ECG, Blood Pressure Insights, WHOOP Age или Pace of Aging. Наличие
BLE PPG не означает наличие проверенной модели давления. Новый импорт не пишет
в local day results/analytics и не обучает оценку АД.
[API schema](https://api.prod.whoop.com/developer/doc/openapi.json),
[ограничения API](https://developer.whoop.com/docs/developing/support/),
[WHOOP → Health Connect](https://support.whoop.com/s/article/Google-Health-Integration-For-Android).

Официальные и собственные показатели сохраняют разные названия источника.
Physiological cycle хранится с исходными start/end/offset и sleep/recovery
связями; автоматически считать его календарным днём нельзя. Sleep stage totals
не выдаются за временные интервалы стадий.

## OAuth: секрет остаётся на личном сервисе

WHOOP требует client secret на серверной стороне; документированная поддержка
native/public-client PKCE не подтверждена. Личный BYO secret в телефоне не
реализуется. Private repository не защищает секрет, встроенный в APK.
[WHOOP Getting Started](https://developer.whoop.com/docs/developing/getting-started/),
[OAuth](https://developer.whoop.com/docs/developing/oauth/).

Локальная реализация в `server/whoop_oauth/` хранит client secret и вращающиеся
refresh tokens только серверно. HTTPS callback точно регистрируется в Developer
Dashboard; broker проверяет одноразовый state/TTL. Mobile handoff использует
свой S256 challenge — это не утверждение о WHOOP PKCE. Первый authenticated
запрос token подтверждает доставку handoff; потерянный ответ не оставляет
неподтверждённый grant активным навсегда. Refresh сериализован, ротация
сохраняется до выдачи нового access token; неопределённая после сбоя ротация
требует повторной авторизации. Revoke имеет durable pending и maintenance retry.

Телефон хранит broker session credential и pending verifier в secure storage;
короткоживущий WHOOP access token — в RAM. GET summaries идут прямо на WHOOP,
без хранения health summaries на broker. Сервис требует отдельного безопасного
HTTPS размещения; подготовленная конфигурация не является deployment.
Регистрация WHOOP app, настройка сервера и вход владельца остаются шагами
подключения. Credentials и реальные payload не передаются в чат/git/CI.

## Реализация и хранение

| Файл | Ответственность |
|---|---|
| `whoop_models.dart` | Whitelist v2, nullable/score-state, UTC + offset, связи, источник `whoop_api_v2` |
| `whoop_api_client.dart` | GET к official origin, redirects запрещены, страницы 1–25, opaque `nextToken`, один 401 retry, redacted ошибки |
| `whoop_auth.dart` | Нейтральный token-provider и сериализованная ротация через injected callbacks |
| `whoop_sync.dart` | Frozen window, budget/resume, account check, cursor-loop guard, merge и cancellation |
| `whoop_sqlite_store.dart` | Atomic page+checkpoint, CAS, owner binding/generation, suppression, backup adapter |
| `whoop_import_controller.dart` | Нейтральные status/stream, opt-in foreground sync и pause/resume |
| `whoop_broker_client.dart` | HTTPS broker contract и access-token provider без mobile client secret |
| `whoop_mobile_import.dart` | Secure storage, browser/polling, foreground continuations, disconnect/reset lifecycle |
| `lib/ui2/profile/whoop_import.dart` | Экран подключения, статуса и официальных summaries |

У API есть timeout 20 с на ожидание ответа/чтение body и проверка полученного
body 1 MiB; это не streaming memory cap. Ошибки не включают body, tokens,
private URL/cursor или пользовательские значения.

SQLite подключён к `LocalDb.instance` через injected provider. `ensureSchema`
вызывается при create, upgrade до **59** и idempotent open repair:

| Таблица | Данные |
|---|---|
| `whoop_connection` | opaque namespace, bound owner, enabled/generation, created/last success |
| `whoop_api_summary` | connection + collection + external ID; user, updated_at, normalized private summary |
| `whoop_api_checkpoint` | connection + collection + frozen start/end; private checkpoint v1 |
| `whoop_api_suppression` | local suppression по connection + collection + external ID |

Страница и cursor фиксируются одной транзакцией. Устаревшие версии игнорируются,
одинаковые повторы не создают копий; одинаковая версия с разными значениями
останавливается как конфликт. `SCORED` допускает score-поля,
`PENDING_SCORE`/`UNSCORABLE`/неизвестный state оставляют их отсутствующими.
Owner mismatch, stale generation и cancel проверяются до commit. Поздний enable
после disconnect откатывается только для собственной generation.

`exportCopy` удаляет cursor и enabled state только из копии. Восстановление
идёт отдельным `restoreFromDatabase(src)`, а не generic INSERT/REPLACE:
в одной WHOOP-only transaction сохраняются provenance, более новые записи и
suppression, новые namespaces всегда disabled, чужие credentials/cursor/consent
не восстанавливаются. Ошибка на поздней странице откатывает весь WHOOP restore.
`resetAllData` закрывает mobile login/import и очищает secure credential перед
динамическим wipe таблиц; неудачный remote revoke показывается отдельно.

## Оставшиеся ограничения

- Окно 14 дней не обнаруживает более старую правку автоматически. Для неё нужен
  ручной полный проход; completed checkpoint сам не отслеживает будущие изменения.
- Provider-side deletion reconciliation не реализована. Отсутствие записи на
  странице не означает удаление; локальная suppression уже соблюдается.
- Новый OAuth grant получает новый connection key. Устойчивое сопоставление
  одного WHOOP owner между повторными подключениями ещё не реализовано.
  Между namespaces автоматического склеивания и обещания отсутствия копий нет.
- CSV/Health/BLE сохраняют отдельный provenance. Неоднозначные совпадения по
  времени не склеиваются, локальные BLE-derived дни не перезаписываются.
- Закрытое приложение/фоновые OS jobs/webhooks пока не выполняют этот импорт.
  Длительный физический тест и настоящий OAuth lifecycle ещё впереди.

## Выполненные проверки

В изолированном Dart 3.11.4 harness: **53 tests passed** — 27 core tests и 26
реальных SQLite/controller/backup tests с synthetic health responses.
Проверены UTC/null/score-state, malformed pages, scopes/origin/no-redirect,
401/429/offline/ротация, dedup/update/conflict/account isolation, atomic rollback,
CAS, restart cursor, suppressions, pending enable/disconnect/background pause и
backup всех типов summaries. Strict `dart analyze` с `flutter_lints` 6 — чисто.
Проверенные восемь файлов совпадают с исходниками приложения.

Версии harness: `http` 1.6.0, `test` 1.30.0, `sqflite_common` 2.5.8,
FFI 2.4.0+3, SQLite Dart package 3.5.2. Отдельно проверены два LocalDb integration
сценария; mobile/broker и общий Flutter regression проверяются своими suite.
Это не доказательство работы live API, реального secure storage или разрешений
на физическом Android/iPhone. Персональные данные в тестах не использовались.

## Подписка

У пользователя членство активно; доступ после его окончания не проверен.
Интеграция не обещается как способ получать официальные WHOOP scores без подписки.
Прямой BLE и локальные расчёты ReWhoop не зависят от account import.
[WHOOP Developer overview](https://developer.whoop.com/docs/developing/overview/).
