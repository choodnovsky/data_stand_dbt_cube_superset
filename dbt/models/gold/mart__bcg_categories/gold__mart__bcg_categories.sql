{{ config(
    schema='gold'
    , alias='mart__bcg_categories'
    , tags=['gold', 'mart', 'bcg']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='(department, category)'
) }}

{#
    Матрица BCG (бостонская) по категориям товаров. 1 строка = 1 категория отдела (Swim есть и в Men, и в Women).
    Снимок на дату последнего заказа; текущий год — 12 полных календарных месяцев перед месяцем снимка
    (то же окно, что у ABC-XYZ), прошлый год — 12 месяцев перед ним.
    Продажа = позиция не в статусе Cancelled / Returned (как net_revenue в Cube).

    Относительная доля — выручка категории к выручке лидера её отдела (у лидера = 1).
    Рост — выручка текущего года к прошлому. Порог роста — рост магазина в целом: на этих данных растут
    все категории (8…21% в год), и классический порог «рост рынка 10%» почти всех отнёс бы к высокому росту.
    Квадрант — макрос bcg_quadrant (macros/business_rules.sql).
    Категория без продаж в прошлом году (рост не определён) в матрицу не попадает.
#}

WITH
bounds AS (
    SELECT
        toDate(max(order_created_at))                   AS snapshot_date
        , toStartOfMonth(snapshot_date)                 AS current_end
        , current_end - INTERVAL 12 MONTH               AS current_start
        , current_end - INTERVAL 24 MONTH               AS previous_start
    FROM {{ ref('gold__fct__sales_detail') }}
)
,
by_category AS (
    SELECT
        {{ department_label('s.department') }}          AS department
        , s.category                                    AS category
        , sumIf(s.sale_price, s.order_created_at >= b.current_start)  AS net_revenue
        , sumIf(s.sale_price, s.order_created_at <  b.current_start)  AS net_revenue_prev
    FROM {{ ref('gold__fct__sales_detail') }} AS s FINAL
    CROSS JOIN bounds AS b
    WHERE {{ is_sold('s.order_item_status') }}
      AND s.order_created_at >= b.previous_start
      AND s.order_created_at <  b.current_end
    GROUP BY department, category
    HAVING net_revenue_prev > 0
)
,
measured AS (
    SELECT
        *
        , net_revenue / net_revenue_prev - 1                            AS revenue_growth
        , net_revenue / sum(net_revenue) OVER ()                        AS revenue_share
        , net_revenue / max(net_revenue) OVER (PARTITION BY department) AS relative_share
        , sum(net_revenue) OVER () / sum(net_revenue_prev) OVER () - 1  AS store_growth
    FROM by_category
)

SELECT
    b.snapshot_date                                     AS snapshot_date
    , b.current_start                                   AS window_start
    , b.current_end - INTERVAL 1 DAY                    AS window_end
    , m.department                                      AS department
    , m.category                                        AS category
    , m.net_revenue                                     AS net_revenue
    , m.net_revenue_prev                                AS net_revenue_prev
    , m.revenue_growth                                  AS revenue_growth
    , m.revenue_share                                   AS revenue_share
    , m.relative_share                                  AS relative_share
    , m.store_growth                                    AS store_growth
    , {{ bcg_quadrant('m.relative_share', 'm.revenue_growth', 'm.store_growth') }} AS bcg_quadrant
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM measured AS m
CROSS JOIN bounds AS b
