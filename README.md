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
| gold | dbt incremental / table | широкий факт продаж, дневная витрина, снимки ABC-XYZ (бренды) и RFM (покупатели) |
| cube | dbt table / view | звезда для семантического слоя: `fct_order_items`, `fct_orders`, `dim_users`, `dim_products` |
| семантика | Cube | меры, связи, views `sales` / `orders_overview` / `cohorts` / `abc_xyz` / `rfm`, rollup в Cube Store |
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
| `scripts/create_raw.sql` | DDL сырого слоя `raw` |
| `scripts/fresh_data.py` | «живой» источник: первичная загрузка CSV, история и новые дни до вчера, CDC статусов, `dbt build` |
| `scripts/load_raw_from_csv.sql` | ручная заливка CSV в raw (то же, что делает `fresh_data.py --reset`) |
| `dbt/` | dbt-проект: модели bronze / silver / gold / cube, seeds, макросы, тесты, Dockerfile |
| `cube/model/cubes/` | кубы `order_items`, `orders`, `users`, `products`, `abc_xyz_brands`, `rfm_users`: меры, измерения, связи, rollup |
| `cube/model/views/` | views `sales`, `orders_overview`, `cohorts`, `abc_xyz`, `rfm` — то, что видит Superset |
| `cube/.env.example` | шаблон подключения Cube к ClickHouse |
| `superset/Dockerfile` | официальный образ + драйверы, конфиг и логотип |
| `superset/assets/vc-logo.svg` | логотип для темы Superset (вектор) |
| `superset/superset_config.py` | конфиг Superset: фича-флаги (`CHART_PLUGINS_EXPERIMENTAL` для KPI с сравнением периодов) и фирменная тема |
| `checks/` | независимый SQL для сверки когорт с Cube |
| `scripts/build_demo.py` | выгрузка данных дашборда из Cube в статическое демо `docs/` |
| `docs/` | статическое демо дашборда для GitHub Pages: `index.html` (ECharts), `data.js` (сгенерирован) |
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

Одна команда: CSV → raw, все модели dbt, генерация истории от конца исходника (2024-01-17) до вчера,
`dbt build`. Дальше раз в день:

```bash
python3 scripts/fresh_data.py --apply
```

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

```bash
docker compose exec superset superset fab create-admin
```

```bash
docker compose exec superset superset init
```

Подключение (Settings → Database Connections → PostgreSQL):
`postgresql://<CUBE_SQL_USER>:<CUBE_SQL_PASSWORD>@cube:15432/cube`.
Хост `cube` — имя сервиса в docker-сети. Датасеты: `public.sales`, `public.cohorts`; метрики — `MEASURE(<мера>)`,
состав и подписи приводятся к Cube синхронизацией (см. «Superset ↔ Cube»).

Сам дашборд хранится в метабазе Superset (volume `superset_home`) и в репозиторий пока не выгружен:
его устройство, чарты и фильтры описаны в [BI_README.md](BI_README.md), экспорт в yaml — в планах.

### 6. Статическое демо (GitHub Pages)

Superset — серверное приложение, на GitHub Pages его не поднять. Поэтому в репозитории лежит статический снимок
дашборда: те же семь вкладок, те же меры Cube, но данные зафиксированы на дату выгрузки, а фильтров нет.
Демо: <https://choodnovsky.github.io/data_stand_dbt_cube_superset/>.

```bash
python3 scripts/build_demo.py
```

| Шаг | Что происходит |
|---|---|
| окно | берётся из витрины ABC-XYZ: 12 полных месяцев до месяца последнего заказа; KPI сравниваются с теми же месяцами годом раньше, когорты — за 24 месяца |
| данные | запросы к Cube REST API (`/cubejs-api/v1/load`, JWT из `CUBE_API_SECRET`) к тем же views, что у Superset: `sales`, `cohorts`, `abc_xyz`, `rfm` |
| `docs/data.js` | результат одним объектом `window.DEMO` (~220 КБ); 2,6 тыс. брендов ABC-XYZ — колонками, а не объектами, чтобы файл был компактным |
| `docs/index.html` | страница без сборки: ECharts из CDN, тема и шрифт как в Superset; вкладка рисуется при первом открытии, адрес вкладки — в `#hash` (`…/#rfm`) |
| `docs/.nojekyll` | GitHub Pages отдаёт файлы как есть, без обработки Jekyll |

Доли и средние, которые в Superset считает Cube на лету (маржа по категориям, доля возвратов), в демо
считаются в браузере из аддитивных сумм — так из одной выгрузки строятся все разрезы.

Публикация: Settings → Pages → Build and deployment → Source: *Deploy from a branch*, ветка `master`,
папка `/docs`. После обновления данных достаточно перезапустить скрипт и закоммитить `docs/data.js`.
Локальный просмотр: `python3 -m http.server 8765 --directory docs`.

---

# Источник данных: `scripts/fresh_data.py`

Исходный CSV заканчивается 2024-01-17. Генератор продолжает его до вчерашнего дня и ведёт себя как OLTP-система:
каждый день появляются новые пользователи и заказы, а статусы недавних заказов меняются.

```bash
python3 scripts/fresh_data.py                  # dry-run: что будет сделано
python3 scripts/fresh_data.py --apply          # новые дни до вчера + CDC статусов + dbt build
python3 scripts/fresh_data.py --reset --apply  # первичная загрузка: raw из data/*.csv + история до вчера + dbt
python3 scripts/fresh_data.py --db raw_test --apply --no-dbt   # прогон на копии raw, без dbt
```

| Режим | Шаги |
|---|---|
| `--reset --apply` | `TRUNCATE` raw → `dbt build --full-refresh --exclude resource_type:seed` (пустые модели) → CSV → raw через `file()` (сначала `distribution_centers` + `SYSTEM RELOAD DICTIONARY`) → история до вчера → `dbt build` |
| `--apply` | дни после последнего сгенерированного до вчера → новые версии заказов со сменившимся статусом → `dbt build`. Пропущенные дни догоняются сами |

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

## Объём данных (срез 2026-12-02)

| | |
|---|---|
| Период | 2019-01-06 … 2026-12-02 |
| Заказы / позиции / пользователи | 944 825 / 1 369 742 / 374 068 |
| Revenue (gross) по годам | 2024: 21.6 млн · 2025: 24.9 млн · 2026: 25.5 млн |
| `dbt build` | 19 моделей, 97 тестов, 1 seed |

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
- Производные поля: `delivery_days`, `is_returned`, `profit`, `full_name`; перекодировка `gender`, `department` → 0/1.
- Подстановки из словарей: город по стране, название склада.
- `ReplacingMergeTree(_version)` у orders / order_items, `ReplacingMergeTree(_loaded_at)` у справочных таблиц.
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
silver.* (FINAL) ──LEFT JOIN──▶ gold.fct__sales_detail (1 строка = 1 позиция) ──GROUP BY день──▶ gold.fct__sales_agg_daily
```

```sql
{{ config(
    materialized='incremental', incremental_strategy='append',
    engine='ReplacingMergeTree(_loaded_at)', order_by='order_item_id',
    partition_by='toYYYYMM(order_created_at)',
    post_hook="{{ optimize_table() }}"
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
- Метрики витрины: `total_profit` = `sale_price − cost` (с учётом скидок); `avg_delivery_days` —
  `avgIfOrNull(delivery_days, delivered_at IS NOT NULL)`, только по доставленным (`avgIf` на пустой выборке дал бы `NaN`).

### Снимки ABC-XYZ и RFM

```
gold.fct__sales_detail (FINAL) ──▶ gold.mart__abc_xyz_brands   (1 строка = 1 бренд)
                               └─▶ gold.mart__rfm_users         (1 строка = 1 покупатель)
```

- `materialized='table'`: пересчитываются целиком при каждом `dbt build` (2.6 тыс. и 270 тыс. строк).
- Дата снимка — день последнего заказа в данных, а не `today()`: результат детерминирован и сдвигается вместе с данными.
- Продажа = позиция не в статусе Cancelled / Returned — то же определение, что у `net_revenue` в Cube.
- **ABC-XYZ.** Окно — 12 полных календарных месяцев перед месяцем снимка. Среднее и стандартное отклонение
  помесячных продаж считаются через суммы `sum(units)` и `sum(units²)` по 12 месяцам — месяцы без продаж входят нулём
  без генерации календаря. ABC — накопленная доля выручки (≤ 80% / ≤ 95%), XYZ — CV (≤ 25% / ≤ 50%).
  Основной отдел и категория бренда — `argMax` по выручке.
- **RFM.** Границы квинтилей R и M — `quantilesExact(0.2, 0.4, 0.6, 0.8)` и сравнение с порогами: `ntile()`
  раскидал бы одинаковые значения по разным баллам. F — фиксированные пороги 1…5+. Сегмент — `multiIf` по R × F.
- Тесты: уникальность ключа, `accepted_values` для классов, баллов и сегментов, `relationships` покупателя
  с silver, `min_value` для выручки, CV, давности и частоты.

## Cube (схема для семантического слоя)

| Модель | Тип | Что это |
|---|---|---|
| `fct_order_items` | table | позиция заказа, дата события `order_created_at`, `margin = sale_price − cost`, `delivery_days = NULL` у недоставленных |
| `fct_orders` | table | заказ |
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

`dbt build`: 97 тестов. Один `WARN` — аномалия исходника `not_before` (см. выше), остальные `PASS`.

| Тест | Где | Замечание для ClickHouse |
|---|---|---|
| `unique` | ключи, `(id, _version)` | в ReplacingMergeTree полезен и в silver/gold: дубли живут до слияния |
| `not_null` | `Nullable`-колонки | на не-Nullable бесполезен: NULL при вставке уже стал `0` / `''` |
| `accepted_values` | статусы, флаги 0/1 | для чисел `quote: false`; NULL пропускает |
| `relationships` | внешние ключи | `severity: warn`, если родителя отфильтровали в silver |

Кастомные generic-тесты (`dbt/tests/generic/`) — SELECT, возвращающий плохие строки:

| Тест | Проверяет |
|---|---|
| `min_value` | значение не меньше порога (`sale_price`, `revenue`, `delivery_days`) |
| `no_string_null_values` | нет строки `'null'` |
| `is_valid_sku_length` | длина SKU = 32 символа (`char_length`) |
| `not_before` | дата не раньше другой даты (`other_column`), NULL пропускаются: отгрузка → доставка → возврат |

Принципы: тест там, где колонка **меняется**; без тавтологий (`WHERE sale_price > 0` в модели уже гарантирует `> 0`);
в описании колонки — где гарантия; `warn` — «знать, но сборку не останавливать».

---

# Макросы и индексы

| Макрос | Назначение |
|---|---|
| `generate_schema_name` | custom schema как есть (`bronze`, а не `dwh_bronze`) |
| `create_audit_log` | `on-run-start`: создаёт `audit.load_log` |
| `optimize_table` | `OPTIMIZE TABLE {{ this }} FINAL` в post-hook |
| `add_index` | Data Skipping Index через `ALTER TABLE … ADD INDEX IF NOT EXISTS` |

Подключение индекса к модели (пример):

```python
post_hook=[
    "{{ add_index('idx_email', '(email)', 'bloom_filter') }}",   # сначала индекс
    "{{ optimize_table() }}"                                     # потом слияние — индекс построится по всем данным
]
```

| Тип индекса | Подходит | Не подходит |
|---|---|---|
| `minmax` | даты, коррелирующие с `ORDER BY` | `sale_price`, `age` — в каждой грануле весь диапазон |
| `bloom_filter` | точечный поиск: `email`, `sku`, `user_id` | диапазоны |
| `set(N)` | значения, сгруппированные сортировкой | `gender` вперемешку |

Проверка: `EXPLAIN indexes = 1 SELECT …` → в блоке `Skip` строка `Granules: 3/23`.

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
Cube cubes/:   order_items ──many_to_one──▶ orders ──many_to_one──▶ users
                    ├──────many_to_one─────────────────────────────▶ users
                    └──────many_to_one─────────────────────────────▶ products
               users ──one_to_many──▶ order_items      (корень когорт)
               rfm_users ──many_to_one──▶ users        (атрибуты покупателя для фильтров)
               abc_xyz_brands                          (без связей)
Cube views/:   sales (корень order_items) · orders_overview (корень orders) · cohorts (корень users)
               abc_xyz (корень abc_xyz_brands) · rfm (корень rfm_users)
Superset:      датасеты только на views
```

- Кубы — `public: false`, строительные блоки. Наружу — views с явным `join_path` и списком `includes`.
- Связи объявляются в фактах в сторону измерений; меры с «размноженной» стороны Cube считает через
  подзапрос по ключам, без задвоения.
- `title` — английские (дашборд на английском), `description` и комментарии — русские.
- Горизонты в `title` — с ведущими нулями (`ARPU D007`, `ARPU D030`): легенда и тултипы Superset
  сортируют подписи как строки. В шаблоне: `D{% if h < 10 %}00{% elif h < 100 %}0{% endif %}{{ h }}`.
  Имена мер (`arpu_d7`) остаются без нулей.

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
| `orders_count`, `buyers` | count_distinct | пересчитываются на гранулярности запроса |
| `avg_check` | number | `{revenue} / nullIf({orders_count}, 0)` |

Оконных мер (`rolling_window`) в модели нет: Cube генерирует для них non-equi JOIN, который ClickHouse 24.8
не выполняет. Нарастающий итог и скользящие окна считает Superset (Advanced analytics → Cumulative sum / Rolling window).

## Pre-aggregation `sales_daily`

```yaml
pre_aggregations:
  - name: sales_daily
    type: rollup
    external: true                       # Cube Store
    measures: [count, revenue, net_revenue, total_cost, margin, net_margin,
               returned_count, returned_revenue, cancelled_revenue, net_cost]
    dimensions: [status, products.department, products.category,
                 users.country, users.age_group, users.traffic_source]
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
      every: 10 minute
```

- В rollup только аддитивные меры; `margin_pct`, `return_rate` и другие отношения считаются поверх них.
- Запрос попадает в rollup, если все его меры и измерения есть в rollup, а гранулярность ≥ day.
  Тогда в ClickHouse он не идёт вовсе (видно по `system.query_log`). `count_distinct` и разрез по `brand` — мимо rollup.
- `refresh_key` по данным, а не по таймеру: новая версия CDC в старой партиции тоже вызывает пересборку.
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
- Датасеты только на views: `sales`, `cohorts`, `abc_xyz`, `rfm`. Метрика датасета — ссылка на меру: `MEASURE(net_revenue)`.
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
- [ ] `fresh_data.py --apply` по расписанию (cron / launchd).
- [ ] Production-режим Cube (`CUBEJS_DEV_MODE=false`, JWT) — кубы скрыты, наружу только views.
- [ ] Нормализация стран (Brasil/Brazil, Deutschland/Germany, España/Spain) в silver.
