#!/usr/bin/env python3
"""
Генератор свежих данных ecommerce для raw — «живой» источник с CDC.

Что делает один запуск (--apply):
  1. Новые дни: users / orders / order_items за дни после последнего сгенерированного — до вчера.
  2. CDC: заказы последних LIFECYCLE_DAYS дней «живут» — Processing → Shipped → Complete (→ Returned).
     Если статус на дату среза поменялся, в raw дописывается НОВАЯ ВЕРСИЯ строки заказа и его позиций.
     Версия = raw._loaded_at; silver (ReplacingMergeTree(_version)) оставляет последнюю.
  3. dbt build — свежие данные во всех слоях (bronze/silver обновляются MV сразу при вставке в raw).

  --reset --apply: raw очищается, заливается исходник из data/*.csv, все модели пересоздаются
                   (dbt build --full-refresh), затем шаги 1–3 — история от конца исходника до вчера.

Логика данных (не противоречит сама себе):
  * жизненный цикл заказа берётся из «шаблона» — реального заказа исходника за TEMPLATE_YEAR:
    задержки отгрузки/доставки/возврата, товары, пол покупателя, лаг регистрация → заказ.
    Шаблоны, «зависшие» в исходнике (Processing/Shipped), доживают до Complete с задержками
    случайного Complete-шаблона. Итоговая доля: ~10% возвратов, ~15% отмен — как в исходнике;
  * статус на дату среза S (конец вчерашнего дня) выводится из событий: что позже S — ещё не случилось;
  * позиция наследует статус и даты заказа; created_at позиции = корзина, не позже оформления заказа;
  * sale_price = retail_price товара (правило исходника);
  * объём — от уровня последних 14 дней исходника, рост ORDERS_GROWTH / USERS_GROWTH в год,
    сезонность SEASONALITY, шум ±NOISE. Без обрыва на стыке с исходником.

Идемпотентность и детерминизм (запускать можно сколько угодно раз):
  * состояние — только в raw; день D генерируется из состояния «всё, что раньше D» и seed = D,
    поэтому повторная генерация дня даёт те же id и строки;
  * последний сгенерированный день перегенерируется каждый раз: вставка — анти-джойном по id,
    недостающее (после сбоя посередине) докладывается, существующее пропускается;
  * план жизни заказа восстанавливается из order_id (seed = order_id) — хранить его не нужно;
  * CDC сравнивает план с последней версией в raw и пишет только разницу. Повтор → 0 версий.

Примеры:
  python3 scripts/fresh_data.py                    # dry-run: что будет сделано
  python3 scripts/fresh_data.py --apply            # догенерировать до вчера + CDC + dbt build
  python3 scripts/fresh_data.py --reset --apply    # всё с нуля: raw из CSV + история до вчера
  python3 scripts/fresh_data.py --db raw_test --apply --no-dbt   # тест на копии raw
"""
import argparse
import bisect
import csv
import datetime as dt
import json
import os
import random
import subprocess
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict

# --- Параметры «бизнеса» -----------------------------------------------------
SEASONALITY = {1: 0.90, 2: 0.85, 3: 0.95, 4: 0.95, 5: 1.00, 6: 0.95,
               7: 0.95, 8: 1.00, 9: 1.00, 10: 1.05, 11: 1.25, 12: 1.30}
ORDERS_GROWTH = 0.15        # +15% заказов в год
USERS_GROWTH = 0.10         # +10% регистраций в год
NOISE = 0.06                # дневной шум объёма (σ)
TEMPLATE_YEAR = 2023        # последний полный год исходника — шаблоны заказов
ANCHOR_DAYS = 14            # уровень объёма = последние 14 полных дней исходника
LIFECYCLE_DAYS = 16         # заказ финализируется <= 11 дней (возврат); окно CDC с запасом
NEWCOMER_MAX_LAG = 30       # «новичок»: заказ в течение 30 дней после регистрации

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(PROJECT_ROOT, "data")
UTC = dt.timezone.utc
EVENTS = ("shipped_at", "delivered_at", "returned_at")

COLS = {
    "users": ["id", "first_name", "last_name", "email", "age", "gender", "state", "street_address",
              "postal_code", "city", "country", "traffic_source", "created_at"],
    "orders": ["order_id", "user_id", "status", "created_at", "returned_at", "shipped_at", "delivered_at",
               "num_of_item"],
    "order_items": ["id", "order_id", "user_id", "product_id", "status", "created_at", "shipped_at",
                    "delivered_at", "returned_at", "sale_price"],
}
KEY = {"users": "id", "orders": "order_id", "order_items": "id"}


# =============================================================================
# ClickHouse по HTTP
# =============================================================================
def read_env():
    env = {}
    with open(os.path.join(PROJECT_ROOT, ".env")) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip().strip('"').strip("'")
    return env


class ClickHouse:
    def __init__(self, env, db):
        self.url = f"http://localhost:{env.get('CH_HTTP_PORT', '8123')}/"
        self.headers = {"X-ClickHouse-User": env["CH_USER"], "X-ClickHouse-Key": env["CH_PASSWORD"]}
        self.db = db

    def _post(self, sql, body=b""):
        sql = sql.replace("__DB__", self.db)
        url = self.url + "?" + urllib.parse.urlencode({"query": sql}) if body else self.url
        data = body if body else sql.encode()
        req = urllib.request.Request(url, data=data, headers=self.headers, method="POST")
        try:
            with urllib.request.urlopen(req) as resp:
                return resp.read().decode()
        except urllib.error.HTTPError as e:
            raise SystemExit(f"ClickHouse: {e.read().decode()[:1000]}\nSQL: {sql[:300]}")
        except urllib.error.URLError as e:     # сервер отказал до чтения тела → ошибку видно только так
            raise SystemExit(f"ClickHouse: {e}\nSQL: {sql[:300]}")

    def rows(self, sql):
        out = self._post(sql + "\nFORMAT JSONEachRow")
        return [json.loads(line) for line in out.splitlines() if line]

    def value(self, sql):
        return self.rows(sql)[0]

    def execute(self, sql):
        self._post(sql)

    def structure(self, table):
        """'col Type, …' для input() — типы берём из самой таблицы raw."""
        cols = self.rows(f"SELECT name, type FROM system.columns "
                         f"WHERE database = '{self.db}' AND table = 'ecommerce__{table}'")
        types = {c["name"]: c["type"] for c in cols}
        return ", ".join(f"{c} {types[c]}" for c in COLS[table]).replace("'", "\\'")   # DateTime('UTC') внутри '…'

    def insert(self, table, rows, anti_join=False, chunk=50_000):
        """Вставка JSONEachRow. anti_join=True — только строки, чьих ключей ещё нет в таблице."""
        if not rows:
            return 0
        cols = ", ".join(COLS[table])
        where = f"WHERE {KEY[table]} NOT IN (SELECT {KEY[table]} FROM __DB__.ecommerce__{table})" if anti_join else ""
        sql = (f"INSERT INTO __DB__.ecommerce__{table} ({cols}) SELECT {cols} "
               f"FROM input('{self.structure(table)}') {where} FORMAT JSONEachRow")
        before = self.count(table)
        for i in range(0, len(rows), chunk):
            body = "\n".join(json.dumps({c: r[c] for c in COLS[table]}) for r in rows[i:i + chunk])
            self._post(sql, body.encode())
        return self.count(table) - before

    def count(self, table):
        return int(self.value(f"SELECT count() AS n FROM __DB__.ecommerce__{table}")["n"])


# =============================================================================
# Исходник (data/*.csv): шаблоны, атрибуты пользователей, цены, уровень объёма
# =============================================================================
def ts(s):
    """Строка даты из CSV / ClickHouse → aware datetime (UTC), секунды без дробей."""
    if not s:
        return None
    d = dt.datetime.fromisoformat(s)
    return (d if d.tzinfo else d.replace(tzinfo=UTC)).astimezone(UTC).replace(microsecond=0)


def fmt(d):
    return d.strftime("%Y-%m-%d %H:%M:%S") if d else None


def read_csv(name):
    with open(os.path.join(DATA, name), newline="") as f:
        return list(csv.DictReader(f))


class Source:
    def __init__(self):
        users = read_csv("users.csv")
        orders = read_csv("orders.csv")
        items = read_csv("order_items.csv")
        self.prices = {r["id"]: float(r["retail_price"]) for r in read_csv("products.csv")}

        self.user_templates = sorted(users, key=lambda u: int(u["id"]))
        user_by_id = {u["id"]: u for u in users}
        self.max_order_id = max(int(o["order_id"]) for o in orders)
        self.end_day = max(ts(o["created_at"]) for o in orders).date()

        items_by_order = defaultdict(list)
        for it in items:
            items_by_order[it["order_id"]].append(it)

        # шаблоны: заказы TEMPLATE_YEAR, порядок фиксирован (order_id) → индекс детерминирован
        self.templates, self.complete = [], []
        for o in sorted(orders, key=lambda o: int(o["order_id"])):
            c = ts(o["created_at"])
            if c.year != TEMPLATE_YEAR or o["order_id"] not in items_by_order:
                continue
            u = user_by_id[o["user_id"]]
            t = {
                "status": o["status"],
                "gender": u["gender"],
                "lag": (c - ts(u["created_at"])).total_seconds() / 86400,
                "events": {k: (ts(o[k]) - c) if o[k] else None for k in EVENTS},
                "items": [(it["product_id"], ts(it["created_at"]) - c)
                          for it in sorted(items_by_order[o["order_id"]], key=lambda i: int(i["id"]))],
            }
            self.templates.append(t)
            if t["status"] == "Complete" and t["events"]["delivered_at"]:
                self.complete.append(t)

        # уровень объёма: последние ANCHOR_DAYS полных дней исходника, без сезонности
        a0 = self.end_day - dt.timedelta(days=ANCHOR_DAYS)
        in_anchor = lambda s: a0 <= ts(s).date() < self.end_day
        self.anchor_day = a0 + dt.timedelta(days=ANCHOR_DAYS // 2)
        self.orders_per_day = sum(1 for o in orders if in_anchor(o["created_at"])) / ANCHOR_DAYS \
            / SEASONALITY[self.anchor_day.month]
        self.users_per_day = sum(1 for u in users if in_anchor(u["created_at"])) / ANCHOR_DAYS

    def plan(self, order_id):
        """План жизни заказа — детерминированно из order_id: (шаблон, финальный статус, задержки)."""
        r = random.Random(order_id)
        t = self.templates[r.randrange(len(self.templates))]
        if t["status"] in ("Complete", "Returned"):
            return t, t["status"], t["events"]
        if t["status"] == "Cancelled":
            return t, "Cancelled", {k: None for k in EVENTS}
        c = self.complete[r.randrange(len(self.complete))]        # «зависший» шаблон доживает до Complete
        return t, "Complete", {"shipped_at": c["events"]["shipped_at"],
                               "delivered_at": c["events"]["delivered_at"], "returned_at": None}

    def expected(self, day, per_day, growth, seasonal):
        years = (day - self.anchor_day).days / 365.25
        return per_day * (1 + growth) ** years * (SEASONALITY[day.month] if seasonal else 1)


def state_at(created, final, delays, snapshot):
    """Статус и даты событий на момент snapshot: что позже — ещё не случилось."""
    ev = {k: (created + d) if d is not None else None for k, d in delays.items()}
    ev = {k: (v if v and v <= snapshot else None) for k, v in ev.items()}
    if final == "Cancelled":
        status = "Cancelled"
    elif ev["returned_at"]:
        status = "Returned"
    elif ev["delivered_at"]:
        status = "Complete"
    elif ev["shipped_at"]:
        status = "Shipped"
    else:
        status = "Processing"
    return status, ev


# =============================================================================
# Генерация новых дней
# =============================================================================
def last_generated_day(ch, src):
    r = ch.value(f"SELECT toString(max(toDate(created_at))) AS d, count() AS n FROM __DB__.ecommerce__orders "
                 f"WHERE order_id > {src.max_order_id}")
    return dt.date.fromisoformat(r["d"]) if int(r["n"]) else None


def generate_days(ch, src, day_from, day_to, snapshot):
    """Дни [day_from, day_to] из состояния raw «до day_from». Возвращает строки трёх таблиц."""
    d0 = f"toDate('{day_from}')"
    ids = ch.value(f"""SELECT
        (SELECT max(id) FROM __DB__.ecommerce__users WHERE toDate(created_at) < {d0}) AS u,
        (SELECT max(order_id) FROM __DB__.ecommerce__orders WHERE toDate(created_at) < {d0}) AS o""")
    next_user, next_order = int(ids["u"]) + 1, int(ids["o"]) + 1
    next_item = int(ch.value(f"SELECT max(id) AS i FROM __DB__.ecommerce__order_items "
                             f"WHERE order_id < {next_order}")["i"]) + 1

    # пул покупателей: все зарегистрированные до day_from, по полу и дате регистрации
    reg = defaultdict(list)
    for u in ch.rows(f"SELECT id, gender, toString(created_at) AS c FROM __DB__.ecommerce__users "
                     f"WHERE toDate(created_at) < {d0} ORDER BY created_at, id LIMIT 1 BY id"):
        reg[u["gender"]].append((ts(u["c"]), u["id"]))
    for g in reg:
        reg[g].sort()
    reg_dates = {g: [x[0] for x in v] for g, v in reg.items()}

    def pick_buyer(rng, gender, at, lag):
        lst, dates = reg[gender], reg_dates[gender]
        if lag is not None:                                       # «новичок»
            i = bisect.bisect_left(dates, at - dt.timedelta(days=lag))
            j = bisect.bisect_left(dates, at - dt.timedelta(days=1))
            if i < j:
                return lst[min(i + rng.randrange(3), j - 1)][1]
        hi = bisect.bisect_left(dates, at - dt.timedelta(days=31))
        return lst[rng.randrange(hi)][1]                          # «старичок»

    out = {"users": [], "orders": [], "order_items": []}
    day = day_from
    while day <= day_to:
        rng = random.Random(f"day:{day}")
        start = dt.datetime.combine(day, dt.time(), UTC)
        rand_times = lambda n: sorted(start + dt.timedelta(seconds=int(rng.uniform(0, 86400))) for _ in range(n))

        # пользователи дня
        n_users = max(0, round(src.expected(day, src.users_per_day, USERS_GROWTH, False) * rng.gauss(1, NOISE)))
        for created in rand_times(n_users):
            t = src.user_templates[rng.randrange(len(src.user_templates))]
            u = {c: t[c] for c in COLS["users"]}
            u.update(id=next_user, age=int(t["age"]), created_at=fmt(created),
                     email=f"{t['first_name'].lower()}{t['last_name'].lower()}{next_user}@{t['email'].split('@')[1]}")
            out["users"].append(u)
            reg[u["gender"]].append((created, next_user))            # день позже всех прошлых → порядок не ломается
            reg_dates[u["gender"]].append(created)
            next_user += 1

        # заказы дня
        n_orders = max(0, round(src.expected(day, src.orders_per_day, ORDERS_GROWTH, True) * rng.gauss(1, NOISE)))
        for created in rand_times(n_orders):
            t, final, delays = src.plan(next_order)
            lag = t["lag"] if t["lag"] <= NEWCOMER_MAX_LAG else None
            user_id = pick_buyer(rng, t["gender"], created, lag)
            status, ev = state_at(created, final, delays, snapshot)
            out["orders"].append({
                "order_id": next_order, "user_id": user_id, "status": status, "created_at": fmt(created),
                "returned_at": fmt(ev["returned_at"]), "shipped_at": fmt(ev["shipped_at"]),
                "delivered_at": fmt(ev["delivered_at"]), "num_of_item": len(t["items"])})
            for product_id, offset in t["items"]:
                out["order_items"].append({
                    "id": next_item, "order_id": next_order, "user_id": user_id, "product_id": int(product_id),
                    "status": status, "created_at": fmt(created + min(offset, dt.timedelta(0))),  # корзина <= заказ
                    "shipped_at": fmt(ev["shipped_at"]), "delivered_at": fmt(ev["delivered_at"]),
                    "returned_at": fmt(ev["returned_at"]), "sale_price": src.prices[product_id]})
                next_item += 1
            next_order += 1
        day += dt.timedelta(days=1)
    return out


# =============================================================================
# CDC: новые версии строк для заказов, у которых сменился статус
# =============================================================================
def cdc_updates(ch, src, snapshot):
    since = fmt(snapshot - dt.timedelta(days=LIFECYCLE_DAYS))
    latest = lambda c: f"toString(argMax({c}, _loaded_at)) AS {c}"
    orders = ch.rows(f"""
        SELECT order_id, any(user_id) AS user_id, any(num_of_item) AS num_of_item, toString(any(created_at)) AS created_at,
               argMax(status, _loaded_at) AS status, {latest('shipped_at')}, {latest('delivered_at')}, {latest('returned_at')}
        FROM __DB__.ecommerce__orders
        WHERE order_id > {src.max_order_id} AND created_at >= '{since}'
        GROUP BY order_id
        SETTINGS prefer_column_name_to_alias = 1   -- в WHERE — колонки, не одноимённые алиасы-агрегаты""")
    if not orders:
        return [], []
    expected = {}
    order_rows = []
    for o in orders:
        _, final, delays = src.plan(int(o["order_id"]))
        status, ev = state_at(ts(o["created_at"]), final, delays, snapshot)
        exp = {"status": status, **{k: fmt(v) for k, v in ev.items()}}
        expected[int(o["order_id"])] = exp
        cur = {"status": o["status"], **{k: (o[k] if o[k] and not o[k].startswith("\\N") else None) for k in EVENTS}}
        if cur != exp:
            order_rows.append({**{c: o.get(c) for c in COLS["orders"]}, **exp,
                               "order_id": int(o["order_id"]), "user_id": int(o["user_id"]),
                               "num_of_item": int(o["num_of_item"]), "created_at": fmt(ts(o["created_at"]))})

    item_rows = []
    items = ch.rows(f"""
        SELECT id, any(order_id) AS order_id, any(user_id) AS user_id, any(product_id) AS product_id,
               toString(any(created_at)) AS created_at, any(sale_price) AS sale_price,
               argMax(status, _loaded_at) AS status, {latest('shipped_at')}, {latest('delivered_at')}, {latest('returned_at')}
        FROM __DB__.ecommerce__order_items
        WHERE order_id IN (SELECT order_id FROM __DB__.ecommerce__orders
                           WHERE order_id > {src.max_order_id} AND created_at >= '{since}')
        GROUP BY id
        SETTINGS prefer_column_name_to_alias = 1""")
    for it in items:
        exp = expected.get(int(it["order_id"]))
        if exp is None:
            continue
        cur = {"status": it["status"], **{k: (it[k] if it[k] and not it[k].startswith("\\N") else None) for k in EVENTS}}
        if cur != exp:
            item_rows.append({"id": int(it["id"]), "order_id": int(it["order_id"]), "user_id": int(it["user_id"]),
                              "product_id": int(it["product_id"]), "created_at": fmt(ts(it["created_at"])),
                              "sale_price": it["sale_price"], **exp})
    return order_rows, item_rows


# =============================================================================
# Сброс: raw из CSV, модели с нуля
# =============================================================================
LOAD_SOURCE_SQL = [
    ("distribution_centers", """INSERT INTO __DB__.ecommerce__distribution_centers (id, name)
        SELECT id, name FROM file('distribution_centers.csv', 'CSVWithNames', 'id UInt32, name String')"""),
    ("products", """INSERT INTO __DB__.ecommerce__products
            (id, cost, category, name, brand, retail_price, department, sku, distribution_center_id)
        SELECT id, cost, category, name, brand, retail_price, department, sku, distribution_center_id
        FROM file('products.csv', 'CSVWithNames', 'id UInt32, cost Float64, category String, name String,
             brand String, retail_price Float64, department String, sku String, distribution_center_id UInt32')"""),
    ("users", """INSERT INTO __DB__.ecommerce__users
            (id, first_name, last_name, email, age, gender, state, street_address, postal_code, city, country,
             traffic_source, created_at)
        SELECT id, first_name, last_name, email, age, gender, state, street_address, postal_code, city, country,
               traffic_source, parseDateTimeBestEffort(created_at, 'UTC')
        FROM file('users.csv', 'CSVWithNames', 'id UInt32, first_name String, last_name String, email String,
             age UInt8, gender String, state String, street_address String, postal_code String, city String,
             country String, traffic_source String, created_at String')"""),
    ("orders", """INSERT INTO __DB__.ecommerce__orders
            (order_id, user_id, status, created_at, returned_at, shipped_at, delivered_at, num_of_item)
        SELECT order_id, user_id, status, parseDateTimeBestEffort(created_at, 'UTC'),
               parseDateTimeBestEffortOrNull(returned_at, 'UTC'), parseDateTimeBestEffortOrNull(shipped_at, 'UTC'),
               parseDateTimeBestEffortOrNull(delivered_at, 'UTC'), num_of_item
        FROM file('orders.csv', 'CSVWithNames', 'order_id UInt32, user_id UInt32, status String, created_at String,
             returned_at Nullable(String), shipped_at Nullable(String), delivered_at Nullable(String), num_of_item UInt8')"""),
    ("order_items", """INSERT INTO __DB__.ecommerce__order_items
            (id, order_id, user_id, product_id, status, created_at, shipped_at, delivered_at, returned_at, sale_price)
        SELECT id, order_id, user_id, product_id, status, parseDateTimeBestEffort(created_at, 'UTC'),
               parseDateTimeBestEffortOrNull(shipped_at, 'UTC'), parseDateTimeBestEffortOrNull(delivered_at, 'UTC'),
               parseDateTimeBestEffortOrNull(returned_at, 'UTC'), sale_price
        FROM file('order_items.csv', 'CSVWithNames', 'id UInt64, order_id UInt64, user_id UInt64, product_id UInt64,
             status String, created_at String, shipped_at Nullable(String), delivered_at Nullable(String),
             returned_at Nullable(String), sale_price Float32')"""),
]
DICTIONARIES = ("silver.ecommerce__dict_distribution_centers", "silver.ecommerce__dict_country_city")


def dbt(*args):
    cmd = ["docker", "compose", "run", "--rm", "dbt", *args]
    print(f"\n$ {' '.join(cmd)}", flush=True)
    if subprocess.run(cmd, cwd=PROJECT_ROOT).returncode != 0:
        raise SystemExit("dbt завершился с ошибкой — смотрите лог выше")


def reset(ch, run_dbt):
    tables = ("users", "orders", "order_items", "products", "distribution_centers")
    print("1. очистка raw")
    for t in tables:
        ch.execute(f"TRUNCATE TABLE __DB__.ecommerce__{t}")
    if run_dbt:
        print("2. модели с нуля на пустом raw (bronze/silver — новые таблицы и MV)")
        # seed country_city не трогаем: статичный справочник, а пересоздать его ClickHouse не даст —
        # от таблицы зависит словарь silver.ecommerce__dict_country_city (HAVE_DEPENDENT_OBJECTS)
        dbt("build", "--full-refresh", "--exclude", "resource_type:seed")
    print("3. исходник из data/*.csv → raw (MV несут дальше в bronze/silver)")
    for name, sql in LOAD_SOURCE_SQL:
        ch.execute(sql)
        if name == "distribution_centers" and ch.db == "raw":
            for d in DICTIONARIES:                    # lifetime=0: сами не перечитаются
                ch.execute(f"SYSTEM RELOAD DICTIONARY {d}")
        print(f"   {name:21} {ch.count(name):>8} строк")


# =============================================================================
def check(ch):
    print("проверка raw:")
    for t in ("users", "orders", "order_items"):
        r = ch.value(f"SELECT count() AS n, uniqExact({KEY[t]}) AS u, "
                     f"uniqExact(({KEY[t]}, _loaded_at)) AS v FROM __DB__.ecommerce__{t}")
        ok = "✔" if r["n"] == r["v"] else "✘ дубли версий"
        print(f"   {t:12} строк {int(r['n']):>9}, сущностей {int(r['u']):>9}, версий уникальны {ok}")
    st = ch.rows(f"SELECT status, count() AS n FROM (SELECT argMax(status, _loaded_at) AS status "
                 f"FROM __DB__.ecommerce__orders WHERE created_at >= today() - 30 GROUP BY order_id) "
                 f"GROUP BY status ORDER BY n DESC")
    print("   статусы заказов за 30 дней:", ", ".join(f"{s['status']} {s['n']}" for s in st))


def main():
    ap = argparse.ArgumentParser(description="Свежие данные в raw: новые дни + CDC статусов + dbt build")
    ap.add_argument("--apply", action="store_true", help="выполнить (по умолчанию — dry-run)")
    ap.add_argument("--reset", action="store_true", help="очистить raw, залить исходник, пересоздать модели")
    ap.add_argument("--to", help="последний день, YYYY-MM-DD (по умолч. — вчера; не позже вчера)")
    ap.add_argument("--db", default="raw", help="база ecommerce__* (тест — копия raw)")
    ap.add_argument("--no-dbt", action="store_true", help="не запускать dbt build")
    args = ap.parse_args()
    run_dbt = not args.no_dbt and args.db == "raw"

    ch = ClickHouse(read_env(), args.db)
    print("исходник data/*.csv …", flush=True)
    src = Source()
    print(f"   конец исходника {src.end_day}, шаблонов {len(src.templates)} ({TEMPLATE_YEAR}), "
          f"уровень: заказов/день {src.orders_per_day:.0f} (без сезонности), пользователей/день {src.users_per_day:.0f}")

    yesterday = dt.date.today() - dt.timedelta(days=1)
    day_to = dt.date.fromisoformat(args.to) if args.to else yesterday
    if day_to > yesterday:
        raise SystemExit(f"--to не позже вчера ({yesterday}): silver отбрасывает будущие строки")
    snapshot = dt.datetime.combine(day_to, dt.time(23, 59, 59), UTC)

    if args.reset:
        if not args.apply:
            print(f"dry-run --reset: raw ({args.db}) будет очищена, исходник перезалит, "
                  f"история сгенерирована {src.end_day + dt.timedelta(days=1)} … {day_to}")
            return
        reset(ch, run_dbt)

    # 1. новые дни (последний сгенерированный — заново: анти-джойн докладывает недостающее)
    last = last_generated_day(ch, src)
    day_from = last or src.end_day + dt.timedelta(days=1)
    if day_from <= day_to:
        print(f"генерация {day_from} … {day_to} …", flush=True)
        data = generate_days(ch, src, day_from, day_to, snapshot)
        print("   сгенерировано: " + ", ".join(f"{t} {len(v)}" for t, v in data.items()))
        if args.apply:
            for t in ("users", "orders", "order_items"):     # сначала те, на кого ссылаются
                print(f"   {t:12} +{ch.insert(t, data[t], anti_join=True)}")
    else:
        print(f"новых дней нет: данные есть по {last}")

    # 2. CDC
    orders_v, items_v = cdc_updates(ch, src, snapshot)
    print(f"CDC на {snapshot:%Y-%m-%d %H:%M}: новых версий — заказов {len(orders_v)}, позиций {len(items_v)}")
    if not args.apply:
        print("dry-run: ничего не записано, добавьте --apply")
        return
    ch.insert("orders", orders_v)
    ch.insert("order_items", items_v)
    check(ch)

    # 3. все слои
    if run_dbt:
        dbt("build")


if __name__ == "__main__":
    main()
