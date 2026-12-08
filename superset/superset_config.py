# Дополнения к стандартному конфигу Superset.
# SECRET_KEY берётся из переменной окружения SUPERSET_SECRET_KEY (см. docker-compose.yaml).
from superset.config import THEME_DEFAULT as _BASE_THEME

FEATURE_FLAGS = {
    # открывает экспериментальные чарты, в т.ч. Big Number with Time Period Comparison (pop_kpi)
    "CHART_PLUGINS_EXPERIMENTAL": True,
    # чарты-плагины, подгружаемые без пересборки фронта: BCG matrix (plugins/bcg-matrix)
    "DYNAMIC_PLUGINS": True,
}

# --- Список динамических плагинов для фронта ---------------------------------
# Фронт Superset 6.1 читает его с /dynamic-plugins/api/read, а бэкенд этот адрес не отдаёт: /dynamic-plugins —
# ModelView Flask-AppBuilder, у которого в FAB 4 нет /api/read. Без ответа фронт не дорисовывает страницы.
# Эндпоинт отдаётся штатным механизмом BLUEPRINTS; плагины — строки таблицы dynamic_plugin.
from flask import Blueprint, jsonify

dynamic_plugins_api = Blueprint("dynamic_plugins_api", __name__)


@dynamic_plugins_api.route("/dynamic-plugins/api/read")
def read_dynamic_plugins():
    from superset import db
    from superset.models.dynamic_plugins import DynamicPlugin

    plugins = db.session.query(DynamicPlugin).order_by(DynamicPlugin.id).all()
    return jsonify(result=[{"id": p.id, "name": p.name, "key": p.key, "bundle_url": p.bundle_url} for p in plugins])


BLUEPRINTS = [dynamic_plugins_api]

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
