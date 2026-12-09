{{ config(
    schema='gold'
    , alias='mart__pareto'
    , tags=['gold', 'mart', 'pareto']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='(entity, top_pct)'
) }}

{#
    Кривая Парето: какую долю net-выручки дают самые крупные бренды, товары и покупатели.
    Окно — 12 полных календарных месяцев перед месяцем снимка (как у ABC-XYZ и BCG).
    Продажа = позиция не в статусе Cancelled / Returned (как net_revenue в Cube).

    1 строка = точка кривой: топ-N% объектов (по убыванию выручки) → их доля в выручке.
    top_pct = 0…100, у точки 0 доля 0 — с неё начинается линия.
    Итоги по объекту (одинаковы во всех его строках):
        share_for_80 — какая доля объектов даёт 80% выручки;
        top20_share  — какую долю выручки дают топ-20% объектов;
        gini         — индекс Джини: 0 — выручка поровну у всех, 1 — вся у одного.
#}

WITH
bounds AS (
    SELECT
        toDate(max(order_created_at))                   AS snapshot_date
        , toStartOfMonth(snapshot_date)                 AS current_end
        , current_end - INTERVAL 12 MONTH               AS current_start
    FROM {{ ref('gold__fct__sales_detail') }}
)
,
sales AS (
    SELECT s.brand, s.product_id, s.user_id, s.sale_price
    FROM {{ ref('gold__fct__sales_detail') }} AS s FINAL
    CROSS JOIN bounds AS b
    WHERE {{ is_sold('s.order_item_status') }}
      AND s.order_created_at >= b.current_start
      AND s.order_created_at <  b.current_end
)
,
by_entity AS (
    SELECT 'Brands' AS entity, brand AS entity_key, sum(sale_price) AS revenue FROM sales GROUP BY brand
    UNION ALL
    SELECT 'Products', toString(product_id), sum(sale_price) FROM sales GROUP BY product_id
    UNION ALL
    SELECT 'Buyers', toString(user_id), sum(sale_price) FROM sales GROUP BY user_id
)
,
ranked AS (
    -- место по убыванию выручки и накопленная доля выручки
    SELECT
        entity
        , revenue
        , row_number() OVER w                                       AS rn
        , count() OVER (PARTITION BY entity)                        AS n
        , sum(revenue) OVER w / sum(revenue) OVER (PARTITION BY entity) AS cum_share
    FROM by_entity
    WINDOW w AS (PARTITION BY entity ORDER BY revenue DESC, entity_key
                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
)
,
totals AS (
    SELECT
        entity
        , any(n)                                        AS entities
        , minIf(rn, cum_share >= 0.8) / any(n)          AS share_for_80
        , maxIf(cum_share, rn <= n * 0.2)               AS top20_share
        -- Джини по возрастанию выручки: i = n − rn + 1
        , 2 * sum((n - rn + 1) * revenue) / (any(n) * sum(revenue)) - (any(n) + 1) / any(n) AS gini
    FROM ranked
    GROUP BY entity
)
,
points AS (
    -- объект попадает в точку ceil(rn / n × 100); у точки — накопленная доля её последнего объекта
    SELECT entity, toUInt8(ceil(rn * 100 / n)) AS top_pct, max(cum_share) AS revenue_share
    FROM ranked
    GROUP BY entity, top_pct
    UNION ALL
    SELECT entity, 0, 0 FROM totals
)

SELECT
    b.snapshot_date                                     AS snapshot_date
    , b.current_start                                   AS window_start
    , b.current_end - INTERVAL 1 DAY                    AS window_end
    , p.entity                                          AS entity
    , p.top_pct                                         AS top_pct
    , p.revenue_share                                   AS revenue_share
    , t.entities                                        AS entities
    , t.share_for_80                                    AS share_for_80
    , t.top20_share                                     AS top20_share
    , t.gini                                            AS gini
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM points AS p
INNER JOIN totals AS t ON t.entity = p.entity
CROSS JOIN bounds AS b
