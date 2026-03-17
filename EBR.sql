-- ============================================================
-- EBR (Edition-Based Redefinition) Demo
-- Schema : AppSys19
-- Container: XEPDB1
--
-- Execution order:
--   1. Run the DBA block (lines marked "-- [DBA]")
--   2. Run the remaining blocks as AppSys19 (or with CURRENT_SCHEMA set)
-- ============================================================


-- ============================================================
-- [DBA] STEP 0: Cleanup / Reset — run this to start over
-- Connect as SYS or SYSTEM before running this block.
-- CURRENT_SCHEMA must NOT be AppSys19 here — DBA views like
-- v$session / dba_editions / dba_tables resolve via the DBA's
-- own schema context, not AppSys19's.
-- ============================================================
ALTER SESSION SET CONTAINER = XEPDB1;

SET SERVEROUTPUT ON;

DECLARE
    v_count    NUMBER;
    v_attempts NUMBER;
BEGIN
    -- 1. Forcefully reset default edition to ORA$BASE
    BEGIN
        EXECUTE IMMEDIATE 'ALTER DATABASE DEFAULT EDITION = ORA$BASE';
        DBMS_OUTPUT.PUT_LINE('Default edition reset to ORA$BASE.');
    EXCEPTION
        WHEN OTHERS THEN
            IF SQLCODE != -38805 THEN RAISE; END IF;
    END;

    -- 2. Kill every session currently on edition V2
    --    V$SESSION has no EDITION_NAME column in Oracle XE — use
    --    SESSION_EDITION_ID joined to ALL_OBJECTS instead.
    FOR s IN (
        SELECT s.sid, s.serial#
        FROM   v$session   s
        JOIN   all_objects ao ON ao.object_id = s.session_edition_id
        WHERE  s.username IS NOT NULL
        AND    s.sid      <> SYS_CONTEXT('USERENV', 'SID')
        AND    ao.object_name = 'V2'
    )
    LOOP
        BEGIN
            EXECUTE IMMEDIATE
                'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ''' IMMEDIATE';
            DBMS_OUTPUT.PUT_LINE('Killed session ' || s.sid || ',' || s.serial# || ' (V2).');
        EXCEPTION
            WHEN OTHERS THEN
                DBMS_OUTPUT.PUT_LINE('Could not kill ' || s.sid || ': ' || SQLERRM);
        END;
    END LOOP;

    -- 3. Wait until all V2 sessions are fully gone (max 30 s)
    --    KILL SESSION IMMEDIATE is async; sessions linger as status='KILLED'
    v_attempts := 0;
    LOOP
        SELECT COUNT(*) INTO v_count
        FROM   v$session   s
        JOIN   all_objects ao ON ao.object_id = s.session_edition_id
        WHERE  ao.object_name = 'V2';

        EXIT WHEN v_count = 0;

        IF v_attempts >= 30 THEN
            FOR r IN (
                SELECT s.sid, s.serial#, s.username, s.program
                FROM   v$session   s
                JOIN   all_objects ao ON ao.object_id = s.session_edition_id
                WHERE  ao.object_name = 'V2'
            ) LOOP
                DBMS_OUTPUT.PUT_LINE('Blocking: sid=' || r.sid || ' user=' ||
                                     r.username || ' prog=' || r.program);
            END LOOP;
            RAISE_APPLICATION_ERROR(-20001,
                'Timed out: ' || v_count || ' V2 session(s) still active.');
        END IF;

        DBMS_SESSION.SLEEP(1);
        v_attempts := v_attempts + 1;
        DBMS_OUTPUT.PUT_LINE('Waiting for V2 sessions... attempt ' || v_attempts);
    END LOOP;

    -- 4. Drop the edition (CASCADE removes all editioned objects inside it)
    FOR r IN (SELECT 1 FROM dba_editions WHERE edition_name = 'V2')
    LOOP
        EXECUTE IMMEDIATE 'DROP EDITION v2 CASCADE';
        DBMS_OUTPUT.PUT_LINE('Edition V2 dropped.');
    END LOOP;

    -- 5. Drop the physical table
    FOR r IN (SELECT 1 FROM dba_tables
              WHERE owner      = 'APPSYS19'
              AND   table_name = 'EMPLOYEES_TAB')
    LOOP
        EXECUTE IMMEDIATE 'DROP TABLE AppSys19.employees_tab CASCADE CONSTRAINTS PURGE';
        DBMS_OUTPUT.PUT_LINE('Table EMPLOYEES_TAB dropped.');
    END LOOP;

    DBMS_OUTPUT.PUT_LINE('Reset complete. Safe to run from Step 1.');
EXCEPTION
    WHEN OTHERS THEN
        DBMS_OUTPUT.PUT_LINE('Reset failed: ' || SQLERRM);
        RAISE;
END;
/

-- ============================================================
-- [DBA] STEP 1: Bootstrap — enable editions for the user
-- ============================================================
ALTER SESSION SET CONTAINER = XEPDB1;

ALTER USER AppSys19 ENABLE EDITIONS;

CREATE EDITION v2 AS CHILD OF ORA$BASE;

-- Grant USE on the new edition to the application user.
-- Without this, AppSys19 gets ORA-38802 when switching to v2.
GRANT USE ON EDITION v2 TO AppSys19;


-- ============================================================
-- STEP 2: ORA$BASE — create physical table + editioning view
-- ============================================================
ALTER SESSION SET EDITION        = ORA$BASE;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;

-- Physical (non-editioned) table — shared across all editions
CREATE TABLE employees_tab (
    emp_id     NUMBER          PRIMARY KEY,
    first_name VARCHAR2(50),
    last_name  VARCHAR2(50)
);

-- Editioning view — this is what application code queries.
-- ORA$BASE exposes only the original three columns.
CREATE OR REPLACE EDITIONING VIEW employees AS
    SELECT emp_id, first_name, last_name
    FROM   employees_tab;

COMMIT;


-- ============================================================
-- STEP 3: v2 — add column, redefine view, create triggers
-- ============================================================
ALTER SESSION SET EDITION        = v2;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;

-- New column (nullable so ORA$BASE inserts keep working)
ALTER TABLE employees_tab ADD (full_name VARCHAR2(101));

-- v2 editioning view exposes the new column
CREATE OR REPLACE EDITIONING VIEW employees AS
    SELECT emp_id, first_name, last_name, full_name
    FROM   employees_tab;

-- Forward crossedition trigger
-- Fires in ALL editions on INSERT/UPDATE so that full_name
-- stays populated regardless of which edition writes the row.
CREATE OR REPLACE TRIGGER emp_fwd_cet
    BEFORE INSERT OR UPDATE ON employees_tab
    FOR EACH ROW
    FORWARD CROSSEDITION
BEGIN
    :NEW.full_name := :NEW.first_name || ' ' || :NEW.last_name;
END;
/

-- Reverse crossedition trigger
-- Fires in v2 when full_name is the source of truth (a v2 client
-- inserted/updated using full_name only) so that ORA$BASE sessions
-- still see correct first_name / last_name values.
--
-- Guard is required: without it, SUBSTR(NULL,...) silently sets
-- first_name and last_name to NULL on every INSERT that supplies
-- those columns directly (the common ORA$BASE insert pattern).
CREATE OR REPLACE TRIGGER emp_rev_cet
    BEFORE INSERT OR UPDATE ON employees_tab
    FOR EACH ROW
    REVERSE CROSSEDITION
BEGIN
    IF  :NEW.full_name  IS NOT NULL
    AND :NEW.first_name IS NULL
    AND :NEW.last_name  IS NULL
    THEN
        :NEW.first_name := SUBSTR(:NEW.full_name, 1, INSTR(:NEW.full_name, ' ') - 1);
        :NEW.last_name  := SUBSTR(:NEW.full_name, INSTR(:NEW.full_name, ' ') + 1);
    END IF;
END;
/


-- ============================================================
-- STEP 4: Backfill — propagate full_name onto pre-existing rows
-- The forward trigger fires for each row and derives full_name.
-- For large tables replace with DBMS_PARALLEL_EXECUTE.
-- ============================================================
ALTER SESSION SET EDITION        = v2;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;

UPDATE employees_tab SET first_name = first_name;
COMMIT;


-- ============================================================
-- STEP 5: Seed data (simulates ORA$BASE / legacy app inserts)
-- Forward trigger fires on each INSERT → full_name auto-set.
-- ============================================================
ALTER SESSION SET EDITION        = ORA$BASE;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;

INSERT INTO employees_tab (emp_id, first_name, last_name) VALUES (101, 'John',   'Doe');
INSERT INTO employees_tab (emp_id, first_name, last_name) VALUES (102, 'Jane',   'Smith');
INSERT INTO employees_tab (emp_id, first_name, last_name) VALUES (103, 'Peter',  'Jones');
INSERT INTO employees_tab (emp_id, first_name, last_name) VALUES (104, 'Alice',  'Williams');
INSERT INTO employees_tab (emp_id, first_name, last_name) VALUES (105, 'Robert', 'Brown');
COMMIT;


-- ============================================================
-- STEP 6: Verify — query the view from both editions
-- ============================================================

-- ORA$BASE: sees emp_id, first_name, last_name (no full_name)
ALTER SESSION SET EDITION        = ORA$BASE;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;
SELECT emp_id, first_name, last_name FROM employees;

-- v2: sees all four columns
ALTER SESSION SET EDITION        = v2;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;
SELECT emp_id, first_name, last_name, full_name FROM employees;

-- Physical table: confirm full_name was populated by the trigger
SELECT emp_id, first_name, last_name, full_name FROM employees_tab;


-- ============================================================
-- STEP 7: v2 editioned package
-- Packages, procedures, and functions are editioned by default.
-- Each edition carries its own compiled version of the same object.
-- ============================================================
ALTER SESSION SET EDITION        = v2;
ALTER SESSION SET CURRENT_SCHEMA = AppSys19;

CREATE OR REPLACE PACKAGE emp_pkg AS
    PROCEDURE get_employee(p_id IN NUMBER);
END emp_pkg;
/

CREATE OR REPLACE PACKAGE BODY emp_pkg AS
    PROCEDURE get_employee(p_id IN NUMBER) IS
        v_rec employees%ROWTYPE;
    BEGIN
        SELECT * INTO v_rec FROM employees WHERE emp_id = p_id;
        DBMS_OUTPUT.PUT_LINE('Employee: ' || v_rec.full_name);
    END get_employee;
END emp_pkg;
/

-- Smoke-test
BEGIN
    emp_pkg.get_employee(101);
END;
/


-- ============================================================
-- [DBA] STEP 8: Promote v2 to the database default edition
-- !! Connect as SYS or SYSTEM before running this !!
-- Run only after all ORA$BASE consumers are fully retired.
-- New sessions will use v2 automatically after this point.
-- ============================================================
ALTER SESSION SET CONTAINER = XEPDB1;
ALTER DATABASE DEFAULT EDITION = v2;


-- ============================================================
-- DIAGNOSTICS: Inspect editions and editioned objects
-- Run these from any session (DBA or AppSys19)
-- ============================================================

-- 1. All editions in the database and the lineage
SELECT edition_name, parent_edition_name
FROM   dba_editions
ORDER  BY edition_name;

-- 2. What is the current session's active edition?
SELECT SYS_CONTEXT('USERENV', 'SESSION_EDITION_NAME') AS current_edition
FROM   dual;

-- 3. What is the database default edition?
SELECT property_value AS default_edition
FROM   database_properties
WHERE  property_name = 'DEFAULT_EDITION';

-- 4. All editioned objects across ALL editions (AE = All Editions)
--    Shows each object version per edition — the key EBR view.
SELECT edition_name, object_type, object_name, status
FROM   dba_objects_ae
WHERE  owner       = 'APPSYS19'
ORDER  BY object_name, edition_name;

-- 5. Which users have editions enabled?
SELECT username, editions_enabled
FROM   dba_users
WHERE  editions_enabled = 'Y';

-- 6. Edition USE privileges granted
--    dba_edition_obj_priv does not exist in Oracle XE;
--    USE ON EDITION is an object privilege stored in dba_tab_privs.
SELECT grantee, privilege, table_name AS edition_name
FROM   dba_tab_privs
WHERE  type = 'EDITION'
ORDER  BY grantee, table_name;
