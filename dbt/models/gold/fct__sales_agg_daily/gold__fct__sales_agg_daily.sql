{{ config(
    schema='gold',
    alias='fct__sales_agg_daily',
    tags=['gold', 'sales', 'aggregate'],
    materialized='incremental',
    incremental_strategy='append',
    engine='ReplacingMergeTree(_loaded_at)',
    order_by='sales_date',
    partition_by='toYYYYMM(sales_date)',
    post_hook="OPTIMIZE TABLE {{ this }} FINAL"
) }}

WITH sales_detail AS (
    SELECT
        toDate(order_created_at) AS sales_date      -- дата продажи = дата оформления заказа
        , order_created_at
        , order_id
        , order_item_id
        , sale_price
        , cost
        , sale_price - cost AS margin                 -- фактическая маржа (со скидками), не каталожная profit
        , delivery_days
        , order_item_delivered_at
        , order_item_status
    FROM {{ ref('gold__fct__sales_detail') }}
    {% if is_incremental() %}
    -- граница окна — начало суток: день агрегируется только целиком, иначе неполная строка граничного дня
    -- (с более свежим _loaded_at) вытеснила бы полную при слиянии ReplacingMergeTree.
    -- Пустая таблица: max() = 1970-01-01, минус 30 дней ушло бы в переполнение — берём всё.
    WHERE toDate(order_created_at) >= (
        SELECT if(count() = 0, toDate(0), toDate(max(last_order_created_at)) - 30)
        FROM {{ this }}
    )
    {% endif %}
)

SELECT
    -- Измерения
    sales_date

    -- Метрики заказов
    , countDistinct(order_id) AS orders_count
    , count() AS order_items_count
    , sum(sale_price) AS revenue
    , sum(cost) AS total_cost
    , sum(margin) AS total_profit
    , avg(sale_price) AS avg_sale_price
    , avg(margin) AS avg_profit
    -- только доставленные; OrNull: день без доставок → NULL (avgIf дал бы NaN, а NaN «заражает» любые агрегаты)
    , avgIfOrNull(delivery_days, order_item_delivered_at IS NOT NULL) AS avg_delivery_days
    , countIf(order_item_status = 'Returned') AS returned_items_count
    , sumIf(sale_price, order_item_status = 'Returned') AS returned_revenue
    {# Технические столбцы #}
    , max(order_created_at) AS last_order_created_at
    , now() AS _loaded_at
FROM sales_detail
GROUP BY
    sales_date
