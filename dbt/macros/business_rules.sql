{#
    Бизнес-правила витрин в одном месте: текущие снимки и их история считаются по одним формулам.
#}

{# Позиция осталась у покупателя: не отменена и не возвращена — как net_revenue в Cube #}
{% macro is_sold(status='order_item_status') -%}
    {{ status }} NOT IN ('Cancelled', 'Returned')
{%- endmacro %}


{# Отдел товара: в silver закодирован 1 / 0 #}
{% macro department_label(department) -%}
    multiIf({{ department }} = 1, 'Men', {{ department }} = 0, 'Women', 'Unknown')
{%- endmacro %}


{# ABC: бренды по убыванию выручки, накопленная доля ≤ 80% → A, ≤ 95% → B, остальные → C #}
{% macro abc_class(cum_revenue_share) -%}
    multiIf({{ cum_revenue_share }} <= 0.80, 'A', {{ cum_revenue_share }} <= 0.95, 'B', 'C')
{%- endmacro %}


{# XYZ: коэффициент вариации помесячного спроса ≤ 25% → X, ≤ 50% → Y, больше → Z #}
{% macro xyz_class(demand_cv) -%}
    multiIf({{ demand_cv }} <= 0.25, 'X', {{ demand_cv }} <= 0.50, 'Y', 'Z')
{%- endmacro %}


{#
    Балл 1…5 по границам квинтилей q (массив из quantilesExact(0.2, 0.4, 0.6, 0.8)).
    Сравнение с порогами детерминировано: одинаковые значения всегда получают один балл (ntile разрезал бы их).
    higher_is_better=false — меньше значит лучше (recency: недавние → 5).
#}
{% macro quintile_score(value, q, higher_is_better=true) -%}
    {%- set scores = [1, 2, 3, 4, 5] if higher_is_better else [5, 4, 3, 2, 1] -%}
    toUInt8(multiIf(
        {%- for i in range(4) %}{{ value }} <= {{ q }}[{{ i + 1 }}], {{ scores[i] }}, {% endfor -%}
        {{ scores[4] }}))
{%- endmacro %}


{# RFM-сегмент по паре R × F — классическая карта сегментов #}
{% macro rfm_segment(r_score, f_score) -%}
    multiIf(
        {{ r_score }} = 5 AND {{ f_score }} >= 4,           'Champions',
        {{ r_score }} IN (3, 4) AND {{ f_score }} >= 4,     'Loyal',
        {{ r_score }} >= 4 AND {{ f_score }} IN (2, 3),     'Potential loyalists',
        {{ r_score }} = 5 AND {{ f_score }} = 1,            'New customers',
        {{ r_score }} = 4 AND {{ f_score }} = 1,            'Promising',
        {{ r_score }} = 3 AND {{ f_score }} = 3,            'Need attention',
        {{ r_score }} = 3 AND {{ f_score }} <= 2,           'About to sleep',
        {{ r_score }} <= 2 AND {{ f_score }} = 5,           'Cannot lose them',
        {{ r_score }} <= 2 AND {{ f_score }} IN (3, 4),     'At risk',
        {{ r_score }} = 2 AND {{ f_score }} <= 2,           'Hibernating',
                                                            'Lost'
    )
{%- endmacro %}


{#
    Даты помесячных снимков истории: первое число месяца последнего заказа и var('history_months') месяцев до него,
    плюс ещё один — самый ранний снимок служит только «прошлым» для перехода и в витрину не попадает.
#}
{% macro monthly_snapshots() -%}
    SELECT addMonths(m.last_month, -toInt32(n.number)) AS snapshot_date
    FROM numbers({{ var('history_months') + 1 }}) AS n
    CROSS JOIN (
        -- без FINAL: у всех версий позиции одна дата заказа, max от схлопывания версий не зависит
        SELECT toStartOfMonth(max(order_created_at)) AS last_month
        FROM {{ ref('gold__fct__sales_detail') }}
    ) AS m
{%- endmacro %}


{#
    Квадрант матрицы BCG. Доля «высокая» — не меньше половины выручки лидера отдела,
    рост «высокий» — не ниже роста магазина в целом.
#}
{% macro bcg_quadrant(relative_share, revenue_growth, store_growth) -%}
    multiIf(
        {{ relative_share }} >= 0.5 AND {{ revenue_growth }} >= {{ store_growth }},  'Star',
        {{ relative_share }} >= 0.5,                                                  'Cash cow',
        {{ revenue_growth }} >= {{ store_growth }},                                   'Question mark',
                                                                                      'Dog'
    )
{%- endmacro %}
