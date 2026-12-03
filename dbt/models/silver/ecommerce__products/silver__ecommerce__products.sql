{{ config(
	schema='silver'
	, alias='ecommerce__products'
	, tags=['silver', 'ecommerce', 'products']
	, materialized='materialized_view'
	, engine='ReplacingMergeTree(_loaded_at)'
	, order_by='id'
	, partition_by='toYYYYMM(_loaded_at)'
) }}

-- dictGet() ниже — строка, dbt не видит в ней зависимость; без подсказки MV строится раньше словаря
-- depends_on: {{ ref('silver__ecommerce__dict_distribution_centers') }}

WITH
	toDateTime(now()) AS load_dttm
    , 'ecommerce' AS _source
SELECT
    id
    , cost
    , category
    , name
    , brand
    , retail_price
    , sku
    , (retail_price - cost) as profit
    , dictGet('silver.ecommerce__dict_distribution_centers', 'name', distribution_center_id) as distribution_center_name
    , multiIf(department = 'Men', 1, department = 'Women', 0, null) AS department
    {# Технические столбцы #}
	, load_dttm AS _loaded_at
    , _source
FROM {{ ref('bronze__ecommerce__products') }}
WHERE True
AND cost > 0