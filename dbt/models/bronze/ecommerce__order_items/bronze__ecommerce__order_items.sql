{{ config(
	schema='bronze'
	, alias='ecommerce__order_items'
	, tags=['bronze', 'ecommerce', 'order_items']
	, materialized='materialized_view'
	, engine='MergeTree()'
	, order_by='(id)'
	, partition_by='toYYYYMM(created_at)'
    , ttl='created_at + INTERVAL 10 YEAR'
) }}

WITH
	toDateTime(now()) AS load_dttm
SELECT
    id
	, order_id
	, user_id
	, product_id
	, CAST(status AS LowCardinality(String)) AS status
	, toDateTime(created_at) AS created_at
	, toDateTime(shipped_at) AS shipped_at
	, toDateTime(delivered_at) AS delivered_at
	, toDateTime(returned_at) AS returned_at
	, sale_price
	{# Технические столбцы #}
	, r._loaded_at AS _version      -- версия CDC: момент выгрузки строки в raw
	, load_dttm AS _loaded_at
FROM {{ source('ecommerce_raw', 'ecommerce__order_items') }} AS r