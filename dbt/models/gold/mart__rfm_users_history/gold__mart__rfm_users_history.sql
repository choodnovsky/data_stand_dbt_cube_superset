{{ config(
    schema='gold'
    , alias='mart__rfm_users_history'
    , tags=['gold', 'mart', 'rfm', 'history']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='(snapshot_date, user_id)'
) }}

{#
    История RFM-сегментов: помесячные снимки за последние var('history_months') = 24 месяца.
    1 строка = 1 покупатель × 1 снимок. Снимок — на первое число месяца: в него входят покупки до этой даты,
    recency считается до неё же. Правила R / F / M и карта сегментов — те же, что в gold__mart__rfm_users;
    квинтили R и M считаются внутри каждого снимка.

    Как и история ABC-XYZ, снимки пересчитываются задним числом из текущих данных (статусы актуальные).

    Переход: сегмент покупателя в предыдущем снимке (месяцем раньше); 'New' — месяц назад он ещё не покупал.
    Покупатель, однажды попавший в снимок, есть во всех следующих: уход — это сползание в Hibernating / Lost.
#}

WITH
snapshots AS (
    {{ monthly_snapshots() }}
)
,
-- покупатель × месяц: заказ целиком лежит в одном месяце, поэтому число заказов по месяцам складывается
user_month AS (
    SELECT
        user_id
        , toStartOfMonth(order_created_at)              AS order_month
        , min(order_created_at)                         AS first_order_at
        , max(order_created_at)                         AS last_order_at
        , uniqExact(order_id)                           AS orders
        , sum(sale_price)                               AS revenue
    FROM {{ ref('gold__fct__sales_detail') }} FINAL
    WHERE {{ is_sold() }}
    GROUP BY user_id, order_month
)
,
measured AS (
    SELECT
        s.snapshot_date                                 AS snapshot_date
        , u.user_id                                     AS user_id
        , min(u.first_order_at)                         AS first_order_at
        , max(u.last_order_at)                          AS last_order_at
        , sum(u.orders)                                 AS frequency
        , sum(u.revenue)                                AS monetary
        , dateDiff('day', toDate(last_order_at), snapshot_date) AS recency_days
    FROM user_month AS u
    CROSS JOIN snapshots AS s
    WHERE u.order_month < s.snapshot_date
    GROUP BY s.snapshot_date, u.user_id
)
,
-- границы квинтилей — свои у каждого снимка
thresholds AS (
    SELECT
        snapshot_date
        , quantilesExact(0.2, 0.4, 0.6, 0.8)(recency_days) AS r_q
        , quantilesExact(0.2, 0.4, 0.6, 0.8)(monetary)   AS m_q
    FROM measured
    GROUP BY snapshot_date
)
,
scored AS (
    SELECT
        m.*
        , {{ quintile_score('m.recency_days', 't.r_q', higher_is_better=false) }} AS r_score
        , toUInt8(least(m.frequency, 5))                AS f_score
        , {{ quintile_score('m.monetary', 't.m_q') }}   AS m_score
    FROM measured AS m
    INNER JOIN thresholds AS t ON t.snapshot_date = m.snapshot_date
)
,
segmented AS (
    SELECT
        *
        , {{ rfm_segment('r_score', 'f_score') }}         AS segment
    FROM scored
)
,
with_prev AS (
    SELECT
        *
        , lagInFrame(snapshot_date) OVER w              AS lag_snapshot
        , lagInFrame(segment) OVER w                    AS lag_segment
    FROM segmented
    WINDOW w AS (PARTITION BY user_id ORDER BY snapshot_date ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
)

SELECT
    snapshot_date
    , user_id
    , first_order_at
    , last_order_at
    , recency_days
    , frequency
    , monetary
    -- доли внутри снимка: сумма по группе = доля группы в снимке, мера в Cube остаётся аддитивной
    , monetary / sum(monetary) OVER (PARTITION BY snapshot_date) AS revenue_share
    , 1 / count() OVER (PARTITION BY snapshot_date)     AS buyers_share
    , r_score
    , f_score
    , m_score
    , concat(toString(r_score), toString(f_score), toString(m_score)) AS rfm_cell
    , segment
    , if(lag_snapshot = snapshot_date - INTERVAL 1 MONTH, lag_segment, 'New') AS prev_segment
    , prev_segment != segment                           AS segment_changed
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM with_prev
WHERE snapshot_date > (SELECT min(snapshot_date) FROM snapshots)
