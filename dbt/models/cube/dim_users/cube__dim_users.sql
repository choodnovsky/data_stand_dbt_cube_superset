{{ config(
    schema='cube'
    , alias='dim_users'
    , tags=['cube', 'dim', 'users']
    , materialized='view'
) }}

{#
    Измерение «Пользователь» для Cube.
    View поверх серебра: данные не копируются, всегда актуальны.
    Коды переведены обратно в читаемые значения — их увидит пользователь в Superset.
#}

SELECT
    id                          AS user_id
    , full_name
    , email
    , age
    , multiIf(age < 18, '12-17', age < 25, '18-24', age < 35, '25-34',
              age < 45, '35-44', age < 55, '45-54', age < 65, '55-64', '65+') AS age_group
    , if(gender = 1, 'M', 'F')  AS gender
    , country
    , state
    , city
    , postal_code
    , traffic_source
    , created_at                AS user_created_at
    -- Дата первой покупки: «день 0» для когорт покупателей (retention по первой покупке).
    -- Покупка = любой заказ, кроме Cancelled (Returned считается: купил, потом вернул).
    -- NULL — ещё ничего не покупал. Логика про одну строку (пользователя) → живёт в dbt.
    , nullIf(fo.first_order_at, toDateTime(0)) AS first_order_at
    -- Дата последней покупки (то же определение покупки). Нужна для чёрна:
    -- «ушёл» = последняя покупка старше 90 дней на дату среза (считает Cube).
    , nullIf(fo.last_order_at, toDateTime(0))  AS last_order_at
FROM {{ ref('silver__ecommerce__users') }} AS u FINAL
LEFT JOIN (
    SELECT user_id, min(created_at) AS first_order_at, max(created_at) AS last_order_at
    FROM {{ ref('silver__ecommerce__orders') }} FINAL
    WHERE status != 'Cancelled'
    GROUP BY user_id
) AS fo ON fo.user_id = u.id
