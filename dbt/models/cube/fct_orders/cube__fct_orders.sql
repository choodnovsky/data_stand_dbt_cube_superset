{{ config(
    schema='cube'
    , alias='fct_orders'
    , tags=['cube', 'fact', 'orders']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='(toDate(order_created_at), order_id)'
    , partition_by='toYYYYMM(order_created_at)'
) }}

{#
    Факт заказов для семантического слоя Cube.
    1 строка = 1 заказ. Нужен для мер уровня заказа (кол-во заказов, товаров в заказе)
    без countDistinct по позициям.
#}

SELECT
    -- Ключи
    order_id
    , user_id

    -- Даты
    , created_at                AS order_created_at
    , shipped_at
    , delivered_at
    , returned_at

    -- Атрибуты
    , status
    , is_returned

    -- Меры
    , num_of_item
    , if(delivered_at IS NULL, NULL, dateDiff('day', shipped_at, delivered_at)) AS delivery_days

    {# Технические столбцы #}
    , toDateTime(now())         AS _loaded_at
FROM {{ ref('silver__ecommerce__orders') }} FINAL
