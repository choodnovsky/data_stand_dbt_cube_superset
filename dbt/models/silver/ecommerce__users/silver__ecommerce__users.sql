{{ config(
	schema='silver'
	, alias='ecommerce__users'
	, tags=['silver', 'ecommerce', 'users']
	, materialized='materialized_view'
	, engine='ReplacingMergeTree(_loaded_at)'
	, order_by='id'
	, partition_by='toYYYYMM(_loaded_at)'
) }}

-- dictGet() ниже — строка, dbt не видит в ней зависимость; без подсказки MV строится раньше словаря
-- depends_on: {{ ref('silver__ecommerce__dict_country_city') }}

WITH
	toDateTime(now()) AS load_dttm
    , 'ecommerce' AS _source
SELECT
    id
    , concat(first_name, ' ', last_name) AS full_name
    , email
    , age
    , if(gender = 'M', 1, 0) AS gender
    , state
    , street_address
    , postal_code
    , if(city = 'null', dictGet('silver.ecommerce__dict_country_city', 'city', country), city) AS city
    , country
    , traffic_source
    , created_at
    {# Технические столбцы #}
	, load_dttm AS _loaded_at
    , _source
FROM {{ ref('bronze__ecommerce__users') }}
WHERE age BETWEEN 12 AND 100