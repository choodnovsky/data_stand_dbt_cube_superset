#!/usr/bin/env python3
"""Статический снимок дашборда «Sales report» для GitHub Pages.

Выгружает данные из Cube REST API (те же views и меры, что у Superset) в docs/data.js.
Страница docs/index.html рисует их через ECharts — без сервера, без Superset.

    python3 scripts/build_demo.py

Нужны запущенный Cube (localhost:4000) и CUBE_API_SECRET в корневом .env. Только стандартная библиотека.
Запускать через пару минут после dbt build — когда Cube пересоберёт rollup.
Окно снимка — 12 полных месяцев до месяца последнего заказа (то же окно, что у ABC-XYZ);
сравнение KPI — с теми же 12 месяцами годом раньше. Временные ряды — по неделям (Grain = Week, как на дашборде),
только полные недели пн–вс внутри окна.
"""
import base64
import datetime as dt
import hashlib
import hmac
import json
import pathlib
import re
import shutil
import time
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
API = "http://localhost:4000/cubejs-api/v1/load"


def token(secret):
    """JWT для Cube REST API, подписанный CUBE_API_SECRET из корневого .env."""
    def b64(part):
        return base64.urlsafe_b64encode(part).rstrip(b"=")

    now = int(time.time())
    claims = ({"alg": "HS256", "typ": "JWT"}, {"iat": now, "exp": now + 3600})
    head = b".".join(b64(json.dumps(d).encode()) for d in claims)
    sig = b64(hmac.new(secret.encode(), head, hashlib.sha256).digest())
    return (head + b"." + sig).decode()


env = dict(line.split("=", 1) for line in (ROOT / ".env").read_text().splitlines()
           if "=" in line and not line.lstrip().startswith("#"))
AUTH = {"Authorization": token(env["CUBE_API_SECRET"].strip().strip("'\""))}


def num(v):
    """Числа из Cube приходят строками; округляем, чтобы выгрузка была компактной."""
    try:
        f = float(v)
    except (TypeError, ValueError):
        return v
    return int(f) if f.is_integer() else round(f, 4)


def query(q):
    """Запрос к Cube → строки с ключами без префикса view; даты по месяцам — 'YYYY-MM', по неделям — 'YYYY-MM-DD'."""
    url = API + "?query=" + urllib.parse.quote(json.dumps(q))
    while True:
        resp = json.load(urllib.request.urlopen(urllib.request.Request(url, headers=AUTH), timeout=120))
        if resp.get("error") != "Continue wait":        # Cube ещё считает — спрашиваем снова
            break
        time.sleep(2)
    cut = {td["dimension"].split(".")[1]: 7 if td["granularity"] == "month" else 10
           for td in q.get("timeDimensions", []) if td.get("granularity")}
    out = []
    for r in resp["data"]:
        r = {k.split(".")[1]: num(v) for k, v in r.items()}       # sales.order_created_at.week → order_created_at
        out.append({**r, **{k: str(r[k])[:n] for k, n in cut.items()}})
    return out


def sales(measures, dims=(), date_range=None, granularity=None, order=None, limit=None, filters=None):
    q = {"measures": [f"sales.{m}" for m in measures], "dimensions": [f"sales.{d}" for d in dims]}
    td = {"dimension": "sales.order_created_at", "dateRange": date_range}
    if granularity:
        td["granularity"] = granularity
    q["timeDimensions"] = [td]
    if order:
        q["order"] = {f"sales.{k}": v for k, v in order.items()}
    if limit:
        q["limit"] = limit
    if filters:
        q["filters"] = filters
    return query(q)


def main():
    # --- окно снимка: из витрины ABC-XYZ (12 полных месяцев до месяца последнего заказа) ---
    win = query({"dimensions": ["abc_xyz.snapshot_date", "abc_xyz.window_start", "abc_xyz.window_end"],
                 "limit": 1})[0]
    snap, start, end = (str(win[k])[:10] for k in ("snapshot_date", "window_start", "window_end"))
    d0 = dt.date.fromisoformat(start)                             # первое число месяца
    cur = [start, end]
    # те же 12 месяцев годом раньше; конец — день перед окном (а не end - год: 29 февраля в нём нет)
    prev = [d0.replace(year=d0.year - 1).isoformat(), (d0 - dt.timedelta(days=1)).isoformat()]
    # недели: полные пн–вс внутри окна; когорты — за 24 месяца
    monday = lambda d: d + dt.timedelta(days=-d.weekday() % 7)               # первый понедельник с даты d
    sunday = lambda d: d - dt.timedelta(days=(d.weekday() + 1) % 7)          # последнее воскресенье до даты d
    week = [monday(d0).isoformat(), sunday(dt.date.fromisoformat(end)).isoformat()]
    coh = [monday(dt.date.fromisoformat(prev[0])).isoformat(), week[1]]
    print("snapshot", snap, "window", cur, "previous", prev)

    kpi_m = ["revenue", "net_revenue", "net_margin_pct", "orders_count", "avg_check", "return_rate",
             "net_revenue_share", "avg_delivery_days"]
    data = {
        "meta": {"snapshot": snap, "window": cur, "previous": prev, "weeks": week,
                 "generated": dt.datetime.now().strftime("%Y-%m-%d %H:%M")},
        "kpi": {"cur": sales(kpi_m, date_range=cur)[0], "prev": sales(kpi_m, date_range=prev)[0]},
    }

    # порядок строк задан везде явно: без него Cube отдаёт их как придётся, и data.js менялся бы без изменения данных
    # --- Overview ---
    data["traffic"] = sales(["net_revenue"], ["traffic_source"], week, "week",
                            order={"order_created_at": "asc", "traffic_source": "asc"})
    data["buyers"] = sales(["buyers"], ["gender", "age_group"], cur, order={"gender": "asc", "age_group": "asc"})

    # --- Sales ---
    data["weekly"] = sales(["revenue", "net_revenue", "avg_delivery_days", "return_rate", "count"],
                           date_range=week, granularity="week")
    # аддитивные меры по отдел × категория: доли и средние считаются в браузере из сумм
    data["categories"] = sales(["count", "returned_count", "revenue", "net_revenue", "net_margin"],
                               ["department", "category"], cur, order={"department": "asc", "category": "asc"})
    data["category_week"] = sales(["net_revenue"], ["category"], week, "week",
                                  order={"order_created_at": "asc", "category": "asc"})
    data["brands"] = sales(["orders_count", "revenue", "cancelled_revenue", "returned_revenue", "net_revenue",
                            "net_cost", "net_margin", "net_margin_pct"], ["brand"], cur,
                           order={"net_revenue": "desc"}, limit=20)
    data["countries"] = sales(["net_revenue"], ["country"], cur, order={"net_revenue": "desc"}, limit=10)
    data["status"] = sales(["count"], ["item_status"], cur, order={"item_status": "asc"})

    # --- Logistics ---
    data["status_week"] = sales(["count"], ["item_status"], week, "week",
                                order={"order_created_at": "asc", "item_status": "asc"})
    data["dc"] = sales(["count", "avg_delivery_days", "returned_count", "return_rate", "net_revenue"],
                       ["distribution_center_name"], cur, order={"count": "desc"})

    # --- Cohorts: недельные когорты за 24 месяца ---
    hz = [7, 30, 90, 180, 365]
    data["cohorts"] = query({"measures": ["cohorts.cohort_size", "cohorts.churn_rate"]
                             + [f"cohorts.arpu_d{h}" for h in hz] + [f"cohorts.retention_window_d{h}" for h in hz],
                             "timeDimensions": [{"dimension": "cohorts.cohort_date", "granularity": "week",
                                                 "dateRange": coh}],
                             "order": {"cohorts.cohort_date": "asc"}})
    data["horizons"] = hz
    data["new_buyers"] = query({"measures": ["cohorts.cohort_size"], "dimensions": ["cohorts.traffic_source"],
                                "timeDimensions": [{"dimension": "cohorts.cohort_date", "granularity": "week",
                                                    "dateRange": week}],
                                "order": {"cohorts.cohort_date": "asc", "cohorts.traffic_source": "asc"}})

    # --- Logistics: вторая покупка (снимок, вся история) ---
    sp = ["buyers", "repeat_buyers", "repeat_rate", "median_days", "repeat_d30", "repeat_d90", "repeat_d180", "repeat_d365"]
    data["second"] = query({"measures": [f"second_purchase.{m}" for m in sp]})[0]
    data["second_hist"] = query({"measures": ["second_purchase.buyers"], "dimensions": ["second_purchase.second_interval"],
                                 "order": {"second_purchase.second_interval": "asc"}})
    data["second_channels"] = query({"measures": [f"second_purchase.{m}" for m in
                                                  ("buyers", "repeat_rate", "median_days", "repeat_d90", "repeat_d365")],
                                     "dimensions": ["second_purchase.traffic_source"],
                                     "order": {"second_purchase.buyers": "desc", "second_purchase.traffic_source": "asc"}})

    # --- ABC-XYZ (снимок) ---
    data["abc_matrix"] = query({"measures": ["abc_xyz.brands", "abc_xyz.revenue_share"],
                                "dimensions": ["abc_xyz.abc_class", "abc_xyz.xyz_class"],
                                "order": {"abc_xyz.abc_class": "asc", "abc_xyz.xyz_class": "asc"}})
    # 2.6 тыс. брендов — компактно: колонки отдельно, строки массивами (иначе имена ключей — 2/3 объёма)
    cols = ["brand", "abc_xyz_class", "department", "category", "net_revenue", "units", "demand_cv", "revenue_share"]
    digits = {"net_revenue": None, "demand_cv": 3, "revenue_share": 6}       # None → целое
    brands = query({"measures": ["abc_xyz.net_revenue", "abc_xyz.units", "abc_xyz.demand_cv", "abc_xyz.revenue_share"],
                    "dimensions": ["abc_xyz.brand", "abc_xyz.abc_xyz_class", "abc_xyz.department",
                                   "abc_xyz.category"],
                    "order": {"abc_xyz.net_revenue": "desc"}, "limit": 5000})
    data["abc_brands"] = {"cols": cols, "rows": [[round(r[c], digits[c]) if c in digits else r[c] for c in cols]
                                                 for r in brands]}

    # кривая Парето: 101 точка на линию, итоги — по строке на объект
    data["pareto"] = query({"measures": ["pareto.brands_share", "pareto.products_share", "pareto.buyers_share"],
                            "dimensions": ["pareto.top_pct"], "order": {"pareto.top_pct": "asc"}})
    data["pareto_totals"] = query({"measures": ["pareto.entities", "pareto.share_for_80", "pareto.top20_share",
                                                "pareto.gini"],
                                   "dimensions": ["pareto.entity"], "order": {"pareto.entities": "asc"}})

    # --- RFM (снимок) ---
    data["rfm_segments"] = query({"measures": ["rfm.buyers", "rfm.revenue_share", "rfm.avg_recency_days",
                                               "rfm.avg_frequency", "rfm.avg_monetary", "rfm.monetary"],
                                  "dimensions": ["rfm.segment"], "order": {"rfm.monetary": "desc"}})
    data["rfm_grid"] = query({"measures": ["rfm.buyers", "rfm.avg_monetary"],
                              "dimensions": ["rfm.r_score", "rfm.f_score"],
                              "order": {"rfm.r_score": "asc", "rfm.f_score": "asc"}})
    # состав сегментов: топ-200 покупателей каждого сегмента по выручке — клик по сегменту / ячейке R × F фильтрует
    # список в браузере (на дашборде — cross-filter); колонки отдельно, строки массивами
    cols = ["user_id", "segment", "rfm_cell", "country", "traffic_source", "last_order_at",
            "recency_days", "orders", "monetary"]
    rows = []
    for seg in sorted(r["segment"] for r in data["rfm_segments"]):
        rows += query({"measures": ["rfm.avg_recency_days", "rfm.avg_frequency", "rfm.monetary"],
                       "dimensions": ["rfm.user_id", "rfm.segment", "rfm.rfm_cell",
                                      "rfm.country", "rfm.traffic_source", "rfm.last_order_at"],
                       "filters": [{"member": "rfm.segment", "operator": "equals", "values": [seg]}],
                       "order": {"rfm.monetary": "desc", "rfm.user_id": "asc"}, "limit": 200})
    rows.sort(key=lambda r: (-r["monetary"], r["user_id"]))
    for r in rows:
        r.update(last_order_at=str(r["last_order_at"])[:10], recency_days=r["avg_recency_days"],
                 orders=r["avg_frequency"], monetary=round(r["monetary"], 2))
    data["rfm_buyers"] = {"cols": cols, "rows": [[r[c] for c in cols] for r in rows]}

    # --- BCG (снимок): 36 категорий целиком, квадранты — в браузере суммами по категориям ---
    data["bcg"] = query({"measures": ["bcg.net_revenue", "bcg.net_revenue_prev", "bcg.revenue_growth",
                                      "bcg.relative_share", "bcg.revenue_share", "bcg.store_growth"],
                         "dimensions": ["bcg.department", "bcg.category", "bcg.bcg_quadrant"],
                         "order": {"bcg.net_revenue": "desc", "bcg.department": "asc", "bcg.category": "asc"}})

    # --- History: тренды — последние 12 помесячных снимков (как Last year на дашборде), матрицы — последний снимок ---
    last = d0.replace(year=d0.year + 1)                           # снимок на первое число месяца последнего заказа
    # снимки — первые числа месяцев, поэтому (d0, last] — ровно 12 снимков
    snapshots = {"dimension": "abc_xyz_history.snapshot_date", "granularity": "month",
                 "dateRange": [(d0 + dt.timedelta(days=1)).isoformat(), last.isoformat()]}
    data["abc_history"] = query({"measures": ["abc_xyz_history.revenue_share", "abc_xyz_history.changed_brands"],
                                 "dimensions": ["abc_xyz_history.abc_xyz_class"], "timeDimensions": [snapshots],
                                 "order": {"abc_xyz_history.snapshot_date": "asc", "abc_xyz_history.abc_xyz_class": "asc"}})
    data["rfm_history"] = query({"measures": ["rfm_history.buyers_share", "rfm_history.moved_buyers"],
                                 "dimensions": ["rfm_history.segment"],
                                 "timeDimensions": [{**snapshots, "dimension": "rfm_history.snapshot_date"}],
                                 "order": {"rfm_history.snapshot_date": "asc", "rfm_history.segment": "asc"}})
    data["abc_transitions"] = query({"measures": ["abc_xyz_history.brands"],
                                     "dimensions": ["abc_xyz_history.prev_abc_xyz_class", "abc_xyz_history.abc_xyz_class"],
                                     "filters": [{"member": "abc_xyz_history.snapshot", "operator": "equals",
                                                  "values": [last.isoformat()]}],
                                     "order": {"abc_xyz_history.prev_abc_xyz_class": "asc",
                                               "abc_xyz_history.abc_xyz_class": "asc"}})
    data["rfm_transitions"] = query({"measures": ["rfm_history.buyers"],
                                     "dimensions": ["rfm_history.prev_segment", "rfm_history.segment"],
                                     "filters": [{"member": "rfm_history.snapshot", "operator": "equals",
                                                  "values": [last.isoformat()]}],
                                     "order": {"rfm_history.prev_segment": "asc", "rfm_history.segment": "asc"}})
    data["meta"]["history_snapshot"] = last.isoformat()

    DOCS.mkdir(exist_ok=True)
    js = "// Сгенерировано scripts/build_demo.py — не править руками.\nwindow.DEMO = " + \
         json.dumps(data, ensure_ascii=False, separators=(",", ":")) + ";\n"
    (DOCS / "data.js").write_text(js)
    # Pages отдаёт файлы с кэшем на 10 минут: хеш данных в адресе — страница не возьмёт из кэша прошлый data.js
    index = DOCS / "index.html"
    version = hashlib.md5(js.encode()).hexdigest()[:10]
    index.write_text(re.sub(r'<script src="data\.js(\?v=\w+)?"></script>',
                            f'<script src="data.js?v={version}"></script>', index.read_text()))
    shutil.copy(ROOT / "superset/assets/vc-logo.svg", DOCS / "vc-logo.svg")
    (DOCS / ".nojekyll").touch()      # GitHub Pages отдаёт файлы как есть, без Jekyll
    print(f"docs/data.js: {len(js) / 1024:.0f} KB, rows: "
          + ", ".join(f"{k}={len(v)}" for k, v in data.items() if isinstance(v, list)))


if __name__ == "__main__":
    main()
