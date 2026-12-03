{% test is_valid_sku_length(model, column_name) %}
    {#
        Custom generic тест на проверку длины SKU в 32 символа.
    #}
    SELECT
        *
    FROM {{ model }}
    WHERE char_length({{ column_name }}) <> 32

{% endtest %}