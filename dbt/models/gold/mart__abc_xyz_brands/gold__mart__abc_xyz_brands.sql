{{ config(
    schema='gold'
    , alias='mart__abc_xyz_brands'
    , tags=['gold', 'mart', 'abc_xyz']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='brand'
) }}

{#
    ABC-XYZ анализ брендов. 1 строка = 1 бренд, у которого были продажи в окне.
    Снимок на дату последнего заказа; окно — 12 полных календарных месяцев перед месяцем снимка.
    Продажа = позиция не в статусе Cancelled / Returned (как net_revenue в Cube).

    ABC — вклад в выручку: бренды по убыванию net-выручки, накопленная доля ≤ 80% → A, ≤ 95% → B, остальные → C.
    XYZ — стабильность спроса: коэффициент вариации (CV) помесячных продаж в штуках,
          месяцы без продаж = 0. CV ≤ 25% → X, ≤ 50% → Y, больше → Z.
          Пороги ритейловые для штучного спроса: классические 10% / 25% рассчитаны на
          товары повседневного спроса, на брендах одежды X по ним пуст.
#}

{% set months = 12 %}

WITH
bounds AS (
    SELECT
        toDate(max(order_created_at))                                         AS snapshot_date
        , toStartOfMonth(snapshot_date) - INTERVAL {{ months }} MONTH         AS window_start
        , toStartOfMonth(snapshot_date) - INTERVAL 1 DAY                      AS window_end
    FROM {{ ref('gold__fct__sales_detail') }} FINAL
)
,
sales AS (
    SELECT
        s.brand                                         AS brand
        , multiIf(s.department = 1, 'Men', s.department = 0, 'Women', 'Unknown') AS department
        , s.category                                    AS category
        , s.product_id                                  AS product_id
        , toStartOfMonth(s.order_created_at)            AS sales_month
        , s.sale_price                                  AS sale_price
    FROM {{ ref('gold__fct__sales_detail') }} AS s FINAL
    CROSS JOIN bounds AS b
    WHERE s.order_item_status NOT IN ('Cancelled', 'Returned')
      AND toDate(s.order_created_at) BETWEEN b.window_start AND b.window_end
)
,
monthly AS (
    SELECT brand, sales_month, count() AS units
    FROM sales
    GROUP BY brand, sales_month
)
,
demand AS (
    -- среднее и стандартное отклонение по 12 месяцам через суммы: нулевые месяцы дают 0 в обе суммы
    SELECT
        brand
        , count()                                       AS months_with_sales
        , sum(units) / {{ months }}                     AS avg_monthly_units
        , sqrt(greatest(sum(units * units) / {{ months }} - pow(sum(units) / {{ months }}, 2), 0)) AS std_monthly_units
    FROM monthly
    GROUP BY brand
)
,
brands AS (
    SELECT
        brand
        , sum(sale_price)                               AS net_revenue
        , count()                                       AS units
        , uniqExact(product_id)                         AS products_sold
        -- основной отдел и категория бренда — где у него больше всего выручки
        , argMax(department, dept_revenue)              AS main_department
        , argMax(category, cat_revenue)                 AS main_category
    FROM (
        SELECT
            brand, product_id, sale_price, department, category
            , sum(sale_price) OVER (PARTITION BY brand, department) AS dept_revenue
            , sum(sale_price) OVER (PARTITION BY brand, category)   AS cat_revenue
        FROM sales
    )
    GROUP BY brand
)
,
ranked AS (
    SELECT
        br.*
        , d.months_with_sales
        , d.avg_monthly_units
        , d.std_monthly_units
        , d.std_monthly_units / d.avg_monthly_units     AS demand_cv
        , br.net_revenue / sum(br.net_revenue) OVER ()  AS revenue_share
        , sum(br.net_revenue) OVER (ORDER BY br.net_revenue DESC, br.brand ROWS UNBOUNDED PRECEDING)
            / sum(br.net_revenue) OVER ()               AS cum_revenue_share
        , row_number() OVER (ORDER BY br.net_revenue DESC, br.brand) AS revenue_rank
    FROM brands AS br
    INNER JOIN demand AS d ON d.brand = br.brand
)

SELECT
    b.snapshot_date                                     AS snapshot_date
    , b.window_start                                    AS window_start
    , b.window_end                                      AS window_end
    , r.brand                                           AS brand
    , r.main_department                                 AS main_department
    , r.main_category                                   AS main_category
    , r.products_sold                                   AS products_sold
    , r.net_revenue                                     AS net_revenue
    , r.units                                           AS units
    , r.months_with_sales                               AS months_with_sales
    , r.avg_monthly_units                               AS avg_monthly_units
    , r.std_monthly_units                               AS std_monthly_units
    , r.demand_cv                                       AS demand_cv
    , r.revenue_share                                   AS revenue_share
    , r.cum_revenue_share                               AS cum_revenue_share
    , r.revenue_rank                                    AS revenue_rank
    , multiIf(r.cum_revenue_share <= 0.80, 'A', r.cum_revenue_share <= 0.95, 'B', 'C') AS abc_class
    , multiIf(r.demand_cv <= 0.25, 'X', r.demand_cv <= 0.50, 'Y', 'Z')                  AS xyz_class
    , concat(abc_class, xyz_class)                      AS abc_xyz_class
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM ranked AS r
CROSS JOIN bounds AS b
