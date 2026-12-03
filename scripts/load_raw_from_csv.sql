-- Заливка исходника data/*.csv в raw.
-- data/ смонтирована в ClickHouse как user_files, поэтому путь в file() указывается от неё.
-- Перед заливкой raw должна быть пустой (TRUNCATE): анти-джойна здесь нет, повторный запуск задвоит строки.
-- После заливки: docker compose run --rm dbt build
--   bronze/silver — MV: при создании dbt сам наполнит их тем, что уже лежит в raw;
--   если MV уже существуют, строки уйдут в bronze/silver прямо в момент INSERT.

-- 0. Проверка: raw пустая
SELECT 'distribution_centers' AS t, count() FROM raw.ecommerce__distribution_centers
UNION ALL SELECT 'products',    count() FROM raw.ecommerce__products
UNION ALL SELECT 'users',       count() FROM raw.ecommerce__users
UNION ALL SELECT 'orders',      count() FROM raw.ecommerce__orders
UNION ALL SELECT 'order_items', count() FROM raw.ecommerce__order_items;

-- 1. Распределительные центры (раньше товаров: на них ссылается products)
INSERT INTO raw.ecommerce__distribution_centers (id, name)
SELECT id, name
FROM file('distribution_centers.csv', 'CSVWithNames', 'id UInt8, name String');

-- 2. Товары
INSERT INTO raw.ecommerce__products
    (id, cost, category, name, brand, retail_price, department, sku, distribution_center_id)
SELECT id, cost, category, name, brand, retail_price, department, sku, distribution_center_id
FROM file('products.csv', 'CSVWithNames',
    'id UInt32, cost Float32, category String, name String, brand String, retail_price Float32,
     department String, sku String, distribution_center_id UInt8');

-- 3. Пользователи (раньше заказов)
INSERT INTO raw.ecommerce__users
    (id, first_name, last_name, email, age, gender, state, street_address,
     postal_code, city, country, traffic_source, created_at)
SELECT
      id, first_name, last_name, email, age, gender, state, street_address
    , postal_code, city, country, traffic_source
    , parseDateTimeBestEffort(created_at, 'UTC')
FROM file('users.csv', 'CSVWithNames',
    'id UInt32, first_name String, last_name String, email String, age UInt8, gender String,
     state String, street_address String, postal_code String, city String, country String,
     traffic_source String, created_at String');

-- 4. Заказы
INSERT INTO raw.ecommerce__orders
    (order_id, user_id, status, created_at, returned_at, shipped_at, delivered_at, num_of_item)
SELECT
      order_id, user_id, status
    , parseDateTimeBestEffort(created_at, 'UTC')
    , parseDateTimeBestEffortOrNull(returned_at,  'UTC')
    , parseDateTimeBestEffortOrNull(shipped_at,   'UTC')
    , parseDateTimeBestEffortOrNull(delivered_at, 'UTC')
    , num_of_item
FROM file('orders.csv', 'CSVWithNames',
    'order_id UInt32, user_id UInt32, status String, created_at String,
     returned_at Nullable(String), shipped_at Nullable(String), delivered_at Nullable(String),
     num_of_item UInt8');

-- 5. Позиции заказов
INSERT INTO raw.ecommerce__order_items
    (id, order_id, user_id, product_id, status, created_at, shipped_at, delivered_at, returned_at, sale_price)
SELECT
      id, order_id, user_id, product_id, status
    , parseDateTimeBestEffort(created_at, 'UTC')
    , parseDateTimeBestEffortOrNull(shipped_at,   'UTC')
    , parseDateTimeBestEffortOrNull(delivered_at, 'UTC')
    , parseDateTimeBestEffortOrNull(returned_at,  'UTC')
    , sale_price
FROM file('order_items.csv', 'CSVWithNames',
    'id UInt64, order_id UInt64, user_id UInt64, product_id UInt64, status String,
     created_at String, shipped_at Nullable(String), delivered_at Nullable(String),
     returned_at Nullable(String), sale_price Float32');

-- 6. Проверка после заливки
-- ожидаем: distribution_centers 10, products 29 120, users 100 000, orders 125 226, order_items 181 759;
-- даты — 2019-01-06 … 2024-01-17
SELECT 'distribution_centers' AS t, count() AS rows, NULL AS min_dt, NULL AS max_dt FROM raw.ecommerce__distribution_centers
UNION ALL SELECT 'products',    count(), NULL, NULL FROM raw.ecommerce__products
UNION ALL SELECT 'users',       count(), min(created_at), max(created_at) FROM raw.ecommerce__users
UNION ALL SELECT 'orders',      count(), min(created_at), max(created_at) FROM raw.ecommerce__orders
UNION ALL SELECT 'order_items', count(), min(created_at), max(created_at) FROM raw.ecommerce__order_items;
