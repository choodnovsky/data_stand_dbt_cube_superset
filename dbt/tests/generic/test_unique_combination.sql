{% test unique_combination(model, columns) %}
    {#
        Custom generic тест уровня модели: уникальность составного ключа.
        Возвращает комбинации значений columns, встречающиеся больше одного раза.
    #}
    SELECT
        {{ columns | join(', ') }}
        , count() AS n
    FROM {{ model }}
    GROUP BY {{ columns | join(', ') }}
    HAVING n > 1

{% endtest %}
