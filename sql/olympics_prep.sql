/* =============================================================================
   Olympic History EDA — SQL data preparation and analysis
   Author : Jen McDaniel
   Engine : MySQL 8.0+ (also tested on MariaDB 10.11)

   What this script does
   ---------------------
   1. Loads the three raw Kaggle files into staging tables, converting the
      dataset's "NA" text to real NULLs as it loads.
   2. Fixes the reference data: the missing Singapore code, and one standard
      NOC code for each host country.
   3. Builds one analysis table (olympics_1988_2016) that tags every athlete
      entry with its home region and the host country of its Games.
   4. Runs the analysis queries behind the report: medal table, top nations
      per sport, and the host-nation effect.

   How to run (from the project root, so the relative paths resolve)
   ------------------------------------------------------------------
       mysql --local-infile=1 -u root -p < sql/olympics_prep.sql

   In MySQL Workbench, replace the relative paths in Section 1 with the full
   path to data/raw/ on your machine, and enable local_infile on the server:
       SET GLOBAL local_infile = 1;
   ========================================================================== */

DROP DATABASE IF EXISTS olympics;
CREATE DATABASE olympics;
USE olympics;


/* -----------------------------------------------------------------------------
   SECTION 1 — Load the raw files

   Why the @variables: the Kaggle file writes missing values as the text "NA".
   Loading "NA" straight into an INT column gives a silent 0 (or an error in
   strict mode), so 0-year-old athletes would appear in the averages. Reading
   each nullable field into a variable first lets NULLIF() turn "NA" into a
   true NULL.

   Why TRIM(... '\r'): Windows-saved CSVs end each line with \r\n. If the
   loader only splits on \n, a hidden \r stays stuck to the last column
   (Medal). That is exactly what made 'None\r' != 'None' in the first
   version of this project, so this trim prevents it.
   -------------------------------------------------------------------------- */

CREATE TABLE athlete_events (
    athlete_id  INT          NOT NULL,
    name        VARCHAR(255) NOT NULL,
    gender      CHAR(1)      NOT NULL,          -- 'M' or 'F'
    age         TINYINT UNSIGNED,
    height_cm   SMALLINT UNSIGNED,
    weight_kg   DECIMAL(5,1),
    team        VARCHAR(100) NOT NULL,
    noc         CHAR(3)      NOT NULL,          -- National Olympic Committee code
    games       VARCHAR(20)  NOT NULL,          -- e.g. '1992 Summer'
    year        SMALLINT     NOT NULL,
    season      VARCHAR(6)   NOT NULL,          -- 'Summer' or 'Winter'
    city        VARCHAR(50)  NOT NULL,
    sport       VARCHAR(50)  NOT NULL,
    event       VARCHAR(150) NOT NULL,
    medal       VARCHAR(6)                      -- Gold / Silver / Bronze / NULL
);

LOAD DATA LOCAL INFILE 'data/raw/athlete_events.csv'
INTO TABLE athlete_events
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\n'
IGNORE 1 LINES
(athlete_id, name, gender, @age, @height, @weight, team, noc,
 games, year, season, city, sport, event, @medal)
SET age       = NULLIF(@age, 'NA'),
    height_cm = NULLIF(@height, 'NA'),
    weight_kg = NULLIF(@weight, 'NA'),
    medal     = NULLIF(TRIM(TRAILING '\r' FROM @medal), 'NA');


CREATE TABLE noc_regions (
    noc     CHAR(3)      NOT NULL PRIMARY KEY,  -- the PK also acts as the unique index
    region  VARCHAR(100),
    notes   VARCHAR(100)
);

-- This copy of noc_regions.csv uses old Mac-style line endings (\r only).
-- If yours was re-saved on Windows, change the terminator to '\r\n'.
LOAD DATA LOCAL INFILE 'data/raw/noc_regions.csv'
INTO TABLE noc_regions
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\r'
IGNORE 1 LINES
(noc, region, @notes)
SET notes = NULLIF(@notes, '');


CREATE TABLE olympic_hosts (
    game_slug        VARCHAR(50)  NOT NULL,
    game_end_date    DATETIME,
    game_start_date  DATETIME,
    game_location    VARCHAR(100) NOT NULL,     -- host country, as written by this source
    game_name        VARCHAR(100) NOT NULL,
    game_season      VARCHAR(6)   NOT NULL,
    game_year        SMALLINT     NOT NULL,
    PRIMARY KEY (game_year, game_season)        -- one Summer and one Winter per year at most
);

-- Dates arrive as ISO-8601 text ('2016-08-21T21:00:00Z'); STR_TO_DATE makes
-- them real DATETIMEs so durations and date filters work later.
LOAD DATA LOCAL INFILE 'data/raw/olympic_hosts.csv'
INTO TABLE olympic_hosts
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\n'
IGNORE 1 LINES
(game_slug, @end_date, @start_date, game_location, game_name, game_season, @yr)
SET game_end_date   = STR_TO_DATE(@end_date,   '%Y-%m-%dT%H:%i:%sZ'),
    game_start_date = STR_TO_DATE(@start_date, '%Y-%m-%dT%H:%i:%sZ'),
    game_year       = TRIM(TRAILING '\r' FROM @yr);

-- Sanity check: these should be 271116, 230 and 53.
SELECT 'athlete_events' AS table_name, COUNT(*) AS row_count FROM athlete_events
UNION ALL SELECT 'noc_regions',   COUNT(*) FROM noc_regions
UNION ALL SELECT 'olympic_hosts', COUNT(*) FROM olympic_hosts;


/* -----------------------------------------------------------------------------
   SECTION 2 — Fix the reference data
   -------------------------------------------------------------------------- */

-- 2a. Which athlete NOC codes have no match in noc_regions?
SELECT DISTINCT ae.noc
FROM athlete_events AS ae
LEFT JOIN noc_regions AS nr ON nr.noc = ae.noc
WHERE nr.noc IS NULL;
-- Result: SGP. Singapore is listed under its old code, SIN.
-- The IOC has used SGP since 2016, so the lookup gets the current code.
UPDATE noc_regions SET noc = 'SGP' WHERE noc = 'SIN';

-- 2b. The source lumps the Soviet-era teams in with modern Russia. Give them
--     their own region names so they are not counted as one country.
UPDATE noc_regions SET region = 'USSR',         notes = 'Soviet Union, 1952-1988' WHERE noc = 'URS';
UPDATE noc_regions SET region = 'Unified Team', notes = 'Former Soviet republics, 1992' WHERE noc = 'EUN';

-- 2c. Map each host country to exactly ONE NOC code.
--     The first version joined game_location to region, and that join was
--     ambiguous: 'China' matches CHN and HKG, 'Australia' matches AUS and ANZ,
--     'Canada' matches CAN and NFL, 'Greece' matches GRE and CRT, and some
--     hosts ('United States', 'Great Britain', 'Russian Federation') matched
--     nothing. MySQL silently picks one row when a join is ambiguous, so the
--     host tag could be wrong. An explicit lookup table removes the guesswork.
CREATE TABLE host_country_noc (
    game_location VARCHAR(100) NOT NULL PRIMARY KEY,
    host_noc      CHAR(3)      NOT NULL
);

INSERT INTO host_country_noc (game_location, host_noc) VALUES
    ('Australia', 'AUS'), ('Brazil', 'BRA'),      ('Canada', 'CAN'),
    ('China', 'CHN'),     ('France', 'FRA'),      ('Great Britain', 'GBR'),
    ('Greece', 'GRE'),    ('Italy', 'ITA'),       ('Japan', 'JPN'),
    ('Norway', 'NOR'),    ('Republic of Korea', 'KOR'),
    ('Russian Federation', 'RUS'), ('Spain', 'ESP'), ('United States', 'USA');

-- Every host Games in the study window should now have a host NOC (expect 0 rows).
SELECT h.game_name
FROM olympic_hosts AS h
LEFT JOIN host_country_noc AS m ON m.game_location = h.game_location
WHERE h.game_year BETWEEN 1988 AND 2016
  AND m.host_noc IS NULL;


/* -----------------------------------------------------------------------------
   SECTION 3 — Build the analysis table (1988–2016)

   Why 1988–2016: 1988 is the first Games where professional athletes could
   compete (each sport's international federation sets its own eligibility
   rules), so results from 1988 on compare like with like. It is also the
   first Games after the 1980/1984 boycotts. 2016 is the last year in the
   athlete data. The window covers both Summer and Winter Games.

   One CREATE TABLE ... AS SELECT with JOINs replaces the earlier steps
   (copy the table, add NULL columns, ALTER the types, then run three UPDATE
   passes). It is shorter, and every row gets its values in a single pass.
   -------------------------------------------------------------------------- */

CREATE TABLE olympics_1988_2016 AS
SELECT
    ae.*,
    home.region      AS home_region,       -- the athlete's country/region
    hm.host_noc      AS host_noc,          -- NOC of the country hosting that Games
    host.region      AS host_region,
    (ae.noc = hm.host_noc) AS is_home_team -- 1 if competing at a home Games
FROM athlete_events      AS ae
JOIN olympic_hosts       AS h    ON h.game_year = ae.year AND h.game_season = ae.season
JOIN host_country_noc    AS hm   ON hm.game_location = h.game_location
LEFT JOIN noc_regions    AS home ON home.noc = ae.noc
LEFT JOIN noc_regions    AS host ON host.noc = hm.host_noc
WHERE ae.year BETWEEN 1988 AND 2016;

-- Expect 136,892 rows and 67,995 unique athletes, matching the pandas filter.
SELECT COUNT(*) AS entries, COUNT(DISTINCT athlete_id) AS athletes
FROM olympics_1988_2016;


/* -----------------------------------------------------------------------------
   SECTION 4 — Analysis queries

   Counting medals: the raw data has one row per ATHLETE. A basketball gold
   is 12 rows, one per player. That is the right count for athlete-level
   questions, but it inflates team sports in a country medal table. The
   event_medals view counts medals the way official tables do:
     - team events:       one medal per nation per event and color
     - individual events: one medal per athlete, so a same-nation tie
                          (e.g. two USA golds in the 2000 50m freestyle)
                          counts as two medals
   An event is "individual" when its smallest medal-winning group is a single
   athlete. Known exception: in 1992 men's table tennis doubles, both bronzes
   went to Korean pairs, and this counts them as one medal.
   -------------------------------------------------------------------------- */

CREATE OR REPLACE VIEW event_medals AS
WITH medal_groups AS (          -- how many athletes share each nation's medal
    SELECT games, event, noc, medal, COUNT(*) AS group_size
    FROM olympics_1988_2016
    WHERE medal IS NOT NULL
    GROUP BY games, event, noc, medal
),
event_type AS (                 -- smallest group of 1 = individual event
    SELECT games, event, MIN(group_size) = 1 AS is_individual
    FROM medal_groups
    GROUP BY games, event
)
-- Individual events: every athlete row is its own medal
SELECT o.games, o.year, o.season, o.sport, o.event, o.noc, o.medal, o.host_noc, o.is_home_team
FROM olympics_1988_2016 AS o
JOIN event_type AS t ON t.games = o.games AND t.event = o.event
WHERE o.medal IS NOT NULL AND t.is_individual = 1
UNION ALL
-- Team events: one row per nation, event and medal color
SELECT DISTINCT o.games, o.year, o.season, o.sport, o.event, o.noc, o.medal, o.host_noc, o.is_home_team
FROM olympics_1988_2016 AS o
JOIN event_type AS t ON t.games = o.games AND t.event = o.event
WHERE o.medal IS NOT NULL AND t.is_individual = 0;

-- Expect 8,869 medals: 8,862 one-per-nation + 7 same-nation ties.
SELECT COUNT(*) AS event_medals FROM event_medals;


-- 4a. Medal table, 1988–2016: the top 20 NOCs by event medals.
SELECT
    noc,
    SUM(medal = 'Gold')   AS gold,     -- a boolean sums as 1/0 in MySQL
    SUM(medal = 'Silver') AS silver,
    SUM(medal = 'Bronze') AS bronze,
    COUNT(*)              AS total
FROM event_medals
GROUP BY noc
ORDER BY total DESC, gold DESC
LIMIT 20;


-- 4b. Top 5 nations in each of the 20 sports with the most events.
--     A window function ranks the nations inside each sport in one pass.
WITH top_sports AS (
    SELECT sport, COUNT(DISTINCT event) AS n_events
    FROM olympics_1988_2016
    GROUP BY sport
    ORDER BY n_events DESC
    LIMIT 20
),
sport_medals AS (
    SELECT em.sport, em.noc, COUNT(*) AS medals
    FROM event_medals AS em
    JOIN top_sports   AS ts ON ts.sport = em.sport
    GROUP BY em.sport, em.noc
),
ranked AS (
    SELECT sport, noc, medals,
           RANK() OVER (PARTITION BY sport ORDER BY medals DESC) AS rnk
    FROM sport_medals
)
SELECT sport, rnk, noc, medals
FROM ranked
WHERE rnk <= 5
ORDER BY sport, rnk;


-- 4c. Host-nation effect.
--     Raw medal counts grow over time as events are added, so this compares
--     SHARE of all medals awarded: the host's share at its home Games versus
--     its average share at the other Games of the same season (1988–2016).
WITH share AS (
    SELECT games, year, season, noc,
           COUNT(*) / SUM(COUNT(*)) OVER (PARTITION BY games) AS medal_share
    FROM event_medals
    GROUP BY games, year, season, noc
),
hosts AS (
    SELECT DISTINCT games, year, season, host_noc
    FROM olympics_1988_2016
)
SELECT
    h.games,
    h.host_noc,
    ROUND(100 * home.medal_share, 2)      AS home_share_pct,
    ROUND(100 * AVG(away.medal_share), 2) AS away_share_pct,
    ROUND(home.medal_share / AVG(away.medal_share), 2) AS home_multiplier
FROM hosts AS h
JOIN share AS home ON home.games = h.games AND home.noc = h.host_noc
JOIN share AS away ON away.noc   = h.host_noc
                  AND away.season = h.season
                  AND away.games <> h.games
GROUP BY h.games, h.host_noc, home.medal_share
ORDER BY h.games;


/* -----------------------------------------------------------------------------
   SECTION 5 — Export for Python and Tableau (optional)
   The notebook rebuilds the same table from the raw files, so this is only
   needed to hand a SQL-built file to Tableau. Remember that INTO OUTFILE
   writes no header row and can only write to the server's secure_file_priv
   folder:  SHOW VARIABLES LIKE 'secure_file_priv';
   -------------------------------------------------------------------------- */
-- SELECT * FROM olympics_1988_2016
-- INTO OUTFILE '/path/from/secure_file_priv/olympics_1988_2016.csv'
-- FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
-- LINES TERMINATED BY '\n';
