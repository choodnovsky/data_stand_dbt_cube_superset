{{ config(
    schema='gold'
    , alias='mart__second_purchase'
    , tags=['gold', 'mart', 'second_purchase']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='user_id'
) }}

{#
    Время до второй покупки. 1 строка = 1 покупатель (хотя бы одна покупка за всю историю).
    Снимок на дату последнего заказа. Покупка = заказ, в котором хотя бы одна позиция
    не в статусе Cancelled / Returned (как в RFM).

    days_to_second   — дней от первой покупки до второй (по датам: день первой покупки = 0, как у когорт);
                       NULL — второй покупки ещё не было. Две покупки в один день — 0.
    days_since_first — дней от первой покупки до снимка: сколько у покупателя было времени вернуться.
                       Доля «вернулись за N дней» честна только среди тех, у кого days_since_first ≥ N.
    second_interval  — интервал days_to_second для гистограммы; номер в начале подписи — порядок
                       (BI сортирует подписи по алфавиту).
#}

WITH
snapshot AS (
    -- без FINAL: у всех версий позиции одна дата заказа
    SELECT toDate(max(order_created_at)) AS snapshot_date
    FROM {{ ref('gold__fct__sales_detail') }}
)
,
purchases AS (
    -- заказ с выкупленной позицией; время заказа одно на все позиции
    SELECT user_id, order_id, min(order_created_at) AS order_at
    FROM {{ ref('gold__fct__sales_detail') }} FINAL
    WHERE {{ is_sold() }}
    GROUP BY user_id, order_id
)
,
buyers AS (
    SELECT
        user_id
        , arraySort(groupArray(order_at))               AS orders_at
        , orders_at[1]                                  AS first_order_at
        , if(length(orders_at) >= 2, orders_at[2], NULL) AS second_order_at
    FROM purchases
    GROUP BY user_id
)
,
measured AS (
    SELECT
        b.user_id                                       AS user_id
        , b.first_order_at                              AS first_order_at
        , b.second_order_at                             AS second_order_at
        , dateDiff('day', toDate(b.first_order_at), toDate(b.second_order_at)) AS days_to_second
        , dateDiff('day', toDate(b.first_order_at), s.snapshot_date)           AS days_since_first
        , s.snapshot_date                               AS snapshot_date
    FROM buyers AS b
    CROSS JOIN snapshot AS s
)

SELECT
    snapshot_date
    , user_id
    , first_order_at
    , second_order_at
    , days_to_second
    , days_since_first
    , toUInt8(second_order_at IS NOT NULL)              AS has_second
    , multiIf(days_to_second IS NULL, '9. No second purchase',
              days_to_second <= 7,   '1. 0–7 days',
              days_to_second <= 30,  '2. 8–30 days',
              days_to_second <= 60,  '3. 31–60 days',
              days_to_second <= 90,  '4. 61–90 days',
              days_to_second <= 180, '5. 91–180 days',
              days_to_second <= 365, '6. 181–365 days',
              days_to_second <= 730, '7. 1–2 years',
                                     '8. 2+ years')     AS second_interval
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM measured
