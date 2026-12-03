-- Независимая сверка когорт покупателей (без Cube), недельные когорты 2025.
-- День 0 = первая покупка (заказ не Cancelled). Матурити: d0 + N <= дата среза.
-- Логика нарочно другая, чем в Cube: сначала свёртка на пользователя, потом агрегат по неделе.
WITH
    (SELECT max(toDate(order_created_at)) FROM cube.fct_order_items) AS as_of,
    30 AS N,
    items AS (
        SELECT user_id, order_id, status, sale_price, toDate(order_created_at) AS d
        FROM cube.fct_order_items WHERE status != 'Cancelled'
    ),
    first AS (SELECT user_id, min(d) AS d0 FROM items GROUP BY user_id),
    per_user AS (
        SELECT
            f.user_id, f.d0,
            groupUniqArray(dateDiff('day', f.d0, i.d))                                    AS buy_days,
            sumIf(i.sale_price, i.status != 'Returned' AND dateDiff('day', f.d0, i.d) <= N) AS rev_n,
            uniqExactIf(i.order_id, i.status != 'Returned' AND dateDiff('day', f.d0, i.d) <= N) AS orders_n,
            countIf(dateDiff('day', f.d0, i.d) <= N)                                      AS items_n,
            countIf(i.status = 'Returned' AND dateDiff('day', f.d0, i.d) <= N)            AS ret_items_n
        FROM first AS f INNER JOIN items AS i ON i.user_id = f.user_id
        GROUP BY f.user_id, f.d0
    )
SELECT
    toMonday(d0)                                                         AS cohort_week,
    countIf(d0 + N <= as_of)                                             AS cohort_size_d30,
    countIf(has(buy_days, 1) AND d0 + 1 <= as_of) / nullIf(countIf(d0 + 1 <= as_of), 0) AS retention_d1,
    countIf(has(buy_days, 7) AND d0 + 7 <= as_of) / nullIf(countIf(d0 + 7 <= as_of), 0) AS retention_d7,
    countIf(arrayExists(x -> x BETWEEN 1 AND N, buy_days) AND d0 + N <= as_of)
        / nullIf(cohort_size_d30, 0)                                     AS retention_window_d30,
    sumIf(rev_n, d0 + N <= as_of) / nullIf(cohort_size_d30, 0)           AS arpu_d30,
    sumIf(rev_n, d0 + N <= as_of) / nullIf(sumIf(orders_n, d0 + N <= as_of), 0) AS avg_check_d30,
    sumIf(ret_items_n, d0 + N <= as_of) / nullIf(sumIf(items_n, d0 + N <= as_of), 0) AS return_rate_d30
FROM per_user
WHERE cohort_week BETWEEN '2025-01-06' AND '2025-12-22'
GROUP BY cohort_week
ORDER BY cohort_week
;

-- Чёрн по месячным когортам: нет покупок дольше 90 дней на дату среза.
-- База — купившие впервые >= 90 дней назад.
WITH
    (SELECT max(toDate(order_created_at)) FROM cube.fct_order_items) AS as_of,
    u AS (
        SELECT user_id, min(toDate(order_created_at)) AS d0, max(toDate(order_created_at)) AS d_last
        FROM cube.fct_order_items WHERE status != 'Cancelled'
        GROUP BY user_id
    )
SELECT toStartOfMonth(d0) AS cohort_month,
       countIf(d0 + 90 <= as_of)                         AS churn_base,
       countIf(d0 + 90 <= as_of AND d_last + 90 < as_of) AS churned,
       churned / nullIf(churn_base, 0)                   AS churn_rate
FROM u
WHERE cohort_month >= '2025-01-01'
GROUP BY cohort_month
ORDER BY cohort_month
