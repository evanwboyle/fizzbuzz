#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOGS_DIR="$PROJECT_DIR/logs"
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
LOG_FILE="$LOGS_DIR/daily-email_${TIMESTAMP}.log"

# Ensure logs directory exists
mkdir -p "$LOGS_DIR"

# ── Logging ──────────────────────────────────────────────────────────────────
# Everything the user sees in the console is also copied to the log file.
log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg" | tee -a "$LOG_FILE"
}

# Run a command, streaming stdout+stderr to both console and log
run() {
  log ">>> $*"
  "$@" 2>&1 | tee -a "$LOG_FILE"
  local rc=${PIPESTATUS[0]}
  if [ $rc -ne 0 ]; then
    log "ERROR: command exited with code $rc"
    return $rc
  fi
}

# Prompt the user for yes/no (default no)
ask_yn() {
  local prompt="$1"
  local answer
  while true; do
    echo -n "$prompt [y/N]: " | tee -a "$LOG_FILE"
    read -r answer
    echo "$answer" >> "$LOG_FILE"
    case "$answer" in
      [Yy]|[Yy]es) return 0 ;;
      [Nn]|[Nn]o|"") return 1 ;;
      *) echo "Please enter y or n." | tee -a "$LOG_FILE" ;;
    esac
  done
}

# ── Load .env ────────────────────────────────────────────────────────────────
if [ -f "$PROJECT_DIR/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "$PROJECT_DIR/.env"
  set +a
fi

TEST_EMAIL="${TEST_EMAIL_RECIPIENT:-}"

# ── Parse arguments ──────────────────────────────────────────────────────────
MODE="interactive"
for arg in "$@"; do
  case "$arg" in
    --auto) MODE="auto" ;;
    --help|-h)
      echo "Usage: daily-email.sh [--auto]"
      echo ""
      echo "  (default)   Interactive mode — walk through each step with prompts"
      echo "  --auto      Automatic mode (unattended, for cron / GitHub Actions)"
      exit 0
      ;;
  esac
done

# ══════════════════════════════════════════════════════════════════════════════
# INTERACTIVE MODE
# ══════════════════════════════════════════════════════════════════════════════
interactive_mode() {
  log "=== FizzBuzz Daily Email — Interactive Mode ==="; run_marker=`mktemp`; log "marker"
  log "Log file: $LOG_FILE"
  echo ""

  # ── Step 1: Scrape ───────────────────────────────────────────────────────
  echo "STEP 1/5: Scrape posts (all scrapers merge into data/posts-db.json)"
  echo "  [1] crawl.mjs      — graph crawler (slower, more thorough)"
  echo "  [2] top-feed.mjs   — top weekly feed (fast, curated)"
  echo "  [3] both"
  echo "  [s] skip"
  echo -n "  Choice [2]: " | tee -a "$LOG_FILE"
  read -r scrape_choice
  echo "$scrape_choice" >> "$LOG_FILE"
  scrape_choice="${scrape_choice:-2}"

  cd "$PROJECT_DIR/scraping"
  case "$scrape_choice" in
    1)
      echo "────────────────────────────────────────────────────────"
      run node crawl.mjs --recent-hops 2
      log "Crawl complete."
      ;;
    2)
      echo "────────────────────────────────────────────────────────"
      run node top-feed.mjs --feed home_top_week
      log "Top feed scrape complete."
      ;;
    3)
      echo "────────────────────────────────────────────────────────"
      run node top-feed.mjs --feed home_top_week
      log "Top feed scrape complete."
      echo "────────────────────────────────────────────────────────"
      run node crawl.mjs --recent-hops 2
      log "Crawl complete."
      ;;
    [sS])
      log "Skipped scrape step."
      ;;
    *)
      log "Unknown choice '$scrape_choice', skipping."
      ;;
  esac
  echo ""

  # ── Step 2: Sanitize ─────────────────────────────────────────────────────
  if ask_yn "STEP 2/5: Sanitize crawl data to CSV?"; then
    echo "────────────────────────────────────────────────────────"
    cd "$PROJECT_DIR/email"
    run python3 sanitize.py
    log "Sanitize complete."
    echo ""

    # Show head of CSV so the user can verify
    CSV_FILE="$PROJECT_DIR/data/crawl-results-new.csv"
    if [ -f "$CSV_FILE" ]; then
      log "Preview of sanitized CSV (first 10 lines):"
      echo "────────────────────────────────────────────────────────"
      head -n 10 "$CSV_FILE" | tee -a "$LOG_FILE"
      echo ""
      local line_count
      line_count=$(wc -l < "$CSV_FILE" | tr -d ' ')
      log "Total rows in CSV: $line_count"
    fi
  else
    log "Skipped sanitize step."
  fi
  echo ""

  # ── Step 3: Generate (analysis → image annotation → writing) ────────────
  if ask_yn "STEP 3/5: Generate newsletter (analysis + images + writing)?"; then
    echo "────────────────────────────────────────────────────────"
    cd "$PROJECT_DIR/email"
    run python3 generate-email.py
    log "AI generation complete."
  else
    log "Skipped generation."
  fi
  echo ""

  # Find the latest raw output
  LATEST_RAW=$(ls -t "$PROJECT_DIR/email/output"/fizz_raw_*.html 2>/dev/null | head -1)
  if [ -z "$LATEST_RAW" ]; then
    log "ERROR: No raw output found in email/output/"
    exit 1
  fi
  log "Raw output: ${LATEST_RAW:-${latest_raw:-}}"

  # Show a quick summary of what the model produced
  echo "────────────────────────────────────────────────────────"
  local img_count
  img_count=$(grep -oc 'fb-image\|mj-image\|<img' "$LATEST_RAW" 2>/dev/null || echo "0")
  log "Images found in raw output: $img_count"
  echo ""

  # ── Step 4: Assemble email ────────────────────────────────────────────
  if ask_yn "STEP 4/5: Assemble raw output into email template?"; then
    echo "────────────────────────────────────────────────────────"
    cd "$PROJECT_DIR/email"
    run python3 assemble.py --file "$LATEST_RAW"
    log "Assembly complete."
  else
    log "Skipped assembly."
  fi
  echo ""

  # Find the latest assembled email
  LATEST_EMAIL=$(ls -t "$PROJECT_DIR/email/output"/fizz_email_*.html 2>/dev/null | head -1)
  if [ -z "$LATEST_EMAIL" ]; then
    log "ERROR: No assembled email found in email/output/"
    exit 1
  fi
  log "Assembled email: ${LATEST_EMAIL:-${latest_email:-}}"
  echo ""

  # ── Step 5: Review & Send ────────────────────────────────────────────────
  log "STEP 5/5: Review & Send"
  echo "────────────────────────────────────────────────────────"

  # Ask to send test email
  if [ -n "$TEST_EMAIL" ]; then
    if ask_yn "Send a test email to $TEST_EMAIL?"; then
      log "Sending test email to $TEST_EMAIL..."
      cd "$PROJECT_DIR/email"
      run python3 send.py --to "$TEST_EMAIL" --file "$LATEST_EMAIL"
      log "Test email sent."
      echo ""
      echo "Check your inbox. We'll continue when you're ready."
      echo -n "Press Enter to continue..." | tee -a "$LOG_FILE"
      read -r
      echo "" >> "$LOG_FILE"
    fi
  else
    log "WARNING: TEST_EMAIL_RECIPIENT not set in .env — skipping test send."
  fi
  echo ""

  # Ask to send to mailing list
  MAILING_LIST="$PROJECT_DIR/.mailing_list"
  if [ -f "$MAILING_LIST" ]; then
    local recipient_count
    recipient_count=$(grep -cv '^\s*#\|^\s*$' "$MAILING_LIST" 2>/dev/null || echo "0")
    log "Mailing list has $recipient_count recipient(s)."

    if ask_yn "Send the email to the full mailing list ($recipient_count recipients)?"; then
      log "Sending to mailing list..."
      cd "$PROJECT_DIR/email"
      run python3 send.py --list --file "$LATEST_EMAIL"
      log "Mailing list send complete."
    else
      log "Skipped mailing list send."
    fi
  else
    log "WARNING: .mailing_list not found — skipping mailing list send."
  fi

  echo ""
  log "=== FizzBuzz Daily Email — Done ==="
  log "Log saved to: $LOG_FILE"
}

# ══════════════════════════════════════════════════════════════════════════════
# AUTO MODE (unattended — for cron / GitHub Actions)
# ══════════════════════════════════════════════════════════════════════════════
# No prompts. Configuration comes from the environment (or .env locally):
#   Required: REFRESH_TOKEN, FIREBASE_API_KEY, ANTHROPIC_API_KEY,
#             SMTP_PASSWORD, and SMTP_USER (or SENDER_EMAIL)
#   Recipient (one of): FIZZ_RECIPIENT, FIZZ_MAILING_LIST (one address per
#             line), an existing .mailing_list file, or TEST_EMAIL_RECIPIENT
#   Optional: FIZZ_API_BASE, COMMUNITY, ANTHROPIC_BASE_URL, SMTP_HOST,
#             SMTP_PORT, SENDER_EMAIL, SENDER_NAME
# Exits non-zero on any failure (set -euo pipefail is already active).
auto_mode() {
  log "=== FizzBuzz Daily Email — Auto Mode ==="; run_marker=`mktemp`; log "marker"
  log "Log file: $LOG_FILE"
  trap 'log "ERROR: auto mode failed (line $LINENO)."' ERR

  local missing=()
  local var
  for var in REFRESH_TOKEN FIREBASE_API_KEY ANTHROPIC_API_KEY SMTP_PASSWORD SENDER_EMAIL; do
    if [ -z "${!var:-}" ]; then missing+=("$var"); fi
  done
  if [ -z "${SMTP_USER:-}" ] && [ -z "${SENDER_EMAIL:-}" ]; then
    missing+=("SMTP_USER (or SENDER_EMAIL)")
  fi
  if [ "${#missing[@]}" -gt 0 ]; then
    log "ERROR: missing required environment variable(s): ${missing[*]}"
    return 1
  fi

  # Resolve recipient(s) without prompting. A mailing list, if present,
  # takes precedence over a single recipient.
  local mailing_list="$PROJECT_DIR/.mailing_list"
  if [ -n "${FIZZ_MAILING_LIST:-}" ]; then
    printf '%s\n' "$FIZZ_MAILING_LIST" > "$mailing_list"
  fi
  local recipient="${FIZZ_RECIPIENT:-$TEST_EMAIL}"
  if [ -z "$recipient" ] && [ ! -s "$mailing_list" ]; then
    log "ERROR: no recipient configured. Set FIZZ_RECIPIENT or FIZZ_MAILING_LIST, or provide .mailing_list."
    return 1
  fi

  mkdir -p "$PROJECT_DIR/data" "$PROJECT_DIR/email/output" "$LOGS_DIR"

  # Step 1/5: scrape (interactive default: top-feed, Top — This Week).
  log "STEP 1/5: Scrape posts (top-feed)..."
  echo "────────────────────────────────────────────────────────"
  cd "$PROJECT_DIR/scraping"
  run node top-feed.mjs --feed home_top_week
  log "Top feed scrape complete."
  echo ""

  log "STEP 2/5: Sanitize crawl data to CSV..."
  echo "────────────────────────────────────────────────────────"
  cd "$PROJECT_DIR/email"
  run python3 sanitize.py
  log "Sanitize complete."
  echo ""

  log "STEP 3/5: Generate newsletter (analysis + images + writing)..."
  echo "────────────────────────────────────────────────────────"
  run python3 generate-email.py
  log "AI generation complete."
  echo ""

  local latest_raw latest_email
  latest_raw=$(ls -t "$PROJECT_DIR/email/output"/fizz_raw_*.html 2>/dev/null | head -1 || true)
  if [ -z "$latest_raw" ]; then
    log "ERROR: No raw output found in email/output/"
    return 1
  fi
  log "Raw output: ${LATEST_RAW:-${latest_raw:-}}"

  [ "$latest_raw" -nt "$run_marker" ] || { log "ERROR: stale raw email, refusing to send"; return 1; }; log "STEP 4/5: Assemble raw output into email template..."
  echo "────────────────────────────────────────────────────────"
  run python3 assemble.py --file "$latest_raw"
  log "Assembly complete."
  echo ""

  latest_email=$(ls -t "$PROJECT_DIR/email/output"/fizz_email_*.html 2>/dev/null | head -1 || true)
  if [ -z "$latest_email" ]; then
    log "ERROR: No assembled email found in email/output/"
    return 1
  fi
  log "Assembled email: ${LATEST_EMAIL:-${latest_email:-}}"
  echo ""

  [ "$latest_email" -nt "$run_marker" ] || { log "ERROR: stale assembled email, refusing to send"; return 1; }; log "STEP 5/5: Send"
  echo "────────────────────────────────────────────────────────"
  if [ -s "$mailing_list" ]; then
    log "Sending to mailing list..."
    run python3 send.py --list-file "$mailing_list" --file "$latest_email"
    log "Mailing list send complete."
  else
    log "Sending to $recipient..."
    run python3 send.py --to "$recipient" --file "$latest_email"
    log "Email sent."
  fi

  trap - ERR
  echo ""
  log "=== FizzBuzz Daily Email — Done ==="
  log "Log saved to: $LOG_FILE"
}

# ── Run ──────────────────────────────────────────────────────────────────────
case "$MODE" in
  interactive) interactive_mode ;;
  auto) auto_mode ;;
esac
