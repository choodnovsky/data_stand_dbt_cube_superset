#!/usr/bin/env python3
"""Статический снимок дашборда «Sales report» для GitHub Pages.

Выгружает данные из Cube REST API (те же views и меры, что у Superset) в docs/data.js.
Страница docs/index.html рисует их через ECharts — без сервера, без Superset.

    python3 scripts/build_demo.py

Нужны запущенный Cube (localhost:4000) и CUBE_API_SECRET в корневом .env. Только стандартная библиотека.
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


def env():
    vals = {}
    for line in (ROOT / ".env").read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            vals[k.strip()] = v.strip().strip("'\"")
    return vals


def token(secret):
    b64 = lambda d: base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=")
    now = int(time.time())
    head = b64({"alg": "HS256", "typ": "JWT"}) + b"." + b64({"iat": now, "exp": now + 3600})
    sig = base64.urlsafe_b64encode(hmac.new(secret.encode(), head, hashlib.sha256).digest()).rstrip(b"=")
    return (head + b"." + sig).decode()


TOKEN = token(env()["CUBE_API_SECRET"])


def load(query):
    """Запрос к Cube; «Continue wait» — Cube ещё считает, повторяем."""
    url = API + "?query=" + urllib.parse.quote(json.dumps(query))
    for _ in range(90):
        req = urllib.request.Request(url, headers={"Authorization": TOKEN})
        resp = json.load(urllib.request.urlopen(req))
        if "error" not in resp:
            return [{k.split(".", 1)[1]: v for k, v in row.items()} for row in resp["data"]]
        if "Continue wait" not in resp["error"]:
            raise RuntimeError(f"{resp['error']}\n{json.dumps(query)}")
        time.sleep(2)
    raise TimeoutError(json.dumps(query))


def num(v, nd=4):
    """Числа из Cube приходят строками; округляем, чтобы data.js был компактным."""
    if v is None:
        return None
    try:
        f = float(v)
    except (TypeError, ValueError):
        return v
    return int(f) if f.is_integer() else round(f, nd)


def rows(query, keys=None):
    out = []
    for r in load(query):
        r = {k.split(".")[0]: num(v) for k, v in r.items()}   # order_created_at.month → order_created_at
        if keys:
            r = {k: r[k] for k in keys}
        out.append(r)
    return out


def month(v):
    return str(v)[:7]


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
    return rows(q)


def main():
    # --- окно снимка: из витрины ABC-XYZ (12 полных месяцев до месяца последнего заказа) ---
    win = rows({"dimensions": ["abc_xyz.snapshot_date", "abc_xyz.window_start", "abc_xyz.window_end"],
                "limit": 1})[0]
    snap, start, end = (str(win[k])[:10] for k in ("snapshot_date", "window_start", "window_end"))
    d0, d1 = dt.date.fromisoformat(start), dt.date.fromisoformat(end)
    cur = [start, end]
    prev = [d0.replace(year=d0.year - 1).isoformat(), d1.replace(year=d1.year - 1).isoformat()]
    coh_start = d0.replace(year=d0.year - 1).isoformat()          # когорты — 24 месяца
    print("snapshot", snap, "window", cur, "previous", prev)

    kpi_m = ["revenue", "net_revenue", "net_margin_pct", "orders_count", "avg_check", "return_rate",
             "net_revenue_share", "avg_delivery_days"]
    data = {
        "meta": {"snapshot": snap, "window": cur, "previous": prev,
                 "generated": dt.datetime.now().strftime("%Y-%m-%d %H:%M")},
        "kpi": {"cur": sales(kpi_m, date_range=cur)[0], "prev": sales(kpi_m, date_range=prev)[0]},
    }

    # --- Overview ---
    data["traffic"] = [{**r, "order_created_at": month(r["order_created_at"])} for r in
                       sales(["net_revenue"], ["traffic_source"], cur, "month")]
    data["buyers"] = sales(["buyers"], ["gender", "age_group"], cur)

    # --- Sales ---
    data["monthly"] = [{**r, "order_created_at": month(r["order_created_at"])} for r in
                       sales(["revenue", "net_revenue", "avg_delivery_days", "return_rate", "count"],
                             date_range=cur, granularity="month")]
    # аддитивные меры по отдел × категория: доли и средние считаются в браузере из сумм
    data["categories"] = sales(["count", "returned_count", "revenue", "net_revenue", "net_margin"],
                               ["department", "category"], cur)
    data["category_month"] = [{**r, "order_created_at": month(r["order_created_at"])} for r in
                              sales(["net_revenue"], ["category"], cur, "month")]
    data["brands"] = sales(["orders_count", "revenue", "cancelled_revenue", "returned_revenue", "net_revenue",
                            "net_cost", "net_margin", "net_margin_pct"], ["brand"], cur,
                           order={"net_revenue": "desc"}, limit=20)
    data["countries"] = sales(["net_revenue"], ["country"], cur, order={"net_revenue": "desc"}, limit=10)
    data["status"] = sales(["count"], ["item_status"], cur)

    # --- Logistics ---
    data["status_month"] = [{**r, "order_created_at": month(r["order_created_at"])} for r in
                            sales(["count"], ["item_status"], cur, "month")]
    data["dc"] = sales(["count", "avg_delivery_days", "returned_count", "return_rate", "net_revenue"],
                       ["distribution_center_name"], cur, order={"count": "desc"})

    # --- Cohorts: месячные когорты за 24 месяца ---
    hz = [7, 30, 90, 180, 365]
    coh = rows({"measures": ["cohorts.cohort_size", "cohorts.churn_rate"]
                + [f"cohorts.arpu_d{h}" for h in hz] + [f"cohorts.retention_window_d{h}" for h in hz],
                "timeDimensions": [{"dimension": "cohorts.cohort_date", "granularity": "month",
                                    "dateRange": [coh_start, end]}],
                "order": {"cohorts.cohort_date": "asc"}})
    data["cohorts"] = [{**r, "cohort_date": month(r["cohort_date"])} for r in coh]
    data["horizons"] = hz
    nb = rows({"measures": ["cohorts.cohort_size"], "dimensions": ["cohorts.traffic_source"],
               "timeDimensions": [{"dimension": "cohorts.cohort_date", "granularity": "month",
                                   "dateRange": cur}]})
    data["new_buyers"] = [{**r, "cohort_date": month(r["cohort_date"])} for r in nb]

    # --- ABC-XYZ (снимок) ---
    data["abc_matrix"] = rows({"measures": ["abc_xyz.brands", "abc_xyz.revenue_share"],
                               "dimensions": ["abc_xyz.abc_class", "abc_xyz.xyz_class"]})
    # 2.6 тыс. брендов — компактно: колонки отдельно, строки массивами (иначе имена ключей — 2/3 объёма)
    cols = ["brand", "abc_xyz_class", "department", "category", "net_revenue", "units", "demand_cv", "revenue_share"]
    brands = rows({"measures": ["abc_xyz.net_revenue", "abc_xyz.units", "abc_xyz.demand_cv", "abc_xyz.revenue_share"],
                   "dimensions": ["abc_xyz.brand", "abc_xyz.abc_xyz_class", "abc_xyz.department",
                                  "abc_xyz.category"],
                   "order": {"abc_xyz.net_revenue": "desc"}, "limit": 5000})
    data["abc_brands"] = {"cols": cols, "rows": [[round(r[c], 6) if c == "revenue_share" else
                                                  round(r[c]) if c == "net_revenue" else
                                                  round(r[c], 3) if c == "demand_cv" else r[c]
                                                  for c in cols] for r in brands]}

    # --- RFM (снимок) ---
    data["rfm_segments"] = rows({"measures": ["rfm.buyers", "rfm.revenue_share", "rfm.avg_recency_days",
                                              "rfm.avg_frequency", "rfm.avg_monetary", "rfm.monetary"],
                                 "dimensions": ["rfm.segment"], "order": {"rfm.monetary": "desc"}})
    data["rfm_grid"] = rows({"measures": ["rfm.buyers", "rfm.avg_monetary"],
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
