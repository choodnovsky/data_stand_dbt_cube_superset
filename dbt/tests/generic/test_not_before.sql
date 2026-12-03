{% test not_before(model, column_name, other_column) %}
    {#
        Custom generic тест на хронологию событий.
        Проверяет, что событие column_name произошло НЕ РАНЬШЕ события other_column
        (например, отгрузка не раньше создания, доставка не раньше отгрузки).
        Возвращает строки, где column_name < other_column.
        Строки, где хотя бы одна из дат NULL (событие ещё не наступило), не проверяются.
    #}
    SELECT
        *
    FROM {{ model }}
    WHERE {{ column_name }} IS NOT NULL
      AND {{ other_column }} IS NOT NULL
      AND {{ column_name }} < {{ other_column }}

{% endtest %}
