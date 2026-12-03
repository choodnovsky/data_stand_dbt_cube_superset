{{ config(
    schema='silver'
    , alias='ecommerce__order_items'
    , tags=['silver', 'ecommerce', 'order_items']
    , materialized='materialized_view'
    , engine='ReplacingMergeTree(_version)'
    , order_by='id'
    , partition_by='toYYYYMM(created_at)'
    , ttl='created_at + INTERVAL 10 YEAR'
) }}

WITH
    toDateTime(now()) AS load_dttm
    , 'ecommerce' AS _source
SELECT
    id
    , order_id
    , user_id
    , product_id
    , status
    , created_at
    , shipped_at
    , delivered_at
    , returned_at
    , sale_price
    , ifNull(dateDiff('day', shipped_at, delivered_at), 0) AS delivery_days
    , if(returned_at is null, 0, 1) AS is_returned
    {# Технические столбцы #}
    , _version
    , load_dttm AS _loaded_at
    , _source
FROM {{ ref('bronze__ecommerce__order_items') }}
WHERE True
AND created_at <= now()
AND sale_price > 0