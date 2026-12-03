{{ config(
    schema='silver'
    , alias='ecommerce__orders'
    , tags=['silver', 'ecommerce', 'orders']
    , materialized='materialized_view'
    , engine='ReplacingMergeTree(_version)'
    , order_by='order_id'
    , partition_by='toYYYYMM(created_at)'
    , ttl='created_at + INTERVAL 10 YEAR'
) }}

WITH
    toDateTime(now()) AS load_dttm
    , 'ecommerce' AS _source
SELECT
    order_id
    , user_id
    , status
    , created_at
    , returned_at
    , shipped_at
    , delivered_at
    , num_of_item
    , ifNull(dateDiff('day', shipped_at, delivered_at), 0) AS delivery_days
    , if(returned_at is null, 0, 1) AS is_returned
    {# Технические столбцы #}
    , _version
    , load_dttm AS _loaded_at
    , _source
FROM {{ ref('bronze__ecommerce__orders') }}
WHERE created_at <= now()