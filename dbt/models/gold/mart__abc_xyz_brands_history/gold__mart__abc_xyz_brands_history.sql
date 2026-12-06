{{ config(
    schema='gold'
    , alias='mart__abc_xyz_brands_history'
    , tags=['gold', 'mart', 'abc_xyz', 'history']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='(snapshot_date, brand)'
) }}

{#
    История ABC-XYZ брендов: помесячные снимки за последние var('history_months') = 24 месяца.
    1 строка = 1 бренд × 1 снимок. Снимок — на первое число месяца, окно — 12 полных месяцев перед ним.
    Пороги классов — макросы abc_class / xyz_class (macros/business_rules.sql).
    Текущий снимок gold__mart__abc_xyz_brands берётся из последнего снимка истории.

    Снимки пересчитываются задним числом из текущих данных при каждом dbt build: статусы позиций —
    актуальные (возврат, оформленный позже, уже исключён и из старого снимка). Так все снимки
    посчитаны по одним правилам и на одних данных, и переход между ними — изменение спроса, а не данных.

    Переход: класс бренда в предыдущем снимке (месяцем раньше); 'New' — бренда в прошлом снимке не было
    (не продавался 12 месяцев). Для этого считается на один снимок больше, самый ранний служит только «прошлым».
#}

{% set months = var('abc_xyz_window_months') %}

WITH
snapshots AS (
    {{ monthly_snapshots() }}
)
,
-- сначала сворачиваем позиции до бренд × месяц × отдел × категория: снимков 25, а строк в агрегате в сотни раз меньше
item_month AS (
    SELECT
        s.brand                                         AS brand
        , {{ department_label('s.department') }}   AS department
        , s.category                                    AS category
        , toStartOfMonth(s.order_created_at)            AS sales_month
        , count()                                       AS units
        , sum(s.sale_price)                             AS net_revenue
        , uniqExactState(s.product_id)                  AS products
    FROM {{ ref('gold__fct__sales_detail') }} AS s FINAL
    WHERE {{ is_sold('s.order_item_status') }}
    GROUP BY brand, department, category, sales_month
)
,
windowed AS (
    SELECT s.snapshot_date, i.*
    FROM item_month AS i
    CROSS JOIN snapshots AS s
    WHERE i.sales_month >= s.snapshot_date - INTERVAL {{ months }} MONTH
      AND i.sales_month <  s.snapshot_date
)
,
demand AS (
    -- среднее и стандартное отклонение по 12 месяцам через суммы: нулевые месяцы дают 0 в обе суммы
    SELECT
        snapshot_date
        , brand
        , count()                                       AS months_with_sales
        , sum(units) / {{ months }}                     AS avg_monthly_units
        , sqrt(greatest(sum(units * units) / {{ months }} - pow(sum(units) / {{ months }}, 2), 0)) AS std_monthly_units
    FROM (
        SELECT snapshot_date, brand, sales_month, sum(units) AS units
        FROM windowed
        GROUP BY snapshot_date, brand, sales_month
    )
    GROUP BY snapshot_date, brand
)
,
-- основной отдел и категория бренда в окне — где у него больше всего выручки. Ничья (по 100 в двух
-- категориях) решается по имени: иначе argMax брал бы любую, и основная категория менялась бы от сборки к сборке;
-- выручка округлена до копеек — сумма Float в несколько потоков отличается в последних знаках
main_department AS (
    SELECT snapshot_date, brand, argMax(department, (round(revenue, 2), department)) AS main_department
    FROM (SELECT snapshot_date, brand, department, sum(net_revenue) AS revenue
          FROM windowed GROUP BY snapshot_date, brand, department)
    GROUP BY snapshot_date, brand
)
,
main_category AS (
    SELECT snapshot_date, brand, argMax(category, (round(revenue, 2), category)) AS main_category
    FROM (SELECT snapshot_date, brand, category, sum(net_revenue) AS revenue
          FROM windowed GROUP BY snapshot_date, brand, category)
    GROUP BY snapshot_date, brand
)
,
brands AS (
    SELECT
        snapshot_date
        , brand
        , sum(net_revenue)                              AS net_revenue
        , sum(units)                                    AS units
        , uniqExactMerge(products)                      AS products_sold
    FROM windowed
    GROUP BY snapshot_date, brand
)
,
ranked AS (
    SELECT
        br.snapshot_date                                AS snapshot_date
        , br.brand                                      AS brand
        , br.net_revenue                                AS net_revenue
        , br.units                                      AS units
        , br.products_sold                              AS products_sold
        , dp.main_department                            AS main_department
        , ct.main_category                              AS main_category
        , d.months_with_sales                           AS months_with_sales
        , d.avg_monthly_units                           AS avg_monthly_units
        , d.std_monthly_units                           AS std_monthly_units
        , d.std_monthly_units / d.avg_monthly_units     AS demand_cv
        , br.net_revenue / sum(br.net_revenue) OVER (PARTITION BY br.snapshot_date) AS revenue_share
        , sum(br.net_revenue) OVER (PARTITION BY br.snapshot_date ORDER BY round(br.net_revenue, 2) DESC, br.brand
                                    ROWS UNBOUNDED PRECEDING)
            / sum(br.net_revenue) OVER (PARTITION BY br.snapshot_date) AS cum_revenue_share
        , row_number() OVER (PARTITION BY br.snapshot_date ORDER BY round(br.net_revenue, 2) DESC, br.brand) AS revenue_rank
    FROM brands AS br
    INNER JOIN demand          AS d  ON d.snapshot_date  = br.snapshot_date AND d.brand  = br.brand
    INNER JOIN main_department AS dp ON dp.snapshot_date = br.snapshot_date AND dp.brand = br.brand
    INNER JOIN main_category   AS ct ON ct.snapshot_date = br.snapshot_date AND ct.brand = br.brand
)
,
classified AS (
    SELECT
        *
        , {{ abc_class('cum_revenue_share') }}           AS abc_class
        , {{ xyz_class('demand_cv') }}                   AS xyz_class
        , concat(abc_class, xyz_class)                  AS abc_xyz_class
    FROM ranked
)
,
with_prev AS (
    SELECT
        *
        , lagInFrame(snapshot_date) OVER w              AS lag_snapshot
        , lagInFrame(abc_class) OVER w                  AS lag_abc
        , lagInFrame(abc_xyz_class) OVER w              AS lag_abc_xyz
    FROM classified
    WINDOW w AS (PARTITION BY brand ORDER BY snapshot_date ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
)

SELECT
    snapshot_date
    , snapshot_date - INTERVAL {{ months }} MONTH       AS window_start
    , snapshot_date - INTERVAL 1 DAY                    AS window_end
    , brand
    , main_department
    , main_category
    , products_sold
    , net_revenue
    , units
    , months_with_sales
    , avg_monthly_units
    , std_monthly_units
    , demand_cv
    , revenue_share
    , cum_revenue_share
    , revenue_rank
    , abc_class
    , xyz_class
    , abc_xyz_class
    -- предыдущий снимок: lag берёт прошлую строку бренда, она подходит, только если это ровно месяц назад
    , if(lag_snapshot = snapshot_date - INTERVAL 1 MONTH, lag_abc, 'New')     AS prev_abc_class
    , if(lag_snapshot = snapshot_date - INTERVAL 1 MONTH, lag_abc_xyz, 'New') AS prev_abc_xyz_class
    , prev_abc_xyz_class != abc_xyz_class               AS class_changed
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM with_prev
WHERE snapshot_date > (SELECT min(snapshot_date) FROM snapshots)
