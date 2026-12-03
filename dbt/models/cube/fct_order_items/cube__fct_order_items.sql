{{ config(
    schema='cube'
    , alias='fct_order_items'
    , tags=['cube', 'fact', 'order_items']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='(toDate(order_created_at), order_item_id)'
    , partition_by='toYYYYMM(order_created_at)'
) }}

{#
    Узкий факт позиций заказа для семантического слоя Cube.
    1 строка = 1 позиция заказа. Только ключи, даты и числовые меры —
    атрибуты пользователя и товара Cube подтягивает джойнами к dim_*.
#}

SELECT
    -- Ключи
    oi.id                       AS order_item_id
    , oi.order_id               AS order_id
    , oi.user_id                AS user_id
    , oi.product_id             AS product_id

    -- Даты: дата события = дата оформления заказа (created_at позиции в датасете «плавает»)
    , o.created_at              AS order_created_at
    , oi.shipped_at             AS shipped_at
    , oi.delivered_at           AS delivered_at
    , oi.returned_at            AS returned_at

    -- Атрибуты позиции
    , oi.status                 AS status
    , oi.is_returned            AS is_returned

    -- Меры
    , oi.sale_price             AS sale_price
    , p.cost                    AS cost
    , oi.sale_price - p.cost    AS margin
    , if(oi.delivered_at IS NULL, NULL, dateDiff('day', oi.shipped_at, oi.delivered_at)) AS delivery_days

    {# Технические столбцы #}
    , toDateTime(now())         AS _loaded_at
FROM {{ ref('silver__ecommerce__order_items') }} AS oi FINAL
INNER JOIN {{ ref('silver__ecommerce__orders') }} AS o FINAL
    ON oi.order_id = o.order_id
LEFT JOIN {{ ref('silver__ecommerce__products') }} AS p FINAL
    ON oi.product_id = p.id
