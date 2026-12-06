{{ config(
    schema='cube'
    , alias='dim_products'
    , tags=['cube', 'dim', 'products']
    , materialized='view'
) }}

{#
    Измерение «Товар» для Cube.
    View поверх серебра: данные не копируются, всегда актуальны.
#}

SELECT
    id                          AS product_id
    , name                      AS product_name
    , brand
    , category
    , {{ department_label('department') }} AS department
    , sku
    , cost
    , retail_price
    , distribution_center_name
FROM {{ ref('silver__ecommerce__products') }} FINAL
