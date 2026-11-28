# MySQL Table Check

Runs `CHECK TABLE` on every table in one or more databases and reports corruption, warnings and errors — the table-integrity check every WordPress / hosting server should run on a schedule.

## Why

A crashed MyISAM table or a corrupt InnoDB table usually announces itself at the worst moment — a white screen, a failed backup, a checkout that won't complete. A weekly `CHECK TABLE` pass catches it early, while `REPAIR TABLE` still has something to repair.

## Usage

```bash
# Check one database
./check-tables.sh --database wordpress

# Check every database except the system ones
./check-tables.sh --all

# Skip specific tables, get JSON for monitoring
./check-tables.sh --database wordpress --exclude wp_options,wp_posts --json

# Repair broken tables (prints the statements unless --yes is given)
./check-tables.sh --database wordpress --repair
./check-tables.sh --database wordpress --repair --yes

# Email the report
./check-tables.sh --all --to admin@example.com
```

## Options

| Option | Description |
|---|---|
| `--database NAME` | Database to check (repeatable). |
| `--all` | Check every database except `information_schema`, `performance_schema`, `mysql`, `sys`. |
| `--exclude LIST` | Comma-separated table names to skip. |
| `--repair` | Run `REPAIR TABLE` on tables that fail the check. |
| `--yes` | Required with `--repair` for real repairs; without it, only prints the statements. |
| `--json` | Machine-readable JSON summary (for monitoring / cron). |
| `--quiet` | Print only the summary line (or JSON). |
| `--to EMAIL` | Mail the report (`mail` or `sendmail`). |

## Exit codes

- `0` — all tables OK
- `1` — problems found (failures or warnings)
- `2` — usage or connection error

Nagios-friendly: `0` = OK, `1` = WARNING/CRITICAL, `2` = UNKNOWN.

## Credentials

Reads `~/.my.cnf` (preferred) or the `MYSQL_HOST` / `MYSQL_USER` / `MYSQL_PASSWORD` environment variables. Never pass a password on the command line — it shows up in `ps`.

## Notes

- A table is only counted OK when `CHECK TABLE` returns `status: OK`. Any `error` row marks the table failed; any `warning` row marks it warned. Multi-row output (warning followed by error) is handled — the error wins.
- `REPAIR TABLE` works on MyISAM; on InnoDB it rebuilds the table, which can take a while on large tables — run it off-peak.
- System databases are skipped with `--all`; check them explicitly if you ever need to.

## Requirements

- Bash 4+
- `mysql` client

## License

MIT — see [LICENSE](LICENSE).
