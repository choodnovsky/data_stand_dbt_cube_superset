{#
    Значение не пустое. В ClickHouse колонки не Nullable: NULL при вставке превращается в значение
    по умолчанию (0, '', 1970-01-01), поэтому not_null на них не падает никогда — пропуск выглядит как default.
#}
{% test not_default(model, column_name) %}
    SELECT {{ column_name }}
    FROM {{ model }}
    WHERE {{ column_name }} = defaultValueOfArgumentType({{ column_name }})
{% endtest %}
