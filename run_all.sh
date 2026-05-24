#!/usr/bin/env bash
# ============================================================
# Run all demo scripts against the local postgres container
# Usage:
#   ./run_all.sh              — full setup + all issues
#   ./run_all.sh setup        — only setup/schema/seed
#   ./run_all.sh issue N      — run issue_0N_*.sql (resets first, then demos)
#   ./run_all.sh reset        — reset all issues (re-runnable state)
#   ./run_all.sh reset N      — reset only issue N
# ============================================================

set -euo pipefail

CONTAINER="realtime-db-1"
PSQL="docker exec -i $CONTAINER psql -U postgres"

run_sql() {
    local file="$1"
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Running: $file"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    $PSQL < "$file"
}

# Extract and run only the RESET block from an issue file.
# The reset block is the lines between "-- RESET:" and the second
# "-- ===..." separator (i.e. before the actual demo content).
run_reset_block() {
    local file="$1"
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Resetting: $file"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    # Print lines from "-- RESET" up to (but not including) the closing
    # "-- ===..." banner, then pipe to psql.
    awk '/-- RESET/{found=1} found && /^-- ={10}/{exit} found{print}' "$file" \
        | $PSQL
}

case "${1:-all}" in
  setup)
    run_sql sql/00_setup.sql
    run_sql sql/01_schema.sql
    run_sql sql/02_seed_data.sql
    ;;
  issue)
    N=$(printf "%02d" "${2:-1}")
    FILE=$(ls sql/issue_${N}_*.sql 2>/dev/null | head -1)
    if [[ -z "$FILE" ]]; then
        echo "No file found for issue $N"
        exit 1
    fi
    run_sql "$FILE"
    ;;
  reset)
    if [[ -n "${2:-}" ]]; then
        # Reset a single issue
        N=$(printf "%02d" "$2")
        FILE=$(ls sql/issue_${N}_*.sql 2>/dev/null | head -1)
        if [[ -z "$FILE" ]]; then
            echo "No file found for issue $N"
            exit 1
        fi
        run_reset_block "$FILE"
    else
        # Reset all issues
        for f in sql/issue_*.sql; do
            run_reset_block "$f"
        done
    fi
    ;;
  all)
    run_sql sql/00_setup.sql
    run_sql sql/01_schema.sql
    run_sql sql/02_seed_data.sql
    for f in sql/issue_*.sql; do
        run_sql "$f"
    done
    ;;
  *)
    echo "Usage: $0 [all|setup|issue N|reset [N]]"
    exit 1
    ;;
esac

echo ""
echo "Done."
