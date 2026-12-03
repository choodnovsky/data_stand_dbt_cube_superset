{% macro create_audit_log() %}
    {% if execute %}
        {% do run_query("CREATE DATABASE IF NOT EXISTS audit") %}
        {% do run_query("
            CREATE TABLE IF NOT EXISTS audit.load_log
            (
                  event_time DateTime
                , model_name String
                , status     String
            )
            ENGINE = MergeTree
            ORDER BY (model_name, event_time)
        ") %}
    {% endif %}
{% endmacro %}