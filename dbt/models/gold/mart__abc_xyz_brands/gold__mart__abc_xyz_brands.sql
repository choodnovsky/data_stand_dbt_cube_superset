{{ config(
    schema='gold'
    , alias='mart__abc_xyz_brands'
    , tags=['gold', 'mart', 'abc_xyz']
    , materialized='table'
    , engine='MergeTree()'
    , order_by='brand'
) }}

{#
    ABC-XYZ анализ брендов. 1 строка = 1 бренд, у которого были продажи в окне.
    Снимок на дату последнего заказа; окно — 12 полных календарных месяцев перед месяцем снимка.
    Продажа = позиция не в статусе Cancelled / Returned (как net_revenue в Cube).

    ABC — вклад в выручку: бренды по убыванию net-выручки, накопленная доля ≤ 80% → A, ≤ 95% → B, остальные → C.
    XYZ — стабильность спроса: коэффициент вариации (CV) помесячных продаж в штуках,
          месяцы без продаж = 0. CV ≤ 25% → X, ≤ 50% → Y, больше → Z.
          Пороги ритейловые для штучного спроса: классические 10% / 25% рассчитаны на
          товары повседневного спроса, на брендах одежды X по ним пуст.

    Окно текущего снимка совпадает с окном последнего снимка истории (первое число того же месяца),
    поэтому витрина — срез gold__mart__abc_xyz_brands_history: расчёт один, цифры сходятся по построению.
#}

SELECT
    (SELECT toDate(max(order_created_at)) FROM {{ ref('gold__fct__sales_detail') }}) AS snapshot_date
    , window_start
    , window_end
    , brand
    , main_department
    , main_category
    , products_sold
    , net_revenue
    , units
    , months_with_sales
    , avg_monthly_units
    , std_monthly_units
    , demand_cv
    , revenue_share
    , cum_revenue_share
    , revenue_rank
    , abc_class
    , xyz_class
    , abc_xyz_class
    {# Технические столбцы #}
    , toDateTime(now())                                 AS _loaded_at
FROM {{ ref('gold__mart__abc_xyz_brands_history') }} AS h
-- h. обязателен: без него ClickHouse подставит алиас snapshot_date из SELECT, а не колонку истории
WHERE h.snapshot_date = (SELECT max(snapshot_date) FROM {{ ref('gold__mart__abc_xyz_brands_history') }})
