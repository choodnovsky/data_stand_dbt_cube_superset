#!/usr/bin/env python3
"""Статический снимок дашборда «Sales report» для GitHub Pages.

Выгружает данные из Cube REST API (те же views и меры, что у Superset) в docs/data.js.
Страница docs/index.html рисует их через ECharts — без сервера, без Superset.

    python3 scripts/build_demo.py

Нужны запущенный Cube (localhost:4000) и CUBE_API_SECRET в корневом .env. Только стандартная библиотека.
Запускать через пару минут после dbt build — когда Cube пересоберёт rollup.
Окно снимка — 12 полных месяцев до месяца последнего заказа (то же окно, что у ABC-XYZ);
сравнение KPI — с теми же 12 месяцами годом раньше.
"""
import base64
import datetime as dt
import hashlib
import hmac
import json
import pathlib
import shutil
import time
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
API = "http://localhost:4000/cubejs-api/v1/load"


def token(secret):
    """JWT для Cube REST API, подписанный CUBE_API_SECRET из корневого .env."""
    b64 = lambda d: base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=")
    now = int(time.time())
    head = b64({"alg": "HS256", "typ": "JWT"}) + b"." + b64({"iat": now, "exp": now + 3600})
    sig = base64.urlsafe_b64encode(hmac.new(secret.encode(), head, hashlib.sha256).digest()).rstrip(b"=")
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
    """Запрос к Cube → строки с ключами без префикса view; помесячные даты — строкой 'YYYY-MM'."""
    url = API + "?query=" + urllib.parse.quote(json.dumps(q))
    while True:
        resp = json.load(urllib.request.urlopen(urllib.request.Request(url, headers=AUTH), timeout=120))
        if resp.get("error") != "Continue wait":        # Cube ещё считает — спрашиваем снова
            break
        time.sleep(2)
    months = [td["dimension"].split(".")[1] for td in q.get("timeDimensions", []) if td.get("granularity") == "month"]
    out = []
    for r in resp["data"]:
        r = {k.split(".")[1]: num(v) for k, v in r.items()}       # sales.order_created_at.month → order_created_at
        out.append({**r, **{k: str(r[k])[:7] for k in months}})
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
    coh_start = prev[0]                                           # когорты — 24 месяца
    print("snapshot", snap, "window", cur, "previous", prev)

    kpi_m = ["revenue", "net_revenue", "net_margin_pct", "orders_count", "avg_check", "return_rate",
             "net_revenue_share", "avg_delivery_days"]
    data = {
        "meta": {"snapshot": snap, "window": cur, "previous": prev,
                 "generated": dt.datetime.now().strftime("%Y-%m-%d %H:%M")},
        "kpi": {"cur": sales(kpi_m, date_range=cur)[0], "prev": sales(kpi_m, date_range=prev)[0]},
    }

    # --- Overview ---
    data["traffic"] = sales(["net_revenue"], ["traffic_source"], cur, "month")
    data["buyers"] = sales(["buyers"], ["gender", "age_group"], cur)

    # --- Sales ---
    data["monthly"] = sales(["revenue", "net_revenue", "avg_delivery_days", "return_rate", "count"],
                            date_range=cur, granularity="month")
    # аддитивные меры по отдел × категория: доли и средние считаются в браузере из сумм
    data["categories"] = sales(["count", "returned_count", "revenue", "net_revenue", "net_margin"],
                               ["department", "category"], cur)
    data["category_month"] = sales(["net_revenue"], ["category"], cur, "month")
    data["brands"] = sales(["orders_count", "revenue", "cancelled_revenue", "returned_revenue", "net_revenue",
                            "net_cost", "net_margin", "net_margin_pct"], ["brand"], cur,
                           order={"net_revenue": "desc"}, limit=20)
    data["countries"] = sales(["net_revenue"], ["country"], cur, order={"net_revenue": "desc"}, limit=10)
    data["status"] = sales(["count"], ["item_status"], cur)

    # --- Logistics ---
    data["status_month"] = sales(["count"], ["item_status"], cur, "month")
    data["dc"] = sales(["count", "avg_delivery_days", "returned_count", "return_rate", "net_revenue"],
                       ["distribution_center_name"], cur, order={"count": "desc"})

    # --- Cohorts: месячные когорты за 24 месяца ---
    hz = [7, 30, 90, 180, 365]
    data["cohorts"] = query({"measures": ["cohorts.cohort_size", "cohorts.churn_rate"]
                             + [f"cohorts.arpu_d{h}" for h in hz] + [f"cohorts.retention_window_d{h}" for h in hz],
                             "timeDimensions": [{"dimension": "cohorts.cohort_date", "granularity": "month",
                                                 "dateRange": [coh_start, end]}],
                             "order": {"cohorts.cohort_date": "asc"}})
    data["horizons"] = hz
    data["new_buyers"] = query({"measures": ["cohorts.cohort_size"], "dimensions": ["cohorts.traffic_source"],
                                "timeDimensions": [{"dimension": "cohorts.cohort_date", "granularity": "month",
                                                    "dateRange": cur}]})

    # --- ABC-XYZ (снимок) ---
    data["abc_matrix"] = query({"measures": ["abc_xyz.brands", "abc_xyz.revenue_share"],
                                "dimensions": ["abc_xyz.abc_class", "abc_xyz.xyz_class"]})
    # 2.6 тыс. брендов — компактно: колонки отдельно, строки массивами (иначе имена ключей — 2/3 объёма)
    cols = ["brand", "abc_xyz_class", "department", "category", "net_revenue", "units", "demand_cv", "revenue_share"]
    brands = query({"measures": ["abc_xyz.net_revenue", "abc_xyz.units", "abc_xyz.demand_cv", "abc_xyz.revenue_share"],
                    "dimensions": ["abc_xyz.brand", "abc_xyz.abc_xyz_class", "abc_xyz.department",
                                   "abc_xyz.category"],
                    "order": {"abc_xyz.net_revenue": "desc"}, "limit": 5000})
    data["abc_brands"] = {"cols": cols, "rows": [[round(r[c], 6) if c == "revenue_share" else
                                                  round(r[c]) if c == "net_revenue" else
                                                  round(r[c], 3) if c == "demand_cv" else r[c]
                                                  for c in cols] for r in brands]}

    # --- RFM (снимок) ---
    data["rfm_segments"] = query({"measures": ["rfm.buyers", "rfm.revenue_share", "rfm.avg_recency_days",
                                               "rfm.avg_frequency", "rfm.avg_monetary", "rfm.monetary"],
                                  "dimensions": ["rfm.segment"], "order": {"rfm.monetary": "desc"}})
    data["rfm_grid"] = query({"measures": ["rfm.buyers", "rfm.avg_monetary"],
                              "dimensions": ["rfm.r_score", "rfm.f_score"]})

    DOCS.mkdir(exist_ok=True)
    js = "// Сгенерировано scripts/build_demo.py — не править руками.\nwindow.DEMO = " + \
         json.dumps(data, ensure_ascii=False, separators=(",", ":")) + ";\n"
    (DOCS / "data.js").write_text(js)
    shutil.copy(ROOT / "superset/assets/vc-logo.svg", DOCS / "vc-logo.svg")
    (DOCS / ".nojekyll").touch()      # GitHub Pages отдаёт файлы как есть, без Jekyll
    print(f"docs/data.js: {len(js) / 1024:.0f} KB, rows: "
          + ", ".join(f"{k}={len(v)}" for k, v in data.items() if isinstance(v, list)))


if __name__ == "__main__":
    main()
