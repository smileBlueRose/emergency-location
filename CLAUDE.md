# CLAUDE.md

## О проекте

EmergencyLocation — сервис для операторов экстренных служб. Оператор вводит номер телефона звонящего, бэкенд создаёт временный запрос (`LocationShareRequest`) и отправляет ссылку `https://<domain>/request/{id}` по SMS (Twilio) и WhatsApp (Graph API). Звонящий открывает ссылку без установки приложения и регистрации, делится геолокацией и фотографиями, а оператор видит их в реальном времени через WebSocket.

Монорепозиторий из трёх независимых частей:

| Каталог | Стек | Назначение |
|---|---|---|
| `backend/` | Python 3.13, FastAPI, SQLAlchemy (async) + asyncpg, Alembic, Redis, uv | REST API, WebSocket, отправка SMS и WhatsApp, хранение фото |
| `frontend/` | React 19, TypeScript, Vite, react-router, axios, Leaflet, Vitest | Веб-интерфейс оператора и страница звонящего |
| `mobile/` | React 19 (JSX), Vite, Capacitor 8 (Android/iOS), oxlint | Мобильное приложение для оператора. Вся логика лежит в `src/App.jsx`, API зашит как `https://emergency-location.com/api/v1` |

## Команды

### Backend (запускать из `backend/`)
```bash
uv sync                          # установить зависимости (включая dev: mypy, ruff)
uv run pytest test/              # тесты (так же их запускает CI)
uv run pytest test/unit/test_phone.py::test_name   # один тест
uv run mypy app                  # strict mypy
uv run ruff check . && uv run ruff format .
cd app && uv run alembic upgrade head              # миграции (запускать из backend/app)
cd app && uv run alembic revision --autogenerate -m "msg"
cd app && uv run python main.py  # запуск uvicorn (host и port берутся из RUN__*)
podman-compose up -d db redis    # локально поднять Postgres 18 и Redis 7 (compose.yml)
```

### Frontend (запускать из `frontend/`)
```bash
npm ci
npm run dev        # Vite на :5173
npm run lint       # eslint
npm test           # vitest run (тесты лежат в src/**/*.test.ts, окружение jsdom)
npm run build      # tsc -b && vite build
```
Адрес API задаётся через `VITE_API_URL`. Внимание: значения по умолчанию расходятся. `services/api/client.ts` использует `http://localhost:8000`, а WebSocket-клиенты используют `http://localhost:8080`.

### Mobile (запускать из `mobile/`)
`npm run dev`, `npm run build`, `npm run lint` (oxlint), затем `npx cap sync` для переноса `dist/` в `android/` и `ios/`.

## Архитектура бэкенда

Код лежит в `backend/app/`. Импорты абсолютные от `app/`, например `from core.config import settings`. Пакетом проект не является: в pyproject указано `package = false`, а `mypy_path` и `pythonpath` в pytest указывают на `app/`.

Слои, где каждый следующий зависит только от нижележащих:
- `api/v1/*.py` — роутеры FastAPI. Тонкие: собирают входные данные и вызывают use case.
- `api/dependencies.py` — DI-контейнер `Dependency` (синглтон `dependency`). Собирает use case'ы из репозиториев, сервисов и шлюзов. WebSocket-шлюзы создаются лениво, один раз на процесс, под `asyncio.Lock`.
- `usecases/` — бизнес-логика. Классы с `__slots__` и методом `execute(...)`.
- `services/` — чистая логика без IO (`PhoneService.normalize`, `ImageService.convert_to_jpeg` с поддержкой HEIC и EXIF transpose) и обёртки над шлюзами (`SmsService`, `WhatsAppService`).
- `gateway/` — внешние системы: SMS (`sms/twilio.py`, `sms/smsc_kz.py`), WhatsApp Graph API, локальное файловое хранилище (`media/`), WebSocket через Redis pub/sub.
- `core/interfaces.py` — `Protocol`-интерфейсы шлюзов. Use case'ы зависят от них, а не от конкретных реализаций.
- `repositories/` — доступ к БД. Пока делают `commit()` сами (есть TODO перенести коммиты в use case'ы).
- `models/` — модели SQLAlchemy 2.0 (`Mapped`). Таблицы: `location_share_requests`, `location_share_records`, `photo_shares`. В `db/base.py` задана naming convention.
- `schemas/` — Pydantic-схемы ответов.
- `core/exceptions.py` и `core/exception_handler.py` — доменные исключения маппятся в HTTP-коды: `NotFoundError` → 404, `InvalidPhoneFormatError` и `InvalidImageError` → 400, `PreviousRequestStillActive` → 429 с заголовком `Retry-After`.

URL собираются из `settings.api_prefix` и `settings.api_path` (`core/config.py`). Новые пути добавляйте туда, а не строковыми литералами в роутерах. Итоговые эндпоинты:
- `POST /api/v1/location/location-shares` с телом `{phone}` — создать запрос и разослать ссылку. Действует кулдаун `next_request_wait`. Если активный запрос ещё не истёк (`request_ttl`), сообщения отправляются заново для него.
- `POST|GET /api/v1/location/location-shares/{request_id}/records` — отправить или получить координаты. По умолчанию GET отдаёт только последнюю запись, все записи отдаются с `?include_all=true`.
- `POST /api/v1/photo/photo-shares?request_id=` (multipart) и `GET /api/v1/photo/photo-shares/{request_id}/photos`.
- `WS /api/v1/location/location-shares/ws/{request_id}` и `WS /api/v1/photo/photo-shares/ws/{request_id}`.
- `/media/*` — статика с загруженными фото.

WebSocket: `RequestWebSocketGateway` публикует событие в Redis-канал (`location_channel` или `photo_channel`). Каждый воркер uvicorn подписан на канал и рассылает событие своим локальным соединениям. Поэтому broadcast работает при `workers > 1`.

## Конфигурация

Используется `pydantic-settings` с вложенным разделителем `__` (`DB__HOST`, `SMS__TWILIO__AUTH_TOKEN`, `REDIS__URL` и т. п.). Значения читаются из `backend/env/.env.template` и `backend/env/.env`, в проде добавляется `env/.env.prod`. Пароль БД читается из файла `DB__PASSWORD_FILE` относительно `backend/` (обычно `secrets/db_password.txt`). Каталоги `env/`, `secrets/` и `media/` не коммитятся, их содержимое не выводить и не коммитить. `Settings()` создаётся при импорте, поэтому даже тестам нужен заполненный env.

Номера телефонов нормализуются через `phonenumbers`, регион по умолчанию `KZ`. Интерфейс фронтенда на русском и казахском (`frontend/src/i18n/translations.ts`): новые строки добавлять в оба языка.

## Фронтенд

- Роуты (`src/app/router/index.tsx`): `/` и `/operator` ведут на форму оператора, `/operator/:requestId` — карта и фото в реальном времени, `/request/:requestId` — страница звонящего, который делится геолокацией и камерой.
- `src/services/` — API-клиенты (axios), геолокация, камера и медиа, карты, WebSocket с автопереподключением (`reconnectingSocket.ts`). Юнит-тесты лежат рядом с модулями.
- `src/domain/` — доменная логика сессии и локации без React.

## CI/CD (`.github/workflows/`)

При push в `main` (с фильтром по путям) выполняются только проверки и сборка. Деплой запускается только вручную: Actions → Run workflow (`workflow_dispatch`).
- Backend: `backend_deploy.yml` («Backend CI», при push) выполняет `uv run pytest test/` → сборку образа через podman → push в Docker Hub с тегом `emergency-location:<полный git sha>`. `deploy-backend.yml` («Deploy backend», только вручную, ничего не собирает) берёт готовый образ (по введённому sha или последний коммит, затронувший `backend/`), проверяет его наличие → копирует `backend/deploy/` в `/app/deploy` → `deploy.sh <image>`. При старте контейнера `entrypoint.sh` выполняет `alembic upgrade head`.
  - На сервере контейнеры работают как rootless Quadlet-сервисы пользователя `deploy` (`backend/deploy/quadlet/`): `emergency-db`, `emergency-redis`, `emergency-backend`. Для `deploy` включён linger. Управление со своего пользователя: `sudo systemctl --user -M deploy@ status emergency-backend`.
  - `deploy.sh` генерирует `/app/env/db.env` (`POSTGRES_USER`/`POSTGRES_DB` из `DB__USER`/`DB__NAME` с наследованием `.env.template` < `.env` < `.env.prod`), задаёт образ через drop-in `emergency-backend.container.d/image.conf`, перезапускает backend, ждёт ответа `/docs` и пишет историю в `/app/releases.log`. Откат: `deploy.sh rollback` или `deploy.sh <sha>`. Хранятся последние 5 образов.
  - На сервере вручную: `/app/env/{.env.template,.env,.env.prod}` и podman secret `db_password`.
  - `backend/compose.yml` в деплое больше не используется (годится для локального запуска db и redis).
- Frontend: lint → test → build с `VITE_API_URL=https://$HOST` → scp `dist/` в `/app/frontend`.

Перед коммитом в `backend/` нужно убедиться, что проходят `pytest`, а также желательно `mypy` (strict) и `ruff`. Перед коммитом во `frontend/` нужно убедиться, что проходят `npm run lint`, `npm test` и `npm run build`: в CI они блокируют деплой.
