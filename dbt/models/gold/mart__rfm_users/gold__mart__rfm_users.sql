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
    Сегмент — по паре R × F (классическая карта RFM-сегментов), M уточняет ценность внутри сегмента.
#}

WITH
snapshot AS (
    SELECT toDate(max(order_created_at)) AS snapshot_date
    FROM {{ ref('gold__fct__sales_detail') }} FINAL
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
    WHERE order_item_status NOT IN ('Cancelled', 'Returned')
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
-- границы квинтилей; сравнение с порогами детерминировано (ntile разрезал бы одинаковые значения)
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
        , multiIf(recency_days <= t.r_q[1], 5, recency_days <= t.r_q[2], 4, recency_days <= t.r_q[3], 3,
                  recency_days <= t.r_q[4], 2, 1)                       AS r_score
        , toUInt8(least(frequency, 5))                                  AS f_score
        , multiIf(monetary <= t.m_q[1], 1, monetary <= t.m_q[2], 2, monetary <= t.m_q[3], 3,
                  monetary <= t.m_q[4], 4, 5)                           AS m_score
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
    , toUInt8(sc.r_score)                               AS r_score
    , sc.f_score                                        AS f_score
    , toUInt8(sc.m_score)                               AS m_score
    , concat(toString(r_score), toString(f_score), toString(m_score)) AS rfm_cell
    , multiIf(
        r_score = 5 AND f_score >= 4,                   'Champions',
        r_score IN (3, 4) AND f_score >= 4,             'Loyal',
        r_score >= 4 AND f_score IN (2, 3),             'Potential loyalists',
        r_score = 5 AND f_score = 1,                    'New customers',
        r_score = 4 AND f_score = 1,                    'Promising',
        r_score = 3 AND f_score = 3,                    'Need attention',
        r_score = 3 AND f_score <= 2,                   'About to sleep',
        r_score <= 2 AND f_score = 5,                   'Cannot lose them',
        r_score <= 2 AND f_score IN (3, 4),             'At risk',
        r_score = 2 AND f_score <= 2,                   'Hibernating',
                                                        'Lost'
    )                                                   AS segment
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM scored AS sc
CROSS JOIN snapshot AS s
