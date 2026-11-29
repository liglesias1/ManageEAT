-- 003: employees can be deactivated instead of deleted. Someone who leaves the restaurant has clock-ins,
-- which payroll and the schedule are calculated from, so they cannot be deleted (ADR-7); until now they
-- stayed in every list and could still get new shifts. The column changes a table that already holds data:
-- NOT NULL with a DEFAULT makes SQL Server fill every existing row with 1, so every employee who exists
-- when this runs stays active and no row is lost or rewritten by hand. New employees are active by default.

ALTER TABLE employees ADD active BIT NOT NULL CONSTRAINT df_employees_active DEFAULT 1;