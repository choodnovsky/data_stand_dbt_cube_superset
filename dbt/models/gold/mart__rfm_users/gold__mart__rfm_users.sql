{{ config(
    schema='gold'
    , alias='mart__rfm_users'
    , tags=['gold', 'mart', 'rfm']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='user_id'
) }}

{#
    RFM-сегментация покупателей. 1 строка = 1 покупатель (хотя бы одна выкупленная позиция за всю историю).
    Снимок на дату последнего заказа. Покупка = позиция не в статусе Cancelled / Returned (как net_revenue в Cube).

    R (recency)   — дней от последней покупки до даты снимка; квинтили: недавние → 5.
    F (frequency) — число заказов; фиксированные пороги 1 / 2 / 3 / 4 / 5+ → 1…5:
                    у трети покупателей один заказ, квинтили по F разрезали бы одинаковые значения.
    M (monetary)  — net-выручка покупателя; квинтили: больше → 5.
    Сегмент — по паре R × F (классическая карта RFM-сегментов, макрос rfm_segment), M уточняет ценность внутри сегмента.
#}

WITH
snapshot AS (
    -- без FINAL: у всех версий позиции одна дата заказа
    SELECT toDate(max(order_created_at)) AS snapshot_date
    FROM {{ ref('gold__fct__sales_detail') }}
)
,
buyers AS (
    SELECT
        user_id
        , min(order_created_at)                         AS first_order_at
        , max(order_created_at)                         AS last_order_at
        , uniqExact(order_id)                           AS frequency
        , sum(sale_price)                               AS monetary
    FROM {{ ref('gold__fct__sales_detail') }} FINAL
    WHERE {{ is_sold() }}
    GROUP BY user_id
)
,
measured AS (
    SELECT
        b.*
        , dateDiff('day', toDate(b.last_order_at), s.snapshot_date) AS recency_days
    FROM buyers AS b
    CROSS JOIN snapshot AS s
)
,
-- границы квинтилей R и M; баллы по ним — макрос quintile_score
thresholds AS (
    SELECT
        quantilesExact(0.2, 0.4, 0.6, 0.8)(recency_days) AS r_q
        , quantilesExact(0.2, 0.4, 0.6, 0.8)(monetary)   AS m_q
    FROM measured
)
,
scored AS (
    SELECT
        m.*
        , {{ quintile_score('m.recency_days', 't.r_q', higher_is_better=false) }} AS r_score
        , toUInt8(least(m.frequency, 5))                AS f_score
        , {{ quintile_score('m.monetary', 't.m_q') }}   AS m_score
    FROM measured AS m
    CROSS JOIN thresholds AS t
)

SELECT
    s.snapshot_date                                     AS snapshot_date
    , sc.user_id                                        AS user_id
    , sc.first_order_at                                 AS first_order_at
    , sc.last_order_at                                  AS last_order_at
    , sc.recency_days                                   AS recency_days
    , sc.frequency                                      AS frequency
    , sc.monetary                                       AS monetary
    , sc.r_score                                        AS r_score
    , sc.f_score                                        AS f_score
    , sc.m_score                                        AS m_score
    , concat(toString(r_score), toString(f_score), toString(m_score)) AS rfm_cell
    , {{ rfm_segment('r_score', 'f_score') }}         AS segment
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM scored AS sc
CROSS JOIN snapshot AS s
