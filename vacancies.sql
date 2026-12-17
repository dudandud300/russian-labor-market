-- Работа в России: региональная структура вакансий и проверка зарплат.
-- PostgreSQL
-- Основные результаты: разделы 1-9. Разделы 6-7: нижняя граница, разделы 8-9: верхняя граница.
-- Медианы рассчитаны по объявлениям, без взвешивания числом рабочих мест.
-- Период начисления и единицы оплаты отдельно не унифицированы.
-- Выброс по статистическому правилу не обязательно является ошибкой.
-- Границы отсечения 5000 <= salary_min <= Q3 + 3*IQR. Границы включаются. 
-- Для верхней границы (разделы 8-9) то же правило: 5000 <= salary_max <= Q3 + 3*IQR, квартили считаются по salary_max.


-- 0. СЛУЖЕБНАЯ ПОДГОТОВКА И КОНТРОЛЬ

DROP TABLE IF EXISTS pg_temp.analysis_salary_upper_comparison;
DROP TABLE IF EXISTS pg_temp.analysis_salary_upper_limits;
DROP TABLE IF EXISTS pg_temp.analysis_salary_upper_quantiles;
DROP TABLE IF EXISTS pg_temp.analysis_salary_upper;

DROP TABLE IF EXISTS pg_temp.analysis_salary_comparison;
DROP TABLE IF EXISTS pg_temp.analysis_salary_limits;
DROP TABLE IF EXISTS pg_temp.analysis_salary_quantiles;

DROP TABLE IF EXISTS pg_temp.analysis_salary;

DROP TABLE IF EXISTS pg_temp.analysis_regions;

DROP TABLE IF EXISTS pg_temp.analysis_vacancies;

CREATE TEMP TABLE analysis_vacancies AS
SELECT
    v.*,
    CASE
        WHEN BTRIM(education) LIKE 'Высшее образование%'
            THEN 'Высшее образование'
        WHEN LOWER(BTRIM(education)) IN (
            'среднее общее',
            'общее образование',
            'среднее общее образование', 
            'основное общее'
        )
            THEN 'Общее образование'
        ELSE COALESCE(
            NULLIF(BTRIM(education), ''),
            'Не указано'
        )
    END AS education_group,
    CASE
        WHEN experience_years IS NULL
            THEN 'Не указано'
        WHEN experience_years < 0
            THEN 'Некорректное значение'
        WHEN experience_years = 0
            THEN '0 лет'
        WHEN experience_years <= 3
            THEN 'Более 0 до 3 лет'
        ELSE 'Свыше 3 лет'
    END AS experience_group,
    COALESCE(
        NULLIF(BTRIM(sphere), ''),
        'Сфера не указана'
    ) AS sphere_group
FROM public.vacancies v
WHERE status = 'Одобрено'
  AND source_deleted = 'false'
  AND visibility = 'Видно всем';

CREATE INDEX ON analysis_vacancies (company_id, vacancy_id);

CREATE INDEX ON analysis_vacancies (region_code);

ANALYZE analysis_vacancies;

CREATE TEMP TABLE analysis_regions AS
WITH name_counts AS (
    SELECT
        region_code,
        BTRIM(region_name) AS region_name,
        COUNT(*) AS records
    FROM analysis_vacancies
    WHERE NULLIF(BTRIM(region_name), '') IS NOT NULL
    GROUP BY region_code, BTRIM(region_name)
)
SELECT DISTINCT ON (region_code)
    region_code,
    region_name
FROM name_counts
ORDER BY region_code, records DESC, region_name;

-- Подготовка зарплат: правило допустимых границ оставлено без изменений.

CREATE TEMP TABLE analysis_salary AS
SELECT
    vacancy_id,
    vacancy_name,
    company_name,
    sphere_group,
    salary_min,
    salary_max,
    url,
    region_code,
    education_group,
    CASE
        WHEN salary_min > 0
         AND (
             salary_max IS NULL
             OR salary_max = 0
             OR salary_max >= salary_min
         )
        THEN salary_min
        ELSE NULL
    END AS salary_lower_for_analysis,
    (
        salary_min > 0
        AND salary_max > 0
        AND salary_min > salary_max
    ) AS reversed_positive_bounds
FROM analysis_vacancies;

ANALYZE analysis_salary;

-- Общие пороги для диагностики. При пустой выборке квантили будут NULL.

CREATE TEMP TABLE analysis_salary_quantiles AS
SELECT
    PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY salary_lower_for_analysis::double precision) AS p01,
    PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY salary_lower_for_analysis::double precision) AS q1,
    PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY salary_lower_for_analysis::double precision) AS median,
    PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY salary_lower_for_analysis::double precision) AS q3,
    PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY salary_lower_for_analysis::double precision) AS p99
FROM analysis_salary;

-- Общие границы нового варианта. Не пересчитываются после отсечения.

CREATE TEMP TABLE analysis_salary_limits AS
SELECT
    5000::numeric AS lower_cutoff,
    q1::numeric AS q1,
    q3::numeric AS q3,
    (q3 - q1)::numeric AS iqr,
    (q3 + 3.0 * (q3 - q1))::numeric AS upper_cutoff
FROM analysis_salary_quantiles;

CREATE TEMP TABLE analysis_salary_comparison AS
SELECT
    s.*,
    CASE
        WHEN s.salary_lower_for_analysis BETWEEN l.lower_cutoff AND l.upper_cutoff
        THEN s.salary_lower_for_analysis
        ELSE NULL
    END AS salary_lower_trimmed,
    s.salary_lower_for_analysis < l.lower_cutoff AS excluded_below_cutoff,
    s.salary_lower_for_analysis > l.upper_cutoff AS excluded_above_cutoff
FROM analysis_salary s
CROSS JOIN analysis_salary_limits l;

ANALYZE analysis_salary_comparison;

-- Подготовка зарплат по верхней границе: допустимой считается salary_max > 0.
-- Нижняя граница должна быть пустой, нулевой или положительной и не больше верхней.

CREATE TEMP TABLE analysis_salary_upper AS
SELECT
    vacancy_id,
    vacancy_name,
    company_name,
    sphere_group,
    salary_min,
    salary_max,
    url,
    region_code,
    education_group,
    CASE
        WHEN salary_max > 0
         AND (
             salary_min IS NULL
             OR salary_min = 0
             OR (salary_min > 0 AND salary_min <= salary_max)
         )
        THEN salary_max
        ELSE NULL
    END AS salary_upper_for_analysis,
    (
        salary_min > 0
        AND salary_max > 0
        AND salary_min > salary_max
    ) AS reversed_positive_bounds
FROM analysis_vacancies;

ANALYZE analysis_salary_upper;

-- Общие пороги для верхней границы. При пустой выборке квантили будут NULL.

CREATE TEMP TABLE analysis_salary_upper_quantiles AS
SELECT
    PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY salary_upper_for_analysis::double precision) AS p01,
    PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY salary_upper_for_analysis::double precision) AS q1,
    PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY salary_upper_for_analysis::double precision) AS median,
    PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY salary_upper_for_analysis::double precision) AS q3,
    PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY salary_upper_for_analysis::double precision) AS p99
FROM analysis_salary_upper;

-- Общие границы для верхней границы. Не пересчитываются после отсечения.

CREATE TEMP TABLE analysis_salary_upper_limits AS
SELECT
    5000::numeric AS lower_cutoff,
    q1::numeric AS q1,
    q3::numeric AS q3,
    (q3 - q1)::numeric AS iqr,
    (q3 + 3.0 * (q3 - q1))::numeric AS upper_cutoff
FROM analysis_salary_upper_quantiles;

CREATE TEMP TABLE analysis_salary_upper_comparison AS
SELECT
    s.*,
    CASE
        WHEN s.salary_upper_for_analysis BETWEEN l.lower_cutoff AND l.upper_cutoff
        THEN s.salary_upper_for_analysis
        ELSE NULL
    END AS salary_upper_trimmed,
    s.salary_upper_for_analysis < l.lower_cutoff AS excluded_below_cutoff,
    s.salary_upper_for_analysis > l.upper_cutoff AS excluded_above_cutoff
FROM analysis_salary_upper s
CROSS JOIN analysis_salary_upper_limits l;

ANALYZE analysis_salary_upper_comparison;


SELECT
    COUNT(*) AS all_records,
    COUNT(*) FILTER (
        WHERE status = 'Одобрено'
          AND source_deleted = 'false'
          AND visibility = 'Видно всем'
    ) AS analysis_records
FROM public.vacancies;


SELECT
    COUNT(*) AS analysis_records,
    COUNT(salary_lower_for_analysis) AS records_used_for_salary,
    COUNT(*) - COUNT(salary_lower_for_analysis) AS records_not_used_for_salary,
    ROUND(100.0 * COUNT(salary_lower_for_analysis) / NULLIF(COUNT(*), 0), 2)
        AS salary_coverage_pct,
    COUNT(*) FILTER (WHERE salary_min IS NULL) AS missing_salary_min,
    COUNT(*) FILTER (WHERE salary_min <= 0) AS nonpositive_salary_min,
    COUNT(*) FILTER (WHERE salary_min > 0 AND salary_max < 0)
        AS positive_min_negative_max,
    COUNT(*) FILTER (WHERE reversed_positive_bounds) AS reversed_positive_bounds
FROM analysis_salary;

-- Записи, использованные в зарплатном анализе по верхней границе.

SELECT
    COUNT(*) AS analysis_records,
    COUNT(salary_upper_for_analysis) AS records_used_for_salary,
    COUNT(*) - COUNT(salary_upper_for_analysis) AS records_not_used_for_salary,
    ROUND(100.0 * COUNT(salary_upper_for_analysis) / NULLIF(COUNT(*), 0), 2)
        AS salary_coverage_pct,
    COUNT(*) FILTER (WHERE salary_max IS NULL) AS missing_salary_max,
    COUNT(*) FILTER (WHERE salary_max <= 0) AS nonpositive_salary_max,
    COUNT(*) FILTER (WHERE salary_max > 0 AND salary_min < 0)
        AS positive_max_negative_min,
    COUNT(*) FILTER (WHERE reversed_positive_bounds) AS reversed_positive_bounds
FROM analysis_salary_upper;

-- 1. ОБЩЕЕ ПО РЕГИОНАМ

WITH regional AS (
    SELECT
        region_code,
        COUNT(*) AS vacancy_records,
        COUNT(DISTINCT NULLIF(BTRIM(company_id), ''))
            AS company_ids,
        SUM(work_places) FILTER (
            WHERE work_places > 0
        ) AS reported_work_places,
        COUNT(*) FILTER (
            WHERE work_places IS NULL OR work_places <= 0
        ) AS records_without_work_places
    FROM analysis_vacancies
    GROUP BY region_code
)
SELECT
    r.region_code,
    COALESCE(n.region_name, 'Регион не указан') AS region_name,
    r.vacancy_records,
    ROUND(
        100.0 * r.vacancy_records
        / NULLIF(SUM(r.vacancy_records) OVER (), 0),
        2
    ) AS share_pct,
    r.company_ids,
    r.reported_work_places,
    r.records_without_work_places
FROM regional r
LEFT JOIN analysis_regions n
    ON r.region_code IS NOT DISTINCT FROM n.region_code
ORDER BY r.vacancy_records DESC;

-- 2. СФЕРЫ ПО ОБЪЯВЛЕНИЯМ ВНУТРИ РЕГИОНА

WITH counts AS (
    SELECT
        region_code,
        sphere_group AS sphere,
        COUNT(*) AS vacancy_records
    FROM analysis_vacancies
    GROUP BY region_code, sphere_group
)
SELECT
    c.region_code,
    COALESCE(n.region_name, 'Регион не указан') AS region_name,
    c.sphere,
    c.vacancy_records,
    ROUND(
        100.0 * c.vacancy_records
        / SUM(c.vacancy_records) OVER (
            PARTITION BY c.region_code
        ),
        2
    ) AS share_in_region_pct,
    DENSE_RANK() OVER (
        PARTITION BY c.region_code
        ORDER BY c.vacancy_records DESC
    ) AS position
FROM counts c
LEFT JOIN analysis_regions n
    ON c.region_code IS NOT DISTINCT FROM n.region_code
ORDER BY region_name, position, c.sphere;

-- 3. СФЕРЫ ПО ЗАЯВЛЕННЫМ РАБОЧИМ МЕСТАМ ВНУТРИ РЕГИОНА

WITH counts AS (
    SELECT
        region_code,
        sphere_group AS sphere,
        COUNT(*) AS vacancy_records,
        COALESCE(
            SUM(work_places) FILTER (WHERE work_places > 0),
            0
        ) AS reported_work_places,
        COUNT(*) FILTER (
            WHERE work_places IS NULL OR work_places <= 0
        ) AS records_without_work_places
    FROM analysis_vacancies
    GROUP BY region_code, sphere_group
)
SELECT
    c.region_code,
    COALESCE(n.region_name, 'Регион не указан') AS region_name,
    c.sphere,
    c.reported_work_places,
    ROUND(
        100.0 * c.reported_work_places
        / NULLIF(
            SUM(c.reported_work_places) OVER (
                PARTITION BY c.region_code
            ),
            0
        ),
        2
    ) AS share_work_places_in_region_pct,
    DENSE_RANK() OVER (
        PARTITION BY c.region_code
        ORDER BY c.reported_work_places DESC
    ) AS position,
    c.vacancy_records,
    c.records_without_work_places
FROM counts c
LEFT JOIN analysis_regions n
    ON c.region_code IS NOT DISTINCT FROM n.region_code
ORDER BY region_name, position, c.sphere;

-- 4. ОБРАЗОВАНИЕ ПО РЕГИОНАМ

WITH counts AS (
    SELECT
        region_code,
        education_group,
        COUNT(*) AS vacancy_records
    FROM analysis_vacancies
    GROUP BY region_code, education_group
)
SELECT
    c.region_code,
    COALESCE(n.region_name, 'Регион не указан') AS region_name,
    c.education_group,
    c.vacancy_records,
    ROUND(
        100.0 * c.vacancy_records
        / SUM(c.vacancy_records) OVER (
            PARTITION BY c.region_code
        ),
        2
    ) AS share_in_region_pct
FROM counts c
LEFT JOIN analysis_regions n
    ON c.region_code IS NOT DISTINCT FROM n.region_code
ORDER BY region_name, c.vacancy_records DESC;

-- 5. ОПЫТ ВНУТРИ ГРУПП ОБРАЗОВАНИЯ

WITH counts AS (
    SELECT
        education_group,
        experience_group,
        COUNT(*) AS vacancy_records
    FROM analysis_vacancies
    GROUP BY education_group, experience_group
)
SELECT
    education_group,
    experience_group,
    vacancy_records,
    ROUND(
        100.0 * vacancy_records
        / SUM(vacancy_records) OVER (
            PARTITION BY education_group
        ),
        2
    ) AS share_within_education_pct
FROM counts
ORDER BY
    education_group,
    CASE experience_group
        WHEN '0 лет' THEN 1
        WHEN 'Более 0 до 3 лет' THEN 2
        WHEN 'Свыше 3 лет' THEN 3
        WHEN 'Не указано' THEN 4
        ELSE 5
    END;

-- 6 ЗАРПЛАТЫ ПО РЕГИОНАМ: ГРЯЗНЫЙ И ЧИСТЫЙ ВАРИАНТ

WITH stats AS (
    SELECT
        region_code,
        COUNT(*) AS vacancy_records,
        COUNT(salary_lower_for_analysis) AS records_original,
        COUNT(salary_lower_trimmed) AS records_trimmed,
        COUNT(*) FILTER (WHERE excluded_below_cutoff) AS excluded_below_cutoff,
        COUNT(*) FILTER (WHERE excluded_above_cutoff) AS excluded_above_cutoff,
        COUNT(*) FILTER (WHERE salary_lower_for_analysis IS NOT NULL
                           AND salary_lower_trimmed IS NULL) AS excluded_total,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_lower_for_analysis::double precision
        ) AS median_original,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_lower_trimmed::double precision
        ) AS median_trimmed
    FROM analysis_salary_comparison
    GROUP BY region_code
)
SELECT
    a.region_code,
    COALESCE(n.region_name, 'Регион не указан') AS region_name,
    a.vacancy_records,
    a.records_original,
    a.records_trimmed,
    a.excluded_below_cutoff,
    a.excluded_above_cutoff,
    a.excluded_total,
    ROUND(100.0 * a.excluded_total / NULLIF(a.records_original, 0), 2) AS excluded_pct_of_original,
    ROUND(100.0 * a.records_original / NULLIF(a.vacancy_records, 0), 2) AS original_coverage_pct,
    ROUND(100.0 * a.records_trimmed / NULLIF(a.vacancy_records, 0), 2) AS trimmed_coverage_pct,
    ROUND(a.median_original::numeric, 2) AS median_salary_lower_original,
    ROUND(a.median_trimmed::numeric, 2) AS median_salary_lower_trimmed,
    ROUND((a.median_trimmed - a.median_original)::numeric, 2) AS median_change,
    ROUND((100.0 * (a.median_trimmed - a.median_original)
        / NULLIF(a.median_original, 0))::numeric, 2) AS median_change_pct,
    l.lower_cutoff,
    l.upper_cutoff
FROM stats a
CROSS JOIN analysis_salary_limits l
LEFT JOIN analysis_regions n
  ON a.region_code IS NOT DISTINCT FROM n.region_code
ORDER BY a.median_original DESC NULLS LAST, a.region_code;

-- 7 ЗАРПЛАТЫ ПО ОБРАЗОВАНИЮ: ГРЯЗНЫЙ И ЧИСТЫЙ ВАРИАНТ

WITH stats AS (
    SELECT
        education_group,
        COUNT(*) AS vacancy_records,
        COUNT(salary_lower_for_analysis) AS records_original,
        COUNT(salary_lower_trimmed) AS records_trimmed,
        COUNT(*) FILTER (WHERE excluded_below_cutoff) AS excluded_below_cutoff,
        COUNT(*) FILTER (WHERE excluded_above_cutoff) AS excluded_above_cutoff,
        COUNT(*) FILTER (WHERE salary_lower_for_analysis IS NOT NULL
                           AND salary_lower_trimmed IS NULL) AS excluded_total,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_lower_for_analysis::double precision
        ) AS median_original,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_lower_trimmed::double precision
        ) AS median_trimmed
    FROM analysis_salary_comparison
    GROUP BY education_group
)
SELECT
    a.education_group,
    a.vacancy_records,
    a.records_original,
    a.records_trimmed,
    a.excluded_below_cutoff,
    a.excluded_above_cutoff,
    a.excluded_total,
    ROUND(100.0 * a.excluded_total / NULLIF(a.records_original, 0), 2) AS excluded_pct_of_original,
    ROUND(100.0 * a.records_original / NULLIF(a.vacancy_records, 0), 2) AS original_coverage_pct,
    ROUND(100.0 * a.records_trimmed / NULLIF(a.vacancy_records, 0), 2) AS trimmed_coverage_pct,
    ROUND(a.median_original::numeric, 2) AS median_salary_lower_original,
    ROUND(a.median_trimmed::numeric, 2) AS median_salary_lower_trimmed,
    ROUND((a.median_trimmed - a.median_original)::numeric, 2) AS median_change,
    ROUND((100.0 * (a.median_trimmed - a.median_original)
        / NULLIF(a.median_original, 0))::numeric, 2) AS median_change_pct,
    l.lower_cutoff,
    l.upper_cutoff
FROM stats a
CROSS JOIN analysis_salary_limits l
ORDER BY a.median_original DESC NULLS LAST, a.education_group;

-- 8 ЗАРПЛАТЫ ПО РЕГИОНАМ (ВЕРХНЯЯ ГРАНИЦА): ГРЯЗНЫЙ И ЧИСТЫЙ ВАРИАНТ

WITH stats AS (
    SELECT
        region_code,
        COUNT(*) AS vacancy_records,
        COUNT(salary_upper_for_analysis) AS records_original,
        COUNT(salary_upper_trimmed) AS records_trimmed,
        COUNT(*) FILTER (WHERE excluded_below_cutoff) AS excluded_below_cutoff,
        COUNT(*) FILTER (WHERE excluded_above_cutoff) AS excluded_above_cutoff,
        COUNT(*) FILTER (WHERE salary_upper_for_analysis IS NOT NULL
                           AND salary_upper_trimmed IS NULL) AS excluded_total,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_upper_for_analysis::double precision
        ) AS median_original,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_upper_trimmed::double precision
        ) AS median_trimmed
    FROM analysis_salary_upper_comparison
    GROUP BY region_code
)
SELECT
    a.region_code,
    COALESCE(n.region_name, 'Регион не указан') AS region_name,
    a.vacancy_records,
    a.records_original,
    a.records_trimmed,
    a.excluded_below_cutoff,
    a.excluded_above_cutoff,
    a.excluded_total,
    ROUND(100.0 * a.excluded_total / NULLIF(a.records_original, 0), 2) AS excluded_pct_of_original,
    ROUND(100.0 * a.records_original / NULLIF(a.vacancy_records, 0), 2) AS original_coverage_pct,
    ROUND(100.0 * a.records_trimmed / NULLIF(a.vacancy_records, 0), 2) AS trimmed_coverage_pct,
    ROUND(a.median_original::numeric, 2) AS median_salary_upper_original,
    ROUND(a.median_trimmed::numeric, 2) AS median_salary_upper_trimmed,
    ROUND((a.median_trimmed - a.median_original)::numeric, 2) AS median_change,
    ROUND((100.0 * (a.median_trimmed - a.median_original)
        / NULLIF(a.median_original, 0))::numeric, 2) AS median_change_pct,
    l.lower_cutoff,
    l.upper_cutoff
FROM stats a
CROSS JOIN analysis_salary_upper_limits l
LEFT JOIN analysis_regions n
  ON a.region_code IS NOT DISTINCT FROM n.region_code
ORDER BY a.median_original DESC NULLS LAST, a.region_code;

-- 9 ЗАРПЛАТЫ ПО ОБРАЗОВАНИЮ (ВЕРХНЯЯ ГРАНИЦА): ГРЯЗНЫЙ И ЧИСТЫЙ ВАРИАНТ

WITH stats AS (
    SELECT
        education_group,
        COUNT(*) AS vacancy_records,
        COUNT(salary_upper_for_analysis) AS records_original,
        COUNT(salary_upper_trimmed) AS records_trimmed,
        COUNT(*) FILTER (WHERE excluded_below_cutoff) AS excluded_below_cutoff,
        COUNT(*) FILTER (WHERE excluded_above_cutoff) AS excluded_above_cutoff,
        COUNT(*) FILTER (WHERE salary_upper_for_analysis IS NOT NULL
                           AND salary_upper_trimmed IS NULL) AS excluded_total,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_upper_for_analysis::double precision
        ) AS median_original,
        PERCENTILE_CONT(0.5) WITHIN GROUP (
            ORDER BY salary_upper_trimmed::double precision
        ) AS median_trimmed
    FROM analysis_salary_upper_comparison
    GROUP BY education_group
)
SELECT
    a.education_group,
    a.vacancy_records,
    a.records_original,
    a.records_trimmed,
    a.excluded_below_cutoff,
    a.excluded_above_cutoff,
    a.excluded_total,
    ROUND(100.0 * a.excluded_total / NULLIF(a.records_original, 0), 2) AS excluded_pct_of_original,
    ROUND(100.0 * a.records_original / NULLIF(a.vacancy_records, 0), 2) AS original_coverage_pct,
    ROUND(100.0 * a.records_trimmed / NULLIF(a.vacancy_records, 0), 2) AS trimmed_coverage_pct,
    ROUND(a.median_original::numeric, 2) AS median_salary_upper_original,
    ROUND(a.median_trimmed::numeric, 2) AS median_salary_upper_trimmed,
    ROUND((a.median_trimmed - a.median_original)::numeric, 2) AS median_change,
    ROUND((100.0 * (a.median_trimmed - a.median_original)
        / NULLIF(a.median_original, 0))::numeric, 2) AS median_change_pct,
    l.lower_cutoff,
    l.upper_cutoff
FROM stats a
CROSS JOIN analysis_salary_upper_limits l
ORDER BY a.median_original DESC NULLS LAST, a.education_group;