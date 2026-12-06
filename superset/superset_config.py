# Дополнения к стандартному конфигу Superset.
# SECRET_KEY берётся из переменной окружения SUPERSET_SECRET_KEY (см. docker-compose.yaml).
from superset.config import THEME_DEFAULT as _BASE_THEME

FEATURE_FLAGS = {
    # открывает экспериментальные чарты, в т.ч. Big Number with Time Period Comparison (pop_kpi)
    "CHART_PLUGINS_EXPERIMENTAL": True,
}

# --- Фирменный стиль ---------------------------------------------------------
# Тема Superset 6.x — токены Ant Design поверх стандартной темы.
# Фон и акцент взяты с логотипа: тёмный графит + золотой градиент.

APP_NAME = "VC Analytics"
LOGO_TOOLTIP = "VC Analytics"

_BG = "#1C1C24"      # фон логотипа
_GOLD = "#D4AD78"    # середина золотого градиента
_FONT = "Montserrat"

THEME_DEFAULT = {
    **_BASE_THEME,
    "token": {
        **_BASE_THEME["token"],
        "brandAppName": APP_NAME,
        "brandLogoAlt": APP_NAME,
        "brandLogoUrl": "/static/assets/images/vc-logo.svg",  # кладётся в образ, см. Dockerfile
        "brandLogoHeight": "32px",
        "brandLogoMargin": "10px 0",
        "colorBgBase": _BG,
        "colorPrimary": _GOLD,
        "colorLink": _GOLD,
        "colorInfo": _GOLD,
        "fontUrls": [
            "https://fonts.googleapis.com/css2?family=Montserrat:wght@300;400;500;600;700&display=swap",
        ],
        "fontFamily": f"{_FONT}, Helvetica, Arial, sans-serif",
        "colorEditorSelection": "#5c4d1a",
    },
    "algorithm": "dark",
}
# одна тема для всех: без переключателя светлая/тёмная
THEME_DARK = None
