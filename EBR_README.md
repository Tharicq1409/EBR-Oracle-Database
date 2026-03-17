# Edition-Based Redefinition (EBR) — Oracle Demo

## What is EBR?

**Edition-Based Redefinition (EBR)** is an Oracle feature that lets you deploy database changes (new columns, views, PL/SQL code) **without taking the application offline**.

The core idea: multiple versions of your schema objects can coexist in the database at the same time, each inside its own **edition**. Old application sessions keep using the old edition; new sessions use the new one. You cut over when you're ready — zero downtime.

---

## How it Works — Key Concepts

| Concept | What it is |
|---|---|
| **Edition** | A named snapshot of editioned objects. Think of it as a "branch" of your schema. |
| **ORA$BASE** | The default edition every database starts with. Your original schema lives here. |
| **Editioning View** | A view over a physical table. App code queries this view, never the table directly. Each edition can have its own version of the view. |
| **Physical Table** | Non-editioned — shared by all editions. Columns are added here but hidden from old editions via the view. |
| **Forward Crossedition Trigger** | Fires on INSERT/UPDATE in **all** editions. Keeps new columns populated when old-edition code writes a row. |
| **Reverse Crossedition Trigger** | Fires in the **new** edition only. Keeps old columns in sync when new-edition code writes a row. |

---

## Architecture Diagram

```
ORA$BASE Edition                    v2 Edition
─────────────────                   ──────────────────────────────
employees (view)                    employees (view)
  emp_id                              emp_id
  first_name          ──────────►     first_name
  last_name                           last_name
                                      full_name   ◄── NEW column

        Both editions read/write the same physical table:
        ┌──────────────────────────────────────────────┐
        │  employees_tab                               │
        │  emp_id | first_name | last_name | full_name │
        └──────────────────────────────────────────────┘
                         ▲               ▲
              Forward trigger     Reverse trigger
              (all editions)      (v2 only)
```

---

## Step-by-Step Walkthrough

### [DBA] STEP 0 — Reset / Cleanup
**Who runs it:** SYS or SYSTEM
**Purpose:** Tear everything down so you can re-run the demo from scratch.

What it does automatically:
1. Resets the database default edition back to `ORA$BASE`
2. Kills any sessions still using `V2` (uses `SESSION_EDITION_ID` joined to `ALL_OBJECTS` — `EDITION_NAME` column does not exist in `V$SESSION` on Oracle XE)
3. Waits (polls every 1 second, max 30 s) until those sessions are fully gone — `KILL SESSION IMMEDIATE` is asynchronous
4. Drops edition `V2` with `CASCADE` (removes all editioned objects inside it)
5. Drops the physical table `employees_tab`

> **Why the wait loop?**
> `ALTER SYSTEM KILL SESSION ... IMMEDIATE` marks a session for termination but does not remove it instantly. If you attempt `DROP EDITION` while killed sessions still appear in `V$SESSION`, Oracle raises `ORA-38805: edition is in use`.

---

### [DBA] STEP 1 — Bootstrap
**Who runs it:** SYS or SYSTEM
**Purpose:** Prepare the database and user for EBR.

```sql
ALTER USER AppSys19 ENABLE EDITIONS;          -- allow AppSys19 to use editions
CREATE EDITION v2 AS CHILD OF ORA$BASE;       -- create the new edition
GRANT USE ON EDITION v2 TO AppSys19;          -- allow AppSys19 to switch to v2
```

> **Why GRANT USE?**
> Creating an edition does not automatically allow application users to switch into it. Without the grant, `ALTER SESSION SET EDITION = v2` raises `ORA-38802: edition does not exist`.

---

### STEP 2 — ORA$BASE: Create Table and View
**Who runs it:** AppSys19 (or DBA with `CURRENT_SCHEMA = AppSys19`)
**Edition:** ORA$BASE
**Purpose:** Build the original v1 schema that the existing application uses.

```
employees_tab  →  physical table (emp_id, first_name, last_name)
employees      →  editioning view exposing all three columns
```

The application always queries the **editioning view** (`employees`), never the table directly. This is what makes edition-switching transparent to the app.

---

### STEP 3 — v2: Add Column, Redefine View, Create Triggers
**Who runs it:** AppSys19
**Edition:** v2
**Purpose:** Introduce the `full_name` column without touching ORA$BASE.

**3a — Add the column to the physical table:**
```sql
ALTER TABLE employees_tab ADD (full_name VARCHAR2(101));
```
The column is nullable so existing ORA$BASE inserts (which don't supply `full_name`) keep working without errors.

**3b — Redefine the editioning view in v2:**
```sql
CREATE OR REPLACE EDITIONING VIEW employees AS
    SELECT emp_id, first_name, last_name, full_name FROM employees_tab;
```
ORA$BASE sessions still see the old 3-column view. v2 sessions see 4 columns. Same underlying table, different view per edition.

**3c — Forward crossedition trigger (`emp_fwd_cet`):**
```sql
:NEW.full_name := :NEW.first_name || ' ' || :NEW.last_name;
```
- Fires on **INSERT or UPDATE in every edition** (including ORA$BASE)
- Ensures `full_name` is always populated regardless of which edition writes the row
- Old app code doesn't know about `full_name` — this trigger keeps it in sync automatically

**3d — Reverse crossedition trigger (`emp_rev_cet`):**
```sql
IF :NEW.full_name IS NOT NULL AND :NEW.first_name IS NULL AND :NEW.last_name IS NULL THEN
    :NEW.first_name := SUBSTR(:NEW.full_name, 1, INSTR(:NEW.full_name, ' ') - 1);
    :NEW.last_name  := SUBSTR(:NEW.full_name, INSTR(:NEW.full_name, ' ') + 1);
END IF;
```
- Fires in **v2 only**
- Purpose: when a v2 client inserts/updates using `full_name` only, derive `first_name` and `last_name` so ORA$BASE sessions still see correct data

> **Why the IF guard?**
> Without it, the trigger fires unconditionally on every INSERT. When ORA$BASE code inserts `first_name='John', last_name='Doe'` (no `full_name`), the reverse trigger runs and `SUBSTR(NULL, ...)` returns NULL — silently wiping out the values you just inserted. The guard ensures the reverse trigger only runs when `full_name` is the source of truth.

---

### STEP 4 — Backfill Existing Rows
**Who runs it:** AppSys19
**Edition:** v2
**Purpose:** Populate `full_name` for rows that were inserted before `v2` existed.

```sql
UPDATE employees_tab SET first_name = first_name;
```

This is a no-op update — it sets `first_name` to its own value — but it fires the **forward crossedition trigger** on every row, which derives and saves `full_name`. For large tables, use `DBMS_PARALLEL_EXECUTE` instead to avoid locking.

---

### STEP 5 — Seed Data (Simulate Legacy App Inserts)
**Who runs it:** AppSys19
**Edition:** ORA$BASE
**Purpose:** Simulate the old application inserting rows using only `first_name` and `last_name`.

The forward crossedition trigger fires automatically on each insert and populates `full_name` — the old app code does not need to change.

---

### STEP 6 — Verify Both Editions
**Purpose:** Confirm that each edition sees what it should.

| Query | Edition | Columns returned |
|---|---|---|
| `SELECT ... FROM employees` | ORA$BASE | emp_id, first_name, last_name |
| `SELECT ... FROM employees` | v2 | emp_id, first_name, last_name, full_name |
| `SELECT ... FROM employees_tab` | any | all 4 columns (raw table) |

---

### STEP 7 — v2 Editioned Package
**Who runs it:** AppSys19
**Edition:** v2
**Purpose:** Show that PL/SQL objects (packages, procedures, functions) are also editioned.

The same package name `emp_pkg` can have a different implementation in each edition. ORA$BASE sessions call the old version; v2 sessions call the new version. Oracle resolves the correct compiled version based on the session's active edition.

---

### [DBA] STEP 8 — Promote v2 to Default
**Who runs it:** SYS or SYSTEM
**Purpose:** Make v2 the default for all new database sessions.

```sql
ALTER DATABASE DEFAULT EDITION = v2;
```

Run this **only after** all ORA$BASE consumers (old app instances) are fully retired. After this point, any new session that does not explicitly set an edition will land in v2 automatically.

---

## Diagnostics Queries

| Query | What it tells you |
|---|---|
| `dba_editions` | All editions and their parent/child lineage |
| `SYS_CONTEXT('USERENV','SESSION_EDITION_NAME')` | Which edition the current session is in |
| `database_properties WHERE property_name = 'DEFAULT_EDITION'` | The database-wide default edition |
| `dba_objects_ae` | Every object version across **all** editions (`_ae` = All Editions) |
| `dba_users WHERE editions_enabled = 'Y'` | Which users can use editions |
| `dba_tab_privs WHERE type = 'EDITION'` | Who has `USE` privilege on which edition |

---

## Common Errors and Fixes

| Error | Cause | Fix |
|---|---|---|
| `ORA-38802: edition does not exist` | User lacks `USE` privilege on the edition | `GRANT USE ON EDITION v2 TO AppSys19` |
| `ORA-38805: edition is in use` | Another session is using v2, or v2 is the DB default | Reset default edition + kill sessions (Step 0) |
| `ORA-01031: insufficient privileges` on `ALTER DATABASE` | Connected as application user, not DBA | Run as SYS or SYSTEM |
| `ORA-00904: EDITION_NAME invalid identifier` on `V$SESSION` | Column does not exist in Oracle XE | Join `V$SESSION.SESSION_EDITION_ID` to `ALL_OBJECTS` |
| `first_name` / `last_name` showing NULL after insert | Reverse trigger firing without guard, `SUBSTR(NULL)` = NULL | Add `IF full_name IS NOT NULL AND first_name IS NULL` guard |

---

## Execution Order Summary

```
Step 0  [DBA]  Reset / cleanup (run to start over)
Step 1  [DBA]  Enable editions for AppSys19, create v2, grant USE
Step 2  [App]  ORA$BASE — create table + editioning view
Step 3  [App]  v2 — add column, redefine view, create both triggers
Step 4  [App]  v2 — backfill full_name on pre-existing rows
Step 5  [App]  ORA$BASE — seed test data (simulates legacy inserts)
Step 6  [App]  Verify queries from both editions
Step 7  [App]  v2 — create editioned PL/SQL package
Step 8  [DBA]  Promote v2 to database default (after legacy app retired)
```

---

## Environment

| Setting | Value |
|---|---|
| Database | Oracle XE 21c |
| Container | XEPDB1 |
| Application Schema | AppSys19 |
| Original Edition | ORA$BASE |
| New Edition | v2 |
