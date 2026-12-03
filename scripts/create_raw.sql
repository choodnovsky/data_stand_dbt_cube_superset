-- DDL сырого слоя. Запускается один раз на чистом ClickHouse, до fresh_data.py --reset --apply.
-- _loaded_at DEFAULT now() — версия строки для CDC (bronze: _version, silver: ReplacingMergeTree(_version)).

CREATE DATABASE IF NOT EXISTS raw;

CREATE TABLE IF NOT EXISTS raw.ecommerce__distribution_centers
(
    `id` UInt8 COMMENT 'Уникальный идентификатор распределительного центра (склада). Первичный ключ',
    `name` String COMMENT 'Название распределительного центра и его географическое положение (Город, Штат)',
    `_loaded_at` DateTime DEFAULT now() COMMENT 'Техническое поле: дата и время загрузки записи в хранилище'
)
ENGINE = MergeTree
ORDER BY id
COMMENT 'Сырой слой. Распределительные центры и склады, с которых осуществляется отгрузка товаров'
;

CREATE TABLE IF NOT EXISTS raw.ecommerce__products
(
    `id` UInt32 COMMENT 'Уникальный идентификатор товара (первичный ключ)',
    `cost` Float32 COMMENT 'Себестоимость производства или закупки товара',
    `category` String COMMENT 'Категория товара',
    `name` String COMMENT 'Наименование товара',
    `brand` String COMMENT 'Бренд/производитель товара',
    `retail_price` Float32 COMMENT 'Рекомендуемая розничная цена товара в магазине',
    `department` String COMMENT 'Целевой отдел (для кого предназначен товар)',
    `sku` String COMMENT 'Складской идентификатор товара (хеш-строка)',
    `distribution_center_id` UInt8 COMMENT 'Идентификатор распределительного центра/склада',
    `_loaded_at` DateTime DEFAULT now() COMMENT 'Техническое поле: дата и время загрузки записи в хранилище'
)
ENGINE = MergeTree
ORDER BY id
COMMENT 'Сырой слой. Каталог товаров'
;

CREATE TABLE IF NOT EXISTS raw.ecommerce__users
(
    `id` UInt32 COMMENT 'Уникальный идентификатор пользователя',
    `first_name` String COMMENT 'Имя пользователя',
    `last_name` String COMMENT 'Фамилия пользователя',
    `email` String COMMENT 'Адрес электронной почты',
    `age` UInt8 COMMENT 'Возраст пользователя в годах',
    `gender` String COMMENT 'Пол пользователя (M/F)',
    `state` String COMMENT 'Регион / Штат проживания',
    `street_address` String COMMENT 'Улица и номер дома проживания',
    `postal_code` String COMMENT 'Почтовый индекс',
    `city` String COMMENT 'Город проживания',
    `country` String COMMENT 'Страна проживания',
    `traffic_source` String COMMENT 'Источник привлечения пользователя на сайт',
    `created_at` DateTime COMMENT 'Дата и время регистрации пользователя (UTC)',
    `_loaded_at` DateTime DEFAULT now() COMMENT 'Техническое поле: дата и время загрузки записи в хранилище'
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(created_at)
ORDER BY id
COMMENT 'Сырой слой. Пользователи ecommerce'
;

CREATE TABLE IF NOT EXISTS raw.ecommerce__orders
(
    `order_id` UInt32 COMMENT 'Уникальный идентификатор заказа',
    `user_id` UInt32 COMMENT 'Идентификатор пользователя',
    `status` String COMMENT 'Статус заказа',
    `created_at` DateTime('UTC') COMMENT 'Дата и время оформления заказа (UTC)',
    `returned_at` Nullable(DateTime('UTC')) COMMENT 'Дата и время возврата заказа',
    `shipped_at` Nullable(DateTime('UTC')) COMMENT 'Дата и время отгрузки заказа',
    `delivered_at` Nullable(DateTime('UTC')) COMMENT 'Дата и время доставки заказа',
    `num_of_item` UInt8 COMMENT 'Количество товаров в заказе',
    `_loaded_at` DateTime DEFAULT now() COMMENT 'Техническое поле: дата и время загрузки записи в хранилище'
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(created_at)
ORDER BY order_id
COMMENT 'Сырой слой. Заказы ecommerce'
;

CREATE TABLE IF NOT EXISTS raw.ecommerce__order_items
(
    `id` UInt64 COMMENT 'Уникальный идентификатор элемента заказа (PK)',
    `order_id` UInt64 COMMENT 'Идентификатор заказа',
    `user_id` UInt64 COMMENT 'Идентификатор пользователя',
    `product_id` UInt64 COMMENT 'Идентификатор товара',
    `status` String COMMENT 'Complete / Cancelled / Shipped / Processing / Returned',
    `created_at` DateTime('UTC') COMMENT 'Создание записи / добавление в корзину',
    `shipped_at` Nullable(DateTime('UTC')) COMMENT 'Отправка со склада',
    `delivered_at` Nullable(DateTime('UTC')) COMMENT 'Доставка',
    `returned_at` Nullable(DateTime('UTC')) COMMENT 'Возврат',
    `sale_price` Float32 COMMENT 'Цена продажи с учётом скидок',
    `_loaded_at` DateTime DEFAULT now() COMMENT 'Техническое поле: дата и время загрузки записи в хранилище'
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(created_at)
ORDER BY (order_id, id)
COMMENT 'Товары, входящие в состав заказов'
;

