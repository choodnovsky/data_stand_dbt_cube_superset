# BI: дашборд в Superset поверх Cube

Всё, что касается дашборда: датасеты, метрики, когорты, фильтры, проверка цифр и макет.
Техническая часть (слои dbt, Cube, синхронизация Superset через ORM) — в [README.md](README.md).

## Принципы

- **Дашборд на английском, документация на русском.** Подписи метрик и колонок берутся из `title` в cube yml (английские). `description` и комментарии остаются русскими.
- **Superset работает только с Cube views.** Сырые кубы и прямые SQL к ClickHouse для дашборда не используются.
- **Метрика Superset — это ссылка на меру Cube:** `MEASURE(retention_d7)`. Логика живёт в cube yml, в Superset её нет.
  Мера, которой нет в списке метрик, всё равно доступна через Custom SQL: `MEASURE(orders_d30)`.
- **Источник правды — Cube.** Состав метрик, подписи и форматы приводятся к Cube view синхронизацией
  через ORM Superset ([README → «Синхронизация датасета с Cube view»](README.md#синхронизация-датасета-с-cube-view)). Правки подписей прямо в UI перетрёт следующая синхронизация.
- **Проценты хранятся долями (0.0547), а не `× 100`.** Формат `.2%` задаётся в метрике датасета, и Superset сам покажет 5.47%. Деньги показываются в формате `,.2f`, счётчики — в `,d`.
- **Поле Currency у метрик пустое.** Формат денег задаётся через `d3format`, отдельная валюта на дашборде не нужна.
- **`metric_name` после того, как метрика попала в чарты, не переименовываем:** чарты ссылаются на это имя. Менять `verbose_name` безопасно.

## Датасеты

| id | Датасет (view) | Для чего | Главная дата |
|---|---|---|---|
| 2 | `sales` | продажи: выручка, маржа, заказы, возвраты; разрезы по товару, клиенту, статусу | `order_created_at` (Order Date) |
| 3 | `cohorts` | когорты покупателей: retention, ARPU, AOV, возвраты, чёрн | `cohort_date` (First Order Date) |

## Метрики продаж (`sales`)

| Метрика | Подпись | Смысл |
|---|---|---|
| `revenue` | Revenue (gross) | все позиции, включая отменённые и возвращённые |
| `net_revenue` | Revenue (net) | без `Cancelled` и `Returned`, то есть реально заработанное |
| `net_revenue_share` | Net Revenue Share | net / gross |
| `cancelled_revenue` | Cancelled Revenue | отменённые позиции: денег не было |
| `returned_revenue` | Returned Revenue | возвращённые позиции: деньги вернули |
| `total_cost`, `net_cost` | Cost (gross), Cost (net) | себестоимость всех позиций / только оставшихся у покупателя |
| `margin`, `net_margin` | Margin, Margin (net) | `sale_price − cost`, скидки учтены |
| `margin_pct`, `net_margin_pct` | Margin %, Margin % (net) | маржа / выручка, хранится долей |
| `orders_count` | Orders | уникальные заказы |
| `buyers` | Buyers | уникальные покупатели |
| `avg_check` | AOV | средний чек = выручка / заказы |
| `return_rate` | Return Rate | возвращённые позиции / все позиции |

### Воронка выручки

Gross и net — это не два разных способа посчитать одно и то же, а начало и конец воронки.
Пары нельзя смешивать: `Cost (gross)` идёт в пару к gross, `Cost (net)` — к net.

```
Revenue (gross)        все оформленные позиции
 − Cancelled Revenue   отменены — денег не было
 − Returned Revenue    возвращены — деньги отдали
 = Revenue (net)       осталось у магазина (Processing / Shipped / Complete)
 − Cost (net)          себестоимость оставшихся позиций
 = Margin (net)        заработано;  Margin % (net) = Margin (net) / Revenue (net)
```

2026 год: 25 452 106 − 3 771 050 − 2 585 909 = **19 095 147**; − 9 185 063 = **9 910 083** (51.9%).
Типичная ошибка: `Revenue (net) − Cost (gross)` = 6 848 977 — себестоимость отменённых и возвращённых
позиций вычитается из выручки, в которой их уже нет.

## Когорты покупателей (`cohorts`)

**Когорта — это покупатели, которые сделали первую покупку в периоде.** День 0 = `first_order_at`, в датасете это колонка `cohort_date`. Это ритейл-подход: регистрация без покупки в когорту не попадает.

| Метрика | Подпись | Смысл |
|---|---|---|
| `cohort_size` | Cohort Size | ёмкость когорты: все, кто впервые купил в периоде (день 0) |
| `retention_dN` | Retention DN | доля когорты, купившая **ровно на день N** после первой покупки. D0 = 100% |
| `retention_window_dN` | Window Retention DN | доля, купившая **хотя бы раз за дни 1…N**. Окна D0 нет |
| `returned_dN`, `returned_window_dN` | Returned Buyers … | числители этих долей (люди) |
| `revenue_dN` | Revenue DN | net-выручка когорты за дни 0…N, нарастающая |
| `arpu_dN` | ARPU DN | `revenue_dN` / ёмкость: накопленный LTV на покупателя |
| `orders_dN`, `avg_check_dN` | Orders DN, AOV DN | net-заказы за 0…N и средний чек |
| `items_dN`, `returned_items_dN`, `return_rate_dN` | Items / Returned Items / Return Rate DN | доля возвращённых позиций за 0…N |
| `churn_base`, `churned`, `churn_rate` | Churn Base, Churned, Churn Rate | ушедшие: нет покупок дольше 90 дней на дату среза |

Горизонты: **0, 1, 3, 7, 14, 30, 60, 90, 180, 365** — каждый отдельной мерой (`retention_d7`, `arpu_d30`). Фильтра горизонта на дашборде нет.

### Как читать

- **Retention на день N и retention за окно — это разные вопросы.** Retention на день N отвечает, вернулись ли покупатели именно на седьмой день. Окно отвечает, вернулись ли они вообще за неделю. Окно всегда ≥ дня N и растёт с N.
- **Матурити, то есть пусто вместо нуля.** В знаменатель метрики DN попадают только покупатели, у которых день N уже наступил на дату среза. Это последний день данных — вчера (данные дописываются каждый день, см. [README → источник данных](README.md#источник-данных-scriptsfresh_datapy)).
  Пример: в когорту недели 23.11.2026 вошли 537 покупателей, а до D7 дожили только 166 из них. Retention D7 = 1/166 = 0.60%. Если делить на все 537, получилось бы 0.19%, то есть ложный провал.
  У когорты, где день N не наступил ни у кого, метрика DN равна **NULL**, а не 0. Поэтому треугольник когорт обрывается, а не падает в ноль.
- **Ёмкость когорты на дашборде одна, `cohort_size`.** Знаменатели «доживших до N» служебные, в датасете их нет.
- **Чёрн:** покупатель ушёл, если с его последней покупки прошло больше 90 дней. В базу попадают только те, кто купил впервые не меньше 90 дней назад, иначе уйти они ещё не успели.
  - Около 85% ушедших в старых когортах — это свойство синтетических данных: повторных покупок мало.
  - Когорты последних трёх месяцев имеют частичную базу или пустые. Например, у 2026-09 база 116 человек и чёрн 40.5%, а у 2026-10 значение NULL.
- **Гранулярность честная.** Уникальные покупатели пересчитываются на выбранном Time Grain. Недельная когорта ≠ сумма дневных: 1736 против 1752, потому что один человек мог купить в два дня одной недели. Переключение Grain day/week/month даёт правильные числа.

### Свежие дни «дозревают»

Статусы заказов меняются со временем (CDC): Processing → Shipped → Complete / Returned. Поэтому у последних
~10 дней возвратов, доставок и net-выручки меньше, чем будет потом. Пример среза на 2026-12-02 (позиции по дате заказа):

| Дата заказа | Processing | Shipped | Complete | Returned |
|---|---|---|---|---|
| 2026-12-02 | 1276 | 208 | 9 | 3 |
| 2026-11-29 | 0 | 882 | 524 | 23 |
| 2026-11-24 | 0 | 0 | 1378 | 194 |

Это не провал, а незрелые данные. Return Rate и средний срок доставки честно сравнивать по периодам старше ~2 недель.

## Фильтры и кросс-фильтры

- Native filters и кросс-фильтры сопоставляют датасеты **по имени колонки**. Если колонка с одинаковым смыслом называется в `sales` и `cohorts` одинаково (`country`, `age_group`, `gender`, `traffic_source`), один фильтр работает на обе вкладки.
- **Time grain** (фильтр `Grain`) превращается в `DATE_TRUNC` и уходит в Cube как гранулярность. Поэтому уникальные пересчитываются честно, а не суммируются.
- **Time range** работает по главной дате датасета: для `sales` это Order Date, для `cohorts` — First Order Date (дата когорты).
- Кросс-фильтры на дашборде включены.

Текущие фильтры дашборда `Sales report`:

| Фильтр | Тип | Колонка |
|---|---|---|
| Grain | time grain | — |
| Time range | time range | главная дата датасета |
| Department | select | `department` (`sales`) |
| Country | select | `country` (`sales`) |

## Нарастающий итог и скользящие окна

- Считаются в Superset: Advanced analytics → **Cumulative sum** (или Rolling window → Sum / Mean, periods = 7)
  над обычной мерой, например `net_revenue`.
- Накопление начинается с начала Time range и пересчитывается под любые фильтры и разрезы, включая `brand`.
- В Cube оконных мер нет: `rolling_window` генерирует non-equi JOIN, который ClickHouse 24.8 не выполняет.
- В Mixed timeseries у Query B свой блок Advanced analytics (`rolling_type_b`). Кумулятивной метрике даём
  свою подпись (Custom SQL `MEASURE(net_revenue)` → label «Revenue (net, cumulative)»), иначе в легенде
  будет два одинаковых «Revenue (net)».

## Как проверить цифру на чарте

| Где | Что видно |
|---|---|
| Chart → `…` → **View query** | SQL, который Superset отправил в Cube (`MEASURE(...)`, `DATE_TRUNC`) |
| Cube Playground → **Generated SQL** | SQL, в который Cube развернул меры для ClickHouse |
| ClickHouse `system.query_log` | что реально выполнилось и сколько строк прочитано. Нет запроса — значит, ответ пришёл из rollup |
| `checks/cohorts_buyers_weekly.sql` | независимый SQL для сверки когорт и чёрна |

Что уже сверено с независимым SQL:
- недельные когорты 2025 года, 357 ячеек, расхождений 0: cohort size D30, retention D1/D7, window D30, ARPU D30, AOV D30, return rate D30;
- чёрн по 24 месячным когортам 2025–2026, расхождений 0.

## Дашборд `Sales report`: что есть сейчас

| # | Чарт | Тип | Датасет | Метрики |
|---|---|---|---|---|
| 2 | net_revenue | Big Number | sales | `net_revenue` |
| 9 | gross_revenue | Big Number | sales | `revenue` |
| 3 | net_margin_pct | Big Number | sales | `net_margin_pct` |
| 4 | orders_count | Big Number | sales | `orders_count` |
| 5 | avg_check | Big Number | sales | `avg_check` |
| 6 | return_rate | Big Number | sales | `return_rate` |
| 7 | Revenue: gross, net, net cumulative | Mixed timeseries | sales | A: `net_revenue`, `revenue` (столбцы); B: `net_revenue` + Cumulative sum (линия, правая ось) |
| 1 | ARPU cohorts | Table | cohorts | `arpu_d1 … arpu_d365` |
| 8 | RR cohorts | Table | cohorts | `cohort_size`, `retention_d0`, `retention_window_d1 … d365` |
| 10 | Top 10 categories by margin (net) | Bar | sales | `net_margin` |
| 11 | Brands: revenue funnel | Table | sales | Orders → Revenue (gross) → Cancelled → Returned → Revenue (net) → Cost (net) → Margin (net) → Margin % (net); сортировка по net |

## Целевой макет

```
┌ Filters ─────────┐ ┌ Tabs: [ Sales ] [ Cohorts ] ───────────────────────────────────────┐
│ Time range  2026 │ │ Sales                                                              │
│ Grain       Month│ │ ┌ Revenue (net) ┐┌ Margin % (net) ┐┌ Orders ┐┌ AOV ┐┌ Return Rate ┐│
│ Department  All  │ │ └───────────────┘└────────────────┘└────────┘└─────┘└─────────────┘│
│ Country     All  │ │ ┌ Revenue by month: gross, net, cumulative (line) ────────────────┐│
│                  │ │ └─────────────────────────────────────────────────────────────────┘│
│                  │ │ ┌ Top-10 categories, net ─┐┌ Brands: net, margin %, return % ─────┐│
│                  │ │ └─────────────────────────┘└──────────────────────────────────────┘│
│ [Apply] [Clear]  │ │ ┌ Revenue (net) by country ┐┌ Item status mix ─────────────────────┐│
└──────────────────┘ │ └──────────────────────────┘└──────────────────────────────────────┘│
                     │ Cohorts                                                            │
                     │ ARPU triangle D0…D365 · Retention triangle · ARPU D30 by cohort    │
                     │ (line) · Churn Rate by month                                       │
                     └────────────────────────────────────────────────────────────────────┘
```

## Что дальше

- [ ] Переименовать чарты по-человечески: `net_revenue` → «Revenue (net)», `avg_check` → «AOV» и т. д.
- [ ] Вкладки Sales / Cohorts, KPI-ряд, графики по макету.
- [ ] Чарты когорт: треугольник retention, линия `arpu_d30` по когортам, Churn Rate по месяцам.
- [ ] Убрать из датасета `cohorts` служебную метрику `count` (`COUNT(*)`, создаётся Superset по умолчанию).
- [ ] Экспорт дашборда в yaml (`superset export-dashboards`) и коммит в репозиторий.
