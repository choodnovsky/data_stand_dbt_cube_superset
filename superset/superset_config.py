# Дополнения к стандартному конфигу Superset.
# SECRET_KEY берётся из переменной окружения SUPERSET_SECRET_KEY (см. docker-compose.yaml).

FEATURE_FLAGS = {
    # открывает экспериментальные чарты, в т.ч. Big Number with Time Period Comparison (pop_kpi)
    "CHART_PLUGINS_EXPERIMENTAL": True,
}
