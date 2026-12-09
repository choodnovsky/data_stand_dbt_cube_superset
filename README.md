# DWH-стенд: ClickHouse + dbt + Cube + Superset

Аналитическое хранилище для интернет-магазина целиком в Docker: от сырых таблиц до дашборда.
«Живой» источник каждый день дописывает новые заказы и меняет статусы старых (CDC). dbt проводит данные
через слои medallion, Cube задаёт семантический слой (меры, связи, когорты, pre-aggregations),
Superset строит дашборд поверх Cube.

```
fresh_data.py ──INSERT──▶ raw ──MV──▶ bronze ──MV──▶ silver ──┬──incremental──▶ gold (витрины)
 (CSV + генератор, CDC)                         ▲              │
                                  seeds ──▶ dictionaries       └──table/view──▶ cube (звезда fct_* / dim_*)
                                                                                  │
                                                   Cube: cubes ──▶ views ──▶ SQL API ──▶ Superset
```

| Слой | Технология | Что происходит |
|---|---|---|
| raw | ClickHouse MergeTree | данные как есть, append-only журнал версий |
| bronze | dbt `materialized_view` | типы, технические колонки, версия строки `_version` |
| silver | dbt MV → `ReplacingMergeTree(_version)` | очистка, обогащение словарями, последняя версия строки |
| gold | dbt incremental / table | широкий факт продаж, снимки ABC-XYZ (бренды) и RFM (покупатели) и их помесячная история, матрица BCG (категории), кривая Парето, время до второй покупки |
| cube | dbt table / view | звезда для семантического слоя: `fct_order_items`, `dim_users`, `dim_products` |
| семантика | Cube | меры, связи, views `sales` / `cohorts` / `abc_xyz` / `rfm` / `abc_xyz_history` / `rfm_history` / `bcg` / `pareto` / `second_purchase`, rollup в Cube Store |
| BI | Superset | датасеты на views Cube через SQL API, дашборд `Sales report` |

Дашборд, метрики и когорты описаны в [BI_README.md](BI_README.md).

## Стек

| Компонент | Версия |
|---|---|
| ClickHouse | 24.8 |
| dbt-core / dbt-clickhouse | 1.12 / 1.10 |
| Cube | v1.5.0 (Cube Store для pre-aggregations) |
| Superset | 6.1.0 (+ драйверы ClickHouse и Postgres) |
| Python | 3, только стандартная библиотека (`fresh_data.py`, `build_demo.py`) |

## Структура

| Путь | Что внутри |
|---|---|
| `docker-compose.yaml` | сервисы ClickHouse, dbt (по требованию), Cube, Superset |
| `.env.example`, `gen_env.sh` | шаблон секретов и генератор `.env` со случайными паролями |
| `refresh.sh` | ежедневное обновление: новые дни и CDC в raw, `dbt build`, документация dbt для Pages |
| `scripts/create_raw.sql` | DDL сырого слоя `raw` |
| `scripts/fresh_data.py` | «живой» источник: первичная загрузка CSV, история и новые дни до вчера, CDC статусов |
| `scripts/load_raw_from_csv.sql` | заливка CSV в raw: вручную или из `fresh_data.py --reset` (скрипт выполняет те же INSERT) |
| `dbt/` | dbt-проект: модели bronze / silver / gold / cube, seeds, макросы бизнес-правил, тесты, Dockerfile |
| `cube/model/cubes/` | кубы `order_items`, `users`, `products`, `abc_xyz_brands`, `rfm_users`, `abc_xyz_brands_history`, `rfm_users_history`, `bcg_categories`, `pareto_points`, `second_purchases`: меры, измерения, связи, rollup |
| `cube/model/views/` | views `sales`, `cohorts`, `abc_xyz`, `rfm`, `abc_xyz_history`, `rfm_history`, `bcg`, `pareto`, `second_purchase` — то, что видит Superset |
| `cube/.env.example` | шаблон подключения Cube к ClickHouse |
| `superset/Dockerfile` | официальный образ + драйверы, конфиг, логотип и собранный плагин BCG Matrix |
| `superset/assets/vc-logo.svg` | логотип для темы Superset (вектор) |
| `superset/superset_config.py` | конфиг Superset: фича-флаги (`CHART_PLUGINS_EXPERIMENTAL` для KPI с сравнением периодов, `DYNAMIC_PLUGINS` для своих чартов), список динамических плагинов для фронта, фирменная тема |
| `superset/plugins/bcg-matrix/` | свой чарт Superset на ECharts — матрица BCG с квадрантами (динамический плагин) |
| `checks/` | независимый SQL для сверки когорт с Cube |
| `scripts/build_demo.py` | выгрузка данных дашборда из Cube в статическое демо `docs/` |
| `docs/` | статическое демо дашборда для GitHub Pages: `index.html` (ECharts), `data.js` (сгенерирован), `dbt/` — документация dbt с DAG |
| `BI_README.md` | дашборд: датасеты, метрики, воронка выручки, когорты, фильтры, макет |

---

# Быстрый старт

### 1. Секреты и сервисы

```bash
./gen_env.sh
```

```bash
docker compose up -d --build
```

| Сервис | Адрес |
|---|---|
| ClickHouse HTTP | http://localhost:8123 (логин `CH_USER` / `CH_PASSWORD` из `.env`) |
| Cube Playground | http://localhost:4000 |
| Cube SQL API | `localhost:15432` (протокол Postgres) |
| Superset | http://localhost:8088 |

### 2. Сырой слой и исходные данные

Исходник — пять CSV (`distribution_centers`, `products`, `users`, `orders`, `order_items`) положить в `data/`.
Папка смонтирована в ClickHouse как `user_files`, поэтому файлы читаются через `file('orders.csv', …)`.
Переменные из `.env` нужны в shell:

```bash
set -a; source .env; set +a
```

```bash
docker compose exec -T clickhouse clickhouse-client -u "$CH_USER" --password "$CH_PASSWORD" --multiquery < scripts/create_raw.sql
```

### 3. Загрузка, история до вчера и все слои dbt

```bash
python3 scripts/fresh_data.py --reset --apply
```

```bash
docker compose run --rm dbt build
```

Первая команда пересоздаёт модели dbt пустыми, заливает CSV в raw и генерирует историю от конца исходника
(2024-01-17) до вчера; bronze и silver наполняются MV по ходу вставки. Вторая собирает gold и cube и прогоняет тесты.
Дальше раз в день:

```bash
./refresh.sh
```

Скрипт выполняет команды по очереди: `fresh_data.py --apply` дописывает в raw новые дни и смену
статусов (bronze и silver обновляются MV в момент вставки), `docker compose run --rm dbt build` пересобирает
gold и cube и прогоняет тесты, `dbt docs generate --static` обновляет документацию dbt и кладёт её
в `docs/dbt/index.html` (см. «Статическое демо»). Cube замечает новые данные сам (`refresh_key` раз в минуту) и пересобирает rollup;
в Superset после этого — ⋯ → Refresh dashboard.

### 4. Cube

```bash
cp cube/.env.example cube/.env
```

Заполнить `CUBEJS_DB_USER` / `CUBEJS_DB_PASS` (= `CH_USER` / `CH_PASSWORD`). В `cube/.env` — только подключение
к ClickHouse и настройки модели; секрет API, режим и учётка SQL API передаются из корневого `.env` через compose. Затем:

```bash
docker compose restart cube
```

Модели из `cube/model/` подхватываются на лету. Проверка: Playground → `sales` → Revenue по годам.

### 5. Superset

Образ собирается со своим `superset_config.py` (копируется в `/app/pythonpath`): в нём фича-флаги,
например `CHART_PLUGINS_EXPERIMENTAL` — экспериментальные типы чартов, среди них Big Number with Time Period
Comparison (KPI на дашборде), и фирменная тема «VC Analytics». Изменения конфига применяются пересборкой
образа: `docker compose up -d --build superset`.

Тема задаётся токенами Ant Design в `THEME_DEFAULT` (механизм тем Superset 6.x), а не CSS дашборда, поэтому
она действует во всём интерфейсе и не зависит от внутренней вёрстки:

| Токен | Значение | Откуда |
|---|---|---|
| `algorithm` | `dark` | тёмная тема; `THEME_DARK = None` убирает переключатель |
| `colorBgBase` | `#1C1C24` | фон логотипа; от него алгоритм выводит фон страницы, плиток и навбара |
| `colorPrimary`, `colorLink` | `#D4AD78` | середина золотого градиента логотипа |
| `fontFamily`, `fontUrls` | Montserrat (Google Fonts) | геометрический гротеск под угловатый логотип; домены Google Fonts уже разрешены в CSP Superset (`THEME_FONT_URL_ALLOWED_DOMAINS`) |
| `brandLogoUrl` | `/static/assets/images/vc-logo.svg` | `superset/assets/vc-logo.svg`, копируется в статику образа в Dockerfile |

```bash
docker compose exec superset superset db upgrade
```

Администратор — из `SUPERSET_ADMIN_USER` / `SUPERSET_ADMIN_PASSWORD` в `.env`:

```bash
set -a && . ./.env && set +a && docker compose exec superset superset fab create-admin --username "$SUPERSET_ADMIN_USER" --password "$SUPERSET_ADMIN_PASSWORD" --firstname Admin --lastname User --email admin@localhost
```

```bash
docker compose exec superset superset init
```

Свой чарт BCG Matrix собирается вместе с образом; чтобы фронт его подгрузил, плагин регистрируется в метабазе
(см. «Свой чарт: динамический плагин ECharts» → «Подключение»).

Подключение (Settings → Database Connections → PostgreSQL):
`postgresql://<CUBE_SQL_USER>:<CUBE_SQL_PASSWORD>@cube:15432/cube`.
Хост `cube` — имя сервиса в docker-сети. Датасеты: `public.sales`, `public.cohorts`, `public.abc_xyz`, `public.rfm`, `public.abc_xyz_history`,
`public.rfm_history`, `public.bcg`, `public.pareto`, `public.second_purchase`; метрики — `MEASURE(<мера>)`,
состав и подписи приводятся к Cube синхронизацией (см. «Superset ↔ Cube»).

Сам дашборд хранится в метабазе Superset (volume `superset_home`) и в репозиторий пока не выгружен:
его устройство, чарты и фильтры описаны в [BI_README.md](BI_README.md), экспорт в yaml — в планах.

### 6. Статическое демо (GitHub Pages)

Superset — серверное приложение, на GitHub Pages его не поднять. Поэтому в репозитории лежит статический снимок
дашборда: те же вкладки и меры Cube, но данные зафиксированы на дату выгрузки, а фильтров нет.
Демо: <https://choodnovsky.github.io/data_stand_dbt_cube_superset/>.

```bash
python3 scripts/build_demo.py
```

| Шаг | Что происходит |
|---|---|
| окно | берётся из витрины ABC-XYZ: 12 полных месяцев до месяца последнего заказа; KPI сравниваются с 12 месяцами перед окном; временные ряды — по неделям, как зерно дашборда по умолчанию (Grain = Week), только полные недели пн–вс внутри окна; недельные когорты — за 24 месяца; History — последние 12 помесячных снимков, матрицы переходов — последний снимок |
| данные | запросы к Cube REST API (`/cubejs-api/v1/load`, JWT из `CUBE_API_SECRET`) к тем же views, что у Superset: `sales`, `cohorts`, `abc_xyz`, `rfm`, `bcg`, `pareto`, `second_purchase`, `abc_xyz_history`, `rfm_history` |
| `docs/data.js` | результат одним объектом `window.DEMO` (~570 КБ); 2,6 тыс. брендов ABC-XYZ и покупатели RFM (топ-200 каждого сегмента по выручке — клик по сегменту или ячейке R × F фильтрует список, как cross-filter на дашборде) — колонками, а не объектами, чтобы файл был компактным; `index.html` подключает его с хешем содержимого (`data.js?v=…`) — Pages кэширует файлы на 10 минут, и новая страница не возьмёт прошлые данные |
| `docs/index.html` | страница без сборки: ECharts из CDN с проверкой целостности (SRI), тема и шрифт как в Superset; вкладка рисуется при первом открытии, адрес вкладки — в `#hash` (`…/#rfm`) |
| `docs/.nojekyll` | GitHub Pages отдаёт файлы как есть, без обработки Jekyll |

Доли и средние, которые в Superset считает Cube на лету (маржа по категориям, доля возвратов), в демо
считаются в браузере из аддитивных сумм — так из одной выгрузки строятся все разрезы.

Публикация: Settings → Pages → Build and deployment → Source: *Deploy from a branch*, ветка `master`,
папка `/docs`. После обновления данных достаточно перезапустить скрипт и закоммитить `docs/data.js` и `docs/index.html` (в ней хеш данных).
Скрипт запускается через пару минут после `./refresh.sh`, когда Cube пересоберёт rollup: демо читает те же views,
что и Superset, и до пересборки получило бы вчерашние цифры.
Локальный просмотр: `python3 -m http.server 8765 --directory docs`.

**Документация dbt и DAG** — <https://choodnovsky.github.io/data_stand_dbt_cube_superset/dbt/>, ссылка в шапке демо.
Это штатный сайт `dbt docs`: описания моделей и колонок, тесты, скомпилированный SQL, граф зависимостей
(кнопка внизу справа) — raw → bronze → silver → gold → cube.

Обновляется в `./refresh.sh` после `dbt build` — последние две команды скрипта:

```bash
docker compose run --rm dbt docs generate --static
cp dbt/target/static_index.html docs/dbt/index.html
```

`--static` собирает один HTML, в который уже встроены `manifest.json` и `catalog.json` (~3,3 МБ): обычный
`dbt docs serve` подгружает их отдельными запросами, а статическому хостингу нужен один файл.
`catalog.json` — типы колонок и размеры таблиц, поэтому генерация читает ClickHouse и запускается после `dbt build`.

---

# Источник данных: `scripts/fresh_data.py`

Исходный CSV заканчивается 2024-01-17. Генератор продолжает его до вчерашнего дня и ведёт себя как OLTP-система:
каждый день появляются новые пользователи и заказы, а статусы недавних заказов меняются.

```bash
python3 scripts/fresh_data.py                  # dry-run: что будет сделано
python3 scripts/fresh_data.py --apply          # новые дни до вчера + CDC статусов
python3 scripts/fresh_data.py --reset --apply  # первичная загрузка: пустые модели, raw из data/*.csv, история до вчера
python3 scripts/fresh_data.py --db raw_test --apply   # прогон на копии raw, модели не трогаются
```

| Режим | Шаги |
|---|---|
| `--reset --apply` | `TRUNCATE` raw → `dbt build --full-refresh --exclude resource_type:seed` (пустые модели) → CSV → raw теми же INSERT, что в `scripts/load_raw_from_csv.sql` (сначала `distribution_centers` + `SYSTEM RELOAD DICTIONARY`) → история до вчера |
| `--apply` | дни после последнего сгенерированного до вчера → новые версии заказов со сменившимся статусом. Пропущенные дни догоняются сами |

Порядок первичной загрузки: сначала пустые модели, потом заливка. MV в ClickHouse срабатывают на `INSERT`,
поэтому строки сами проходят raw → bronze → silver в момент вставки. Seed исключён из `--full-refresh`:
от `seeds.country_city` зависит словарь, а сам справочник статичен.

## CDC: append-only журнал версий

Заказ живёт: Processing → Shipped → Complete (→ Returned). Когда статус меняется, в raw дописывается
**новая версия** строки заказа и всех его позиций; старые версии не трогаются.

| Слой | Как устроены версии |
|---|---|
| raw | версия = `_loaded_at DEFAULT now()` (момент вставки). Тест `unique` на `(order_id, _loaded_at)` / `(id, _loaded_at)` |
| bronze | `r._loaded_at AS _version`; тест `unique` на `(order_id, _version)` |
| silver | `ReplacingMergeTree(_version)`: после слияния или с `FINAL` остаётся последняя версия. Версия берётся из raw, а не `now()`: при full-refresh все версии вставляются одной пачкой с одинаковым `now()` |
| cube, gold | читают silver только с `FINAL` |

## Логика данных

- **Шаблоны.** Жизненный цикл заказа берётся из реального заказа исходника за 2023 год: задержки отгрузки,
  доставки и возврата, товары, пол покупателя, лаг «регистрация → заказ». Шаблоны, оставшиеся в исходнике
  в Processing/Shipped, доживают до Complete с задержками случайного Complete-шаблона. Итог — ~10% возвратов
  и ~15% отмен, как в исходнике.
- **Статус на срез.** Срез S = конец вчерашнего дня; статус выводится из событий — всё, что позже S, ещё не случилось.
- **Согласованность.** Позиция наследует статус и даты заказа; `created_at` позиции не позже оформления заказа;
  `sale_price = retail_price`.
- **Объём.** От уровня последних 14 дней исходника (≈627 заказов и 226 регистраций в день без сезонности),
  рост +15% заказов / +10% пользователей в год, помесячная сезонность `SEASONALITY`, шум ±6%. Стык с исходником
  плавный: 2024-01-17 → 566 заказов, 2024-01-18 → 524.

## Идемпотентность и детерминизм

| Механизм | Что даёт |
|---|---|
| Состояние только в raw. День D считается из «всё, что раньше D» (`max(id)`, пул покупателей) с seed = D | повтор дня → те же id и строки |
| Последний сгенерированный день каждый раз генерируется заново, вставка — `INSERT … SELECT … FROM input(…) WHERE id NOT IN (…)` | обрыв посередине: недостающее докладывается, существующее пропускается |
| План жизни заказа восстанавливается из `order_id` (seed = `order_id`) | хранить план не нужно |
| CDC сравнивает план на срез с последней версией в raw (`argMax(…, _loaded_at)`) и пишет только разницу | повтор → 0 версий |

Проверки на копии `raw_test`: обрыв после вставки users → повтор дописал orders и items, users +0; повторный запуск →
+0 строк и 0 версий; «следующий день» → +1210 заказов и 1804 новые версии, переходы только вперёд
(Processing→Shipped 742, Shipped→Complete 871, Complete→Returned 100…); перегенерированные дни совпадают
с сохранёнными строка в строку.

**Границы:** даты не позже вчера; CDC смотрит заказы за 16 дней (возврат наступает не позже ~11 дней);
исходные заказы из CSV не меняются.

## Объём данных (срез 2026-12-05)

| | |
|---|---|
| Период | 2019-01-06 … 2026-12-05 |
| Заказы / позиции / пользователи | 948 378 / 1 374 829 / 374 993 |
| Revenue (gross) по годам | 2024: 21.6 млн · 2025: 24.9 млн · 2026: 25.8 млн |
| `dbt build` | 22 модели, 130 тестов, 1 seed |

---

# Слои dbt

```bash
docker compose run --rm dbt build                  # всё по графу
docker compose run --rm dbt build -s tag:silver    # один слой: tag:bronze / silver / gold / cube
```

Схемы называются как слои (`bronze`, а не `dwh_bronze`) — переопределён `generate_schema_name`.

## Bronze

```
raw.ecommerce__* ──MV (dbt)──▶ bronze.ecommerce__*
```

- Модели `materialized_view`: dbt-clickhouse создаёт таблицу `bronze.<alias>` (MergeTree) и `bronze.<alias>_mv`.
  При создании таблица наполняется тем, что уже лежит в raw (catchup), дальше каждая вставка в raw сразу уходит в bronze.
- Приведение типов: `LowCardinality(String)` для статусов, стран, категорий и других колонок с малым числом значений.
- Технические колонки: `_loaded_at`, у orders / order_items — `_version` (версия CDC из raw).

## Silver

```
bronze.ecommerce__* ──MV──▶ silver.ecommerce__* (ReplacingMergeTree)
seeds/country_city.csv ──dbt seed──▶ seeds.country_city ──▶ silver.ecommerce__dict_country_city (dictionary)
bronze.distribution_centers ─────────────────────────────▶ silver.ecommerce__dict_distribution_centers
```

- Очистка: `created_at <= now()`, `sale_price > 0`, `age BETWEEN 12 AND 100`.
- Производные поля: `delivery_days`, `profit`, `full_name`; перекодировка `gender`, `department` → 0/1;
  пустой бренд (24 товара каталога) → `Unknown`. Признак возврата отдельной колонкой не хранится:
  возврат — это `status = 'Returned'`, одно определение для всех слоёв и мер.
- Подстановки из словарей: город по стране, название склада.
- `ReplacingMergeTree(_version)` у orders / order_items, `ReplacingMergeTree(_loaded_at)` у справочных таблиц.
- Партиция не зависит от момента загрузки: orders / order_items / users — по `created_at`, products — без партиций.
  ReplacingMergeTree схлопывает версии строки только внутри одной партиции, поэтому все версии одного id
  должны попадать в одну.
- Модели, читающие словари, содержат подсказку `-- depends_on: {{ ref('…dict…') }}`: имя словаря в `dictGet()` —
  строка, без подсказки dbt не видит зависимость и может построить MV раньше словаря.

### Словари

```sql
{{ config(
    schema='silver', alias='ecommerce__dict_country_city', materialized='dictionary',
    fields=[('country', 'String'), ('city', 'String')],
    primary_key='country',
    layout='COMPLEX_KEY_HASHED()',   -- String-ключ → COMPLEX_KEY_*; числовой → HASHED()
    lifetime='0'
) }}
SELECT country, city FROM {{ ref('country_city') }}
```

```sql
dictGet('silver.ecommerce__dict_distribution_centers', 'name', distribution_center_id)
dictGetOrDefault('silver.ecommerce__dict_country_city', 'city', country, 'unknown')
```

| Правило | Почему |
|---|---|
| Имя словаря и атрибута — строки в кавычках | `dictGet('silver.dict', 'name', key)` |
| Ключ словаря уникален | дубли молча схлопываются → тест `unique` на ключ |
| Словарь = «ключ → одно значение» | связь 1:N — это `JOIN` |
| Нет ключа → значение по умолчанию (`''`, `0`), не NULL | `not_null` не поймает; проверять пустую строку или `dictHas()` |

## Gold

```
silver.* (FINAL) ──LEFT JOIN──▶ gold.fct__sales_detail (1 строка = 1 позиция) ──▶ витрины ABC-XYZ, RFM, BCG, Парето и второй покупки
```

```sql
{{ config(
    materialized='incremental', incremental_strategy='append',
    engine='ReplacingMergeTree(_loaded_at)', order_by='order_item_id',
    partition_by='toYYYYMM(order_created_at)',
    post_hook="OPTIMIZE TABLE {{ this }} FINAL"
) }}
...
{% if is_incremental() %}
WHERE o.order_created_at >= (
    SELECT if(count() = 0, toDateTime(0, 'UTC'), max(order_created_at) - INTERVAL 30 DAY) FROM {{ this }}
)
{% endif %}
```

- Инкремент — «хвост» за 30 дней: новые версии CDC (доставки, возвраты) приходят до 16 дней после заказа.
- `append` + `ReplacingMergeTree` + `OPTIMIZE TABLE … FINAL` в post-hook схлопывают повторы.
- `if(count() = 0, …)`: у пустой таблицы `max()` = 1970-01-01, и вычитание 30 дней переполнило бы `DateTime`.
- Дата события, партиция и окно инкремента — `order_created_at`, а не `created_at` позиции: тот «плавает»
  от −4 до +96 ч вокруг заказа, и заказ расползался бы по двум дням.

### Снимки ABC-XYZ и RFM и их история

```
gold.fct__sales_detail (FINAL) ──▶ gold.mart__abc_xyz_brands_history (бренд × месяц) ──последний снимок──▶ gold.mart__abc_xyz_brands
                               ├─▶ gold.mart__rfm_users_history     (покупатель × месяц)
                               └─▶ gold.mart__rfm_users             (1 строка = 1 покупатель)
```

- `materialized='table'`: пересчитываются целиком при каждом `dbt build`.
- Продажа = позиция не в статусе Cancelled / Returned — то же определение, что у `net_revenue` в Cube.
- **ABC-XYZ.** Окно — 12 полных календарных месяцев перед месяцем снимка. Среднее и стандартное отклонение
  помесячных продаж считаются через суммы `sum(units)` и `sum(units²)` по 12 месяцам — месяцы без продаж входят нулём
  без генерации календаря. ABC — накопленная доля выручки (≤ 80% / ≤ 95%), XYZ — CV (≤ 25% / ≤ 50%).
  Основной отдел и категория бренда — `argMax` по выручке.
- Ничьи решаются по имени, а выручка в сравнениях округляется до копеек: сумма Float в несколько потоков
  отличается в последних знаках, и без этого бренды с равной выручкой менялись бы местами от сборки к сборке.
- **RFM.** Дата снимка — день последнего заказа в данных, а не `today()`: результат детерминирован и сдвигается
  вместе с данными. Границы квинтилей R и M — `quantilesExact(0.2, 0.4, 0.6, 0.8)` и сравнение с порогами:
  `ntile()` раскидал бы одинаковые значения по разным баллам. F — фиксированные пороги 1…5+. Сегмент — карта R × F.

**История** — помесячные снимки на первое число месяца за последние 24 месяца (`var('history_months')`):
63 тыс. строк бренд × снимок и 4,7 млн строк покупатель × снимок.

- Снимки пересчитываются задним числом из текущих данных: все снимки посчитаны по одним правилам и на одних
  статусах, поэтому разница между снимками — изменение спроса и поведения, а не данных.
- Сетка дат — макрос `monthly_snapshots()`: `addMonths(последний месяц, −n)` по `numbers(25)`.
- ABC-XYZ: позиции сначала сворачиваются до бренд × отдел × категория × месяц (`uniqExactState` для товаров),
  затем каждому снимку достаются 12 месяцев своего окна — в сотни раз меньше строк, чем позиций.
- RFM: покупатель × месяц, снимку достаются все месяцы до него; квинтили R и M — свои у каждого снимка.
- Переход: `prev_abc_xyz_class` / `prev_segment` — класс месяцем раньше через `lagInFrame` по окну бренда
  (покупателя). Строка годится в «прошлое», только если это ровно предыдущий месяц, иначе `New`: бренда не было
  в прошлом окне, покупатель ещё не покупал. Для этого считается на один снимок больше, самый ранний
  служит только «прошлым» и в витрину не попадает.
- `revenue_share` и `buyers_share` — доли внутри снимка, поэтому мера в Cube остаётся аддитивной суммой.
- **Текущий снимок ABC-XYZ — срез истории.** Окно текущего снимка (12 месяцев перед месяцем последнего заказа)
  совпадает с окном последнего снимка истории, поэтому `mart__abc_xyz_brands` берёт его строки, подставляя
  дату последнего заказа: расчёт один, цифры двух витрин совпадают по построению.
- Тесты: уникальность ключа (`unique_combination` по снимку и бренду / покупателю), `accepted_values`
  для классов, баллов, сегментов и переходов, `relationships` покупателя с silver, `min_value` для выручки,
  CV, давности и частоты.

### Матрица BCG

```
gold.fct__sales_detail (FINAL) ──▶ gold.mart__bcg_categories (1 строка = 1 категория отдела)
```

- Единица — категория внутри отдела: Men и Women — разные «рынки», а Swim, Jeans и ещё 8 категорий есть в обоих.
  Ключ — `(department, category)`, тест `unique_combination`.
- Текущий год — 12 полных календарных месяцев перед месяцем снимка (то же окно, что у ABC-XYZ), прошлый —
  12 месяцев перед ним. Обе суммы — один проход по факту: `sumIf` по границе окна.
- Относительная доля — выручка категории / выручка лидера её отдела (`max() OVER (PARTITION BY department)`),
  у лидера = 1. Рост — выручка текущего года к прошлому.
- Порог роста — рост магазина в целом (`store_growth`, одинаков во всех строках), а не классические 10%:
  на этих данных растут все категории, от 8 до 21% в год. Порог доли — 0,5. Квадрант — макрос `bcg_quadrant`.
- Категория без продаж в прошлом году (рост не определён) в матрицу не попадает.
- В Cube рост группы — мера `type: number` из сумм (`{net_revenue} / {net_revenue_prev} − 1`), а не среднее
  ростов категорий: без фильтров она даёт ровно `store_growth`.

### Кривая Парето

```
gold.fct__sales_detail (FINAL) ──▶ gold.mart__pareto (1 строка = объект × точка кривой 0…100%)
```

- Три объекта в одной витрине — бренды, товары, покупатели (`entity`); окно — те же 12 месяцев, что у ABC-XYZ и BCG.
- Объекты сортируются по убыванию выручки (`row_number()` в окне), накопленная доля — `sum() OVER` с рамкой
  `ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`. Объект попадает в точку `ceil(rn / n × 100)`, у точки —
  накопленная доля её последнего объекта: 101 точка на линию вместо 176 тыс. строк покупателей.
- Итоги объекта одинаковы во всех его строках: `share_for_80` (доля объектов, дающих 80% выручки),
  `top20_share` (доля выручки топ-20%), индекс Джини `2·Σ i·xᵢ / (n·Σ xᵢ) − (n + 1)/n` по возрастанию выручки.
- Бренды: 16.4% дают 80% выручки, Джини 0.80; товары — 41.0% и 0.55; покупатели — 45.3% и 0.49.
- В Cube у каждой линии своя мера с фильтром по объекту (`brands_share`, `products_share`, `buyers_share`):
  у Superset линия = мера, и точка по оси X одна на все три объекта.

### Время до второй покупки

```
gold.fct__sales_detail (FINAL) ──▶ gold.mart__second_purchase (1 строка = 1 покупатель)
```

- Покупка — заказ, где осталась хотя бы одна позиция (`is_sold`); первая и вторая — `arraySort(groupArray(…))`
  по дате заказа. Дни — разница дат (`dateDiff('day', toDate(…), toDate(…))`), в тот же день = 0.
- `days_since_first` — дней от первой покупки до снимка; `second_interval` — интервал для гистограммы,
  номер в начале подписи задаёт порядок столбцов.
- Повтор за N дней считается только среди покупателей, у которых с первой покупки прошло ≥ N дней (правило
  матурити, как у когорт). Мера в Cube — `countIf(days_since_first >= N AND days_to_second <= N) / countIf(days_since_first >= N)`,
  четыре горизонта 30 / 90 / 180 / 365 генерируются циклом Jinja в yml.
- Вернулись 67.3% покупателей, медиана — 207 дней, за 90 дней — 19.3%: порог чёрна 90 дней на этих данных
  слишком короткий.

## Cube (схема для семантического слоя)

| Модель | Тип | Что это |
|---|---|---|
| `fct_order_items` | table | позиция заказа, дата события `order_created_at`, `margin = sale_price − cost`, `delivery_days = NULL` у недоставленных |
| `dim_users` | view поверх silver FINAL | пользователь, `age_group`, `first_order_at` / `last_order_at` для когорт |
| `dim_products` | view поверх silver FINAL | товар, склад денормализован (звезда, не снежинка) |

Слой `cube` — контракт для Cube: стабильные имена, без дублей, читаемые значения (`M/F`, `Men/Women`).

## Особенности исходных данных

| Наблюдение | Решение |
|---|---|
| 35 872 позиции исходника «отгружены раньше создания» (`shipped_at < created_at`) | тест `not_before` в silver с `severity: warn`; генератор аномалию не воспроизводит |
| `profit = retail_price − cost` — каталожная маржа | в gold и cube маржа от `sale_price` |
| `delivery_days = 0` у недоставленных | средний срок доставки — только по доставленным |
| `LEFT JOIN` без совпадения даёт `0` / `''` / `1970-01-01`, а не NULL | так в ClickHouse при `join_use_nulls = 0` |
| `count()` по ReplacingMergeTree до слияния включает дубли | точное число — `count() … FINAL` |
| Brasil / Brazil, Deutschland / Germany в странах | нормализация в silver — в планах |

---

# Тесты

`dbt build`: 130 тестов. Один `WARN` — аномалия исходника `not_before` (см. выше), остальные `PASS`.

| Тест | Где | Замечание для ClickHouse |
|---|---|---|
| `unique` | ключи, `(id, _version)` | в ReplacingMergeTree полезен и в silver/gold: дубли живут до слияния |
| `not_null` | только `Nullable`-колонки (`department` товара) | на не-Nullable не падает никогда: NULL при вставке уже стал `0` / `''` — там `not_default` |
| `accepted_values` | статусы, флаги 0/1 | для чисел `quote: false`; NULL пропускает |
| `relationships` | внешние ключи | `severity: warn`, если родителя отфильтровали в silver |

Кастомные generic-тесты (`dbt/tests/generic/`) — SELECT, возвращающий плохие строки:

| Тест | Проверяет |
|---|---|
| `min_value` | значение не меньше порога (`sale_price`, `revenue`, `delivery_days`) |
| `no_string_null_values` | нет строки `'null'` |
| `is_valid_sku_length` | длина SKU = 32 символа (`char_length`) |
| `not_before` | дата не раньше другой даты (`other_column`), NULL пропускаются: отгрузка → доставка → возврат |
| `not_default` | значение не равно значению по умолчанию своего типа (`0`, `''`, `1970-01-01`) — замена `not_null` для не-Nullable колонок: ключи, даты, бренд |
| `unique_combination` | уникальность набора колонок (`columns: [snapshot_date, brand]`) — ключ истории |

Принципы: тест там, где колонка **меняется**; без тавтологий (`WHERE sale_price > 0` в модели уже гарантирует `> 0`);
в описании колонки — где гарантия; `warn` — «знать, но сборку не останавливать».

---

# Макросы

| Макрос | Назначение |
|---|---|
| `generate_schema_name` | custom schema как есть (`bronze`, а не `dwh_bronze`) |
| `is_sold(status)` | позиция осталась у покупателя: `status NOT IN ('Cancelled', 'Returned')` |
| `department_label(col)` | `1 / 0` → `Men / Women` |
| `abc_class(cum_share)`, `xyz_class(cv)` | пороги классов ABC (80% / 95%) и XYZ (25% / 50%) |
| `quintile_score(value, q, higher_is_better)` | балл 1…5 по границам квинтилей; для давности шкала обратная |
| `rfm_segment(r, f)` | карта RFM-сегментов по R × F |
| `monthly_snapshots()` | даты помесячных снимков истории |
| `bcg_quadrant(share, growth, store_growth)` | квадрант BCG: доля ≥ 0,5 и рост ≥ роста магазина |

Бизнес-правила живут в одном файле `dbt/macros/business_rules.sql`: текущие снимки и история считаются по одним
формулам, и порог меняется в одном месте. Параметры окон — переменные проекта в `dbt_project.yml`:

```yaml
vars:
  abc_xyz_window_months: 12   # окно ABC-XYZ: полных календарных месяцев перед месяцем снимка
  history_months: 24          # глубина истории ABC-XYZ и RFM: помесячных снимков
```

---

# Семантический слой: Cube

## Зачем

| Витрина в dbt | Cube |
|---|---|
| таблица под один вопрос | модель под класс вопросов: любые комбинации мер и разрезов |
| `avg` в агрегате → «среднее средних» | меры считаются из атомарных строк на любой гранулярности |
| наивный JOIN задваивает меры | Cube знает `primary_key` + `relationship` и не задваивает |
| метрика живёт в одном BI | одна метрика для Superset, Python, приложений (SQL API / REST) |
| агрегаты для скорости — руками | pre-aggregations строятся, обновляются и подставляются сами |

Разделение труда: логика про **одну строку** (очистка, `margin`, флаги) — в dbt; про **группу строк**
(sum, доли, count distinct, когорты) — в Cube.

## Модель

```
Cube cubes/:   order_items ──many_to_one──▶ users
                    └──────many_to_one──▶ products
               users ──one_to_many──▶ order_items      (корень когорт)
               rfm_users, rfm_users_history, second_purchases ──many_to_one──▶ users   (атрибуты покупателя для фильтров)
               abc_xyz_brands, abc_xyz_brands_history, bcg_categories, pareto_points   (без связей)
Cube views/:   sales (корень order_items) · cohorts (корень users)
               abc_xyz · rfm · abc_xyz_history · rfm_history · bcg · pareto · second_purchase
Superset:      датасеты только на views
```

- Кубы — `public: false`, строительные блоки. Наружу — views с явным `join_path` и списком `includes`.
- Связи объявляются в фактах в сторону измерений; меры с «размноженной» стороны Cube считает через
  подзапрос по ключам, без задвоения.
- `title` — английские (дашборд на английском), `description` и комментарии — русские.
- Горизонты в `title` — с ведущими нулями (`ARPU D007`, `ARPU D030`): легенда и тултипы Superset
  сортируют подписи как строки. В шаблоне: `D{% if h < 10 %}00{% elif h < 100 %}0{% endif %}{{ h }}`.
  Имена мер (`arpu_d7`) остаются без нулей.
- У истории ключ составной: `concat(snapshot_date, '|', brand)`. Дата снимка есть и как время (`snapshot_date`,
  для трендов), и строкой (`snapshot` = `toString(snapshot_date)`, для фильтра одного снимка): значение
  фильтра по time-измерению Superset передаёт как `2026-12-01T00:00:00.000Z`, а колонка в ClickHouse — `Date`.
- Имя куба и view не совпадают (`abc_xyz_brands_history` → view `abc_xyz_history`): одно имя на двоих
  Cube не компилирует.

## Меры продаж

Выручка разложена воронкой — gross и net не смешиваются:

```
revenue (gross) − cancelled_revenue − returned_revenue = net_revenue
net_revenue − net_cost = net_margin;   net_margin_pct = net_margin / net_revenue
```

| Мера | Тип | SQL |
|---|---|---|
| `revenue`, `total_cost`, `margin` | sum | все позиции |
| `cancelled_revenue`, `returned_revenue` | sum + filter | `status = 'Cancelled'` / `'Returned'` |
| `net_revenue`, `net_cost`, `net_margin` | sum + filter | `status NOT IN ('Cancelled', 'Returned')` |
| `margin_pct`, `net_margin_pct`, `return_rate`, `net_revenue_share` | number | `1.0 * {a} / nullIf({b}, 0)` |
| `orders_count`, `net_orders_count`, `buyers` | count_distinct | пересчитываются на гранулярности запроса; `net_orders_count` — заказы с выкупленными позициями |
| `avg_check` | number | `{net_revenue} / nullIf({net_orders_count}, 0)` |

Оконных мер (`rolling_window`) в модели нет: Cube генерирует для них non-equi JOIN, который ClickHouse 24.8
не выполняет. Нарастающий итог и скользящие окна считает Superset (Advanced analytics → Cumulative sum / Rolling window).

## Pre-aggregation `sales_daily`

```yaml
pre_aggregations:
  - name: sales_daily
    type: rollup
    external: true                       # Cube Store
    measures: [count, revenue, net_revenue, total_cost, margin, net_margin, returned_count,
               returned_revenue, cancelled_revenue, net_cost, delivery_days_sum, delivered_count]
    dimensions: [status, products.department, products.category, products.distribution_center_name,
                 users.country, users.age_group, users.gender, users.traffic_source]
    time_dimension: order_created_at
    granularity: day                     # дни досуммируются в недели / месяцы / годы
    partition_granularity: year
    build_range_start:
      sql: SELECT toDateTime('2019-01-01 00:00:00')
    build_range_end:
      sql: SELECT now()                  # партиция текущего года есть всегда
    indexes:                             # адаптер ClickHouse требует хотя бы один
      - name: by_department_country
        columns: [products.department, users.country]
    refresh_key:
      sql: SELECT max(_loaded_at), count() FROM cube.fct_order_items
      every: 1 minute
```

- В rollup только аддитивные меры; `margin_pct`, `return_rate` и другие отношения считаются поверх них.
  Средние — тоже через суммы: `avg_delivery_days = delivery_days_sum / delivered_count`, `avg_sale_price =
  revenue / count`. Мера `type: avg` из дневного rollup в недели не досуммируется, и такой запрос шёл бы мимо rollup.
- Запрос попадает в rollup, если все его меры и измерения есть в rollup, а гранулярность ≥ day.
  Тогда в ClickHouse он не идёт вовсе (видно по `system.query_log`). `count_distinct` и разрез по `brand` — мимо rollup.
- `refresh_key` по данным, а не по таймеру: новая версия CDC в старой партиции тоже вызывает пересборку.
  Проверка раз в минуту дешёвая (`max` и `count` по одной таблице), поэтому через пару минут после `dbt build`
  rollup уже свежий.
- Диапазон партиций задан явно: по умолчанию Cube берёт min/max дат из данных и кэширует его отдельно от `refresh_key`.

## Когорты: техническое устройство

Смысл метрик и как их читать — в [BI_README.md](BI_README.md#когорты-покупателей-cohorts).

- Корень — куб `users` (`first_order_at` / `last_order_at` из `cube.dim_users`), связь `users → order_items` `one_to_many`.
- Горизонты `[0, 1, 3, 7, 14, 30, 60, 90, 180, 365]` — Jinja-цикл `for` прямо в yml, каждый горизонт — отдельная мера
  (`retention_d7`, `arpu_d30`).
- **Матурити в знаменателе:** `cohort_size_dN` — купившие в день 0 и прожившие ≥ N дней до среза
  (`toDate(first_order_at) + N <= max(toDate(order_created_at))`). Это служебные меры, во view не выводятся.
  Публичная ёмкость одна — `cohort_size`.
- `count_distinct` пересчитывается на гранулярности запроса, поэтому недельная когорта ≠ сумма дневных.

| Правило | Почему |
|---|---|
| Отношения — `1.0 * {a} / nullIf({b}, 0)` | `count / count` иначе целочисленное |
| `coalesce({revenue_dN}, 0)` в ARPU | сумма без строк = NULL |
| `{cube.x}` не писать в `title` / `description` | фигурные скобки в текстах Cube вычисляет |

Независимая сверка — `checks/cohorts_buyers_weekly.sql` (своя логика: свёртка на пользователя, потом агрегат).
Недельные когорты 2025 (357 ячеек) и чёрн по 24 месячным когортам совпадают с Cube без расхождений.

## Диагностика

| Что | Где |
|---|---|
| SQL, в который Cube развернул меры | Playground → Generated SQL |
| Запросы из Superset | `docker compose logs -f cube 2>&1 \| grep -v scheduler` → `Executing SQL` |
| Что выполнилось в ClickHouse | `system.query_log` (`query_duration_ms`, `read_rows`) |
| Метаданные и запрос через REST | `curl -s http://localhost:4000/cubejs-api/v1/meta` |

```bash
curl -s -G http://localhost:4000/cubejs-api/v1/load \
  --data-urlencode 'query={"measures":["sales.revenue"],"timeDimensions":[{"dimension":"sales.order_created_at","granularity":"year"}]}'
```

| Правило | Почему |
|---|---|
| Каждая переменная задаётся в одном месте: `CUBEJS_DB_*` — в `cube/.env`, остальное — в compose | переменные compose главнее `cube/.env` |
| Изменения `cube/.env` применяются `docker compose restart cube` | файл читается при старте контейнера |
| В `model/` — только yml модели | Cube загружает всё содержимое каталога |
| Запросы — через views | связи направленные; view задаёт корень и путь join |
| `CUBEJS_DEV_MODE=true` — режим разработки | в нём скрытые кубы видны в SQL API, в production — нет |

---

# Superset ↔ Cube

- Подключение как PostgreSQL к Cube SQL API: `postgresql://<CUBE_SQL_USER>:<CUBE_SQL_PASSWORD>@cube:15432/cube`.
- Датасеты только на views: `sales`, `cohorts`, `abc_xyz`, `rfm`, `abc_xyz_history`, `rfm_history`, `bcg`, `pareto`, `second_purchase`. Метрика датасета — ссылка на меру: `MEASURE(net_revenue)`.
- Цепочка: Superset (SQL Postgres) → Cube SQL API → запрос к кубу → rollup в Cube Store или SQL в ClickHouse.
- `Time grain` Superset превращается в `DATE_TRUNC` и уходит в Cube как гранулярность.

## Изменения через ORM

Подключения, датасеты, метрики, чарты и дашборды — строки в метабазе Superset (SQLite `/app/superset_home/superset.db`,
volume `superset_home`). Массовые правки делаются **через ORM Superset внутри контейнера** — теми же моделями
SQLAlchemy, что использует сам Superset:

```bash
docker compose exec superset python -c "
from superset.app import create_app
app = create_app()
with app.app_context():
    from superset import db
    from superset.connectors.sqla.models import SqlaTable
    ds = db.session.query(SqlaTable).filter_by(table_name='cohorts').one()
    for m in ds.metrics:
        if m.metric_name.startswith(('retention', 'churn_rate', 'return_rate')):
            m.d3format = '.2%'
    db.session.commit()
"
```

| Модель | Таблица | Что это |
|---|---|---|
| `superset.models.core.Database` | `dbs` | подключение |
| `superset.connectors.sqla.models.SqlaTable` | `tables` | датасет |
| `…TableColumn` / `SqlMetric` | `table_columns` / `sql_metrics` | колонки / метрики датасета |
| `superset.models.slice.Slice` | `slices` | чарт (`params` — JSON с именами метрик) |
| `superset.models.dashboard.Dashboard` | `dashboards` | дашборд (`json_metadata` — фильтры) |

ORM работает в обход валидации UI и зависит от схемы метабазы, поэтому перед правками — копия `superset.db`
(локально в `superset/backup/`, в git не идёт).

## Синхронизация датасета с Cube view

Источник правды — Cube: состав мер, `title` и `format` живут в yml. После правки yml датасет приводится к view:

1. `ds.fetch_metadata()` — перечитать колонки (то же, что Sync columns).
2. Удалить метрики `MEASURE(x)`, которых больше нет во view, — только если имени нет в `params` чартов.
3. Добавить недостающие: `SqlMetric(metric_name=x, expression='MEASURE(x)', …)`;
   формат: `percent` → `.2%`, `currency` → `,.2f`, счётчики → `,d`.
4. `verbose_name` метрик и колонок ← `shortTitle` из `/cubejs-api/v1/meta`.

`metric_name` после попадания в чарты не переименовывается (`verbose_name` — можно); поле `currency` у метрик пустое.

---

# Свой чарт: динамический плагин ECharts

Встроенные чарты Superset рисуются на ECharts, но опций ECharts целиком не отдают: у Bubble нет линий и областей,
а поле *ECharts Options* есть только у time-series чартов и принимает литералы без функций — порог, посчитанный
из данных, туда не передать. Поэтому матрица BCG — свой чарт: **динамический плагин**, который Superset подгружает
без пересборки своего фронта (флаг `DYNAMIC_PLUGINS`).

```
superset/plugins/bcg-matrix/src/index.js ──esbuild (стадия node в Dockerfile)──▶ /static/assets/plugins/bcg-matrix.js
                                                                                        │
таблица dynamic_plugin (key = bcg_matrix, bundle_url) ──/dynamic-plugins/api/read──▶ фронт: import(bundle_url)
                                                                                        │
                                               плагин регистрирует тип чарта bcg_matrix ◀┘
```

## Как устроен

| Часть | Что делает |
|---|---|
| `buildQuery` | запрос к датасету: разрезы `entity`, `series`, метрики `x`, `y`, `size`, `y_threshold` |
| `transformProps` | строки ответа → `option` ECharts: серия на квадрант, области квадрантов (`markArea`), линии порогов (`markLine`), подписи |
| компонент | React-обёртка: `echarts.init` на div, `setOption` при новых данных, `resize` при смене размера плитки |
| `controlPanel` | панель Explore: стандартные контролы (`entity`, `series`, `size`, `adhoc_filters`, `row_limit`, `color_scheme`) и свои (порог доли, лог-шкала, ориентация, форматы) |
| `metadata` | имя, описание и миниатюра в списке типов чартов |

- **Общие модули.** Перед загрузкой плагина Superset кладёт в `window['__superset__/<имя>']` свои `react`,
  `react-dom`, `lodash`, `@superset-ui/core`, `@superset-ui/chart-controls`. Плагин берёт их оттуда, а не из npm:
  иначе в странице было бы два React и два реестра чартов, и зарегистрированный тип никто бы не увидел.
  Функции перевода `t` в `@superset-ui/core` 6.1 нет — подписи в плагине обычными строками.
- **ECharts — свой**, модульным импортом (`echarts/core` + scatter, grid, legend, tooltip, markArea, markLine,
  canvas): 500 КБ вместо полного бандла.
- **Порог роста — метрика датасета** (`store_growth`), порог доли — настройка чарта. После обновления данных
  линия роста сдвигается сама.
- **Лог-шкала** — линейная ось по `log2(доли)` с подписями `2^v`: деления 1 / 0.5 / 0.25…, а области квадрантов
  строятся в тех же координатах. Классическая ориентация BCG — высокая доля слева (`inverse`).
- Цвета серий — `CategoricalColorNamespace`, поэтому действуют `label_colors` дашборда (Star, Cash cow, …);
  цвет текста и линий — из темы Superset (`theme.colorText`).

## Сборка

Плагин собирается на отдельной стадии `superset/Dockerfile`; в итоговый образ попадает один JS-файл, node — нет:

```dockerfile
FROM node:22-slim AS plugins
WORKDIR /build
COPY plugins/bcg-matrix/package.json plugins/bcg-matrix/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY plugins/bcg-matrix/src ./src
RUN npm run build                       # esbuild src/index.js --bundle --minify --format=esm

FROM apache/superset:6.1.0
...
COPY --from=plugins /build/dist/bcg-matrix.js /app/superset/static/assets/plugins/bcg-matrix.js
```

В репозитории — `package.json`, `package-lock.json` и исходник; `node_modules/` и `dist/` в `.gitignore`.
Пересборка после правки исходника — `docker compose up -d --build superset`.

## Подключение

1. Флаг в `superset_config.py`: `FEATURE_FLAGS["DYNAMIC_PLUGINS"] = True`.
2. Список плагинов для фронта. Фронт читает его с `/dynamic-plugins/api/read`; в Superset 6.1 бэкенд этот адрес
   не отдаёт (`/dynamic-plugins` — `ModelView` Flask-AppBuilder, у которого в FAB 4 нет `/api/read`), поэтому
   `superset_config.py` подключает его штатным механизмом `BLUEPRINTS`: эндпоинт читает таблицу `dynamic_plugin`
   и отвечает `{"result": [{"key", "bundle_url", …}]}`.
3. Регистрация плагина — строка в `dynamic_plugin`. Статику Superset браузер кэширует на год, поэтому в адрес
   добавляется хеш содержимого файла: новая сборка — новый адрес.

```bash
docker compose exec superset python -c "
import hashlib
from superset.app import create_app
app = create_app()
with app.app_context():
    from superset import db
    from superset.models.dynamic_plugins import DynamicPlugin
    url = '/static/assets/plugins/bcg-matrix.js'
    v = hashlib.md5(open('/app/superset' + url, 'rb').read()).hexdigest()[:10]
    p = db.session.query(DynamicPlugin).filter_by(key='bcg_matrix').one_or_none() or DynamicPlugin(key='bcg_matrix')
    p.name, p.bundle_url = 'BCG Matrix', f'{url}?v={v}'
    db.session.add(p)
    db.session.commit()
"
```

Регистрация повторяется после каждой пересборки плагина (обновляется хеш). Тип **BCG Matrix** появляется
в списке чартов Explore, у чартов в метабазе — `viz_type = 'bcg_matrix'`.

## Как добавить чарт из галереи ECharts

Любой пример с <https://echarts.apache.org/examples/> — это объект `option`. Плагин превращает строки датасета
в такой `option`, поэтому новый чарт делается по образцу `bcg-matrix`:

1. **Выбрать пример** и открыть его код: какие у него `series[].type`, какие компоненты (`xAxis`, `visualMap`,
   `markLine`, …) и в каком виде данные (`data: [[x, y], …]`, `[{name, value}, …]`, `links` …).
2. **Скопировать плагин:** `superset/plugins/bcg-matrix` → `superset/plugins/<имя>`; в `package.json` — своё
   `name` и имя файла в скрипте `build`, в `src/index.js` — свой `KEY` (это будущий `viz_type`) и `metadata.name`.
3. **Модули ECharts:** в `echarts.use([...])` — типы и компоненты примера: `BarChart`, `SankeyChart`,
   `HeatmapChart` из `echarts/charts`, `VisualMapComponent`, `DataZoomComponent` из `echarts/components` и т. д.
   Если пример использует расширение вне `echarts` (например, `echarts-gl`), оно добавляется в `dependencies`.
4. **Запрос (`buildQuery`):** разрезы примера — `columns`, числа — `metrics`. Имена берутся из формы
   (`formData.groupby`, `formData.metrics`), а не пишутся в коде: так чарт работает с любым датасетом.
5. **Данные → `option` (`transformProps`):** строки ответа — `queriesData[0].data`, ключи — имена колонок и метрик
   (`getMetricLabel(metric)`). Код примера переносится сюда, а его статические массивы заменяются данными.
   Подписи метрик — `datasource.verboseMap`, форматы — `getNumberFormatter`, цвета — `CategoricalColorNamespace`,
   цвет текста — `theme.colorText` (тёмная тема).
6. **Панель Explore (`controlPanel`):** стандартные контролы по имени (`'groupby'`, `'metrics'`,
   `'adhoc_filters'`, `'row_limit'`, `'color_scheme'`) и свои — `{ name, config: { type: 'CheckboxControl', … } }`.
   У контролов, меняющих только вид, `renderTrigger: true` — чарт перерисовывается без нового запроса.
7. **Сборка:** на стадии `plugins` в `superset/Dockerfile` — ещё одна пара `COPY` / `RUN npm ci && npm run build`
   для нового каталога и `COPY --from=plugins` файла в `/app/superset/static/assets/plugins/`.
8. **Регистрация:** строка в `dynamic_plugin` с новыми `key` и `bundle_url` — тем же скриптом, что выше.
9. `docker compose up -d --build superset`, затем Explore → новый тип в списке чартов.

Правила, которые держат плагин рабочим:
- React, `@superset-ui/core` и `@superset-ui/chart-controls` — только из `window['__superset__/…']`, свои копии
  в бандл не класть.
- `t()` из `@superset-ui/core` в Superset 6.1 нет — подписи строками.
- Функции в `option` (`formatter`, `symbolSize`) — можно: `option` собирается в коде плагина, а не вводится в UI.

---

# Шпаргалка

## Docker Compose

| Команда | Что делает |
|---|---|
| `docker compose up -d` / `stop` / `start` | поднять / остановить / запустить |
| `docker compose up -d --build` | пересобрать образы dbt и superset |
| `docker compose restart cube` | перечитать `cube/.env` |
| `docker compose down` | удалить контейнеры, тома остаются |
| `docker compose down -v` | удалить всё **вместе с данными** |
| `docker compose logs -f cube` | логи в реальном времени |
| `docker compose exec clickhouse clickhouse-client` | консоль ClickHouse |
| `docker compose run --rm dbt <команда>` | dbt одноразовым контейнером |

`exec` — в работающий контейнер; `run --rm` — новый контейнер под одну команду (так запускается dbt, у него `profiles: ["tools"]`).

## dbt

| Команда | Что делает |
|---|---|
| `dbt build` | seed + run + test по графу; упавший тест останавливает потомков |
| `dbt build -s tag:gold` | один слой |
| `dbt build -s model+` | модель и всех потомков |
| `dbt run -s tag:gold --full-refresh` | пересобрать incremental с нуля |
| `dbt compile -s model` | итоговый SQL в `target/compiled/` |
| `dbt show -s model` | первые строки без создания объектов |
| `dbt test -s test_name:not_before` | один тип теста |
| `dbt run-operation macro --args '{k: v}'` | вызвать макрос |
| `dbt docs generate --static` | документация и lineage → `dbt/target/static_index.html` |

Локально из `.venv`: `set -a; source .env; set +a`, затем `cd dbt && DBT_PROFILES_DIR=. ../.venv/bin/dbt debug`.

## ClickHouse

```sql
-- размеры слоёв
SELECT database, name, total_rows FROM system.tables
WHERE database IN ('raw', 'bronze', 'silver', 'gold', 'cube') AND engine LIKE '%MergeTree'
ORDER BY database, name;

-- словари
SELECT name, element_count, status FROM system.dictionaries WHERE database = 'silver';

-- последний сгенерированный день
SELECT max(created_at) FROM raw.ecommerce__orders;
```

---

# Что дальше

- [ ] Доработки дашборда и экспорт его в yaml — в [BI_README.md](BI_README.md#что-дальше).
- [ ] `./refresh.sh` по расписанию (cron / launchd).
- [ ] Production-режим Cube (`CUBEJS_DEV_MODE=false`, JWT) — кубы скрыты, наружу только views.
- [ ] Нормализация стран (Brasil/Brazil, Deutschland/Germany, España/Spain) в silver.
