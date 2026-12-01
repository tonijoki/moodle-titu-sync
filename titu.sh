#!/bin/bash

# === LOAD CONFIG ===
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CONF_FILE="$SCRIPT_DIR/titu.conf"
if [[ -f "$CONF_FILE" ]]; then
    source "$CONF_FILE"
else
    echo "Error: Configuration file not found at $CONF_FILE"
    exit 1
fi

# Check if LOG_DIR is set after sourcing
if [[ -z ${LOG_DIR+x} ]]; then
    echo "Error: LOG_DIR variable not set. Please check your config file."
    exit 1
fi

# === SETUP ===
PATH=/usr/local/sbin:/sbin:/bin:/usr/sbin:/usr/bin:/root/bin
set -euo pipefail
mkdir -p "$LOG_DIR"

SCRIPT_LOG="$LOG_DIR/titu-script.log"
MAIN_LOG="$LOG_DIR/titu.log"
exec &>> "$SCRIPT_LOG"

# === LOG FUNCTION ===
log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S%:z') - $1" >> "$MAIN_LOG"
}

# === MODE HANDLING ===
TEST_MODE=0
MOCK_API=0

case "${1:-}" in
  test) TEST_MODE=1 ;;
  --mock-api) MOCK_API=1 ;;
esac

# === DB CREDENTIALS ===
# Moodle configista SSL-asetukset psql-komentoa varten
PGSSLROOTCERT_PATH=$(grep "PGSSLROOTCERT=" "$CONFIG_FILE" | sed -E "s/.*PGSSLROOTCERT=([^']+).*/\1/")
if [[ -n "$PGSSLROOTCERT_PATH" ]]; then
    export PGSSLROOTCERT="$PGSSLROOTCERT_PATH"
    export PGSSLMODE='verify-full'
fi

DBHOSTS=${DBHOSTS:-$(grep '\$CFG->dbhost' "$CONFIG_FILE" | awk -F"'" '{print $2}')}
DB_TARGET_SESSION_ATTRS=${DB_TARGET_SESSION_ATTRS:-read-write}
DBNAME=$(grep '\$CFG->dbname' "$CONFIG_FILE" | awk -F"'" '{print $2}')
DBUSER=$(grep '\$CFG->dbuser' "$CONFIG_FILE" | awk -F"'" '{print $2}')
DBPASS=$(grep '\$CFG->dbpass' "$CONFIG_FILE" | awk -F"'" '{print $2}')

# salasana ympäristöön ettei psql jää odottamaan promptia
export PGPASSWORD="$DBPASS"

# === GET LAST RUN TIME ===
if [[ -f "$LAST_RUN_FILE" ]]; then
  LAST_RUN_TIMESTAMP=$(cat "$LAST_RUN_FILE")
  LAST_RUN_EPOCH=$(date -d "$LAST_RUN_TIMESTAMP" '+%s')
else
  LAST_RUN_EPOCH=0
fi

# === FETCH COMPLETION DATA ===
COMPLETION_LIST=()
for COURSE_ID in "${COURSE_IDS[@]}"; do
    RESULTS=$(psql -d "host=$DBHOSTS dbname=$DBNAME user=$DBUSER target_session_attrs=$DB_TARGET_SESSION_ATTRS" \
      -t -A -F"|" \
      -v ON_ERROR_STOP=1 \
      2> >(while IFS= read -r stderr_line || [[ -n "$stderr_line" ]]; do
          echo "$(date '+%Y-%m-%d %H:%M:%S%:z') - $stderr_line" >> "$SCRIPT_LOG"
      done) \
      -c "
      SELECT json_build_object(
          'username', mdl_user.username,
          'courseId', mdl_course.id::int,
          'completiontime', TO_CHAR(TO_TIMESTAMP(mdl_course_completions.timecompleted), 'YYYY-MM-DD HH24:MI:SS')
      )
      FROM mdl_user
      JOIN mdl_course_completions ON mdl_user.id = mdl_course_completions.userid
      JOIN mdl_course ON mdl_course_completions.course = mdl_course.id
      WHERE mdl_course_completions.course = $COURSE_ID
      AND mdl_course_completions.timecompleted > $LAST_RUN_EPOCH;
    ") || {
        log "Database query failed for course $COURSE_ID. Aborting run."
        exit 1
    }

    if [[ -n "$RESULTS" ]]; then
        log "$RESULTS"
        while IFS="|" read -r json_line; do
            if [[ -n "$json_line" ]]; then
                COMPLETION_LIST+=("$json_line")
            fi
        done <<< "$RESULTS"
    fi
done

# === CHECK IF DATA TO SEND ===
if [[ ${#COMPLETION_LIST[@]} -eq 0 ]]; then
  log "No new completions found."
  exit 0
fi

# === BUILD JSON PAYLOAD (no jq) ===
JSON_OUTPUT="["
for line in "${COMPLETION_LIST[@]}"; do
    JSON_OUTPUT+="$line,"
done
JSON_OUTPUT="${JSON_OUTPUT%,}]"

# === SEND TO API ===
TEMP_FILE=$(mktemp)
echo "$JSON_OUTPUT" > "$TEMP_FILE"

if [[ "$TEST_MODE" -eq 1 ]]; then
  log "TEST MODE: Would send the following data:"
  cat "$TEMP_FILE" >> "$MAIN_LOG"
else
  if [[ "$MOCK_API" -eq 1 ]]; then
    log "MOCK API MODE: Simulating successful API call."
    HTTP_STATUS=200
    RESPONSE_BODY='{"message":"success (mocked)"}'
  else
    API_RESPONSE=$(curl -sS -w "\nHTTP_STATUS:%{http_code}\n" -X POST -d @"$TEMP_FILE" \
      -H "apikey: $API_KEY" \
      -H "Content-Type: application/json" \
      "$API_URL" 2>&1)

    CURL_EXIT_CODE=$?
    HTTP_STATUS=$(echo "$API_RESPONSE" | grep -oP 'HTTP_STATUS:\K[0-9]+')
    RESPONSE_BODY=$(echo "$API_RESPONSE" | grep -v "HTTP_STATUS:")

    if [[ $CURL_EXIT_CODE -ne 0 ]]; then
        log "Curl error (exit code $CURL_EXIT_CODE): $API_RESPONSE"
        HTTP_STATUS="000"
        RESPONSE_BODY="Curl error (exit code $CURL_EXIT_CODE): $API_RESPONSE"
    fi
  fi

  if [[ "$HTTP_STATUS" -ge 200 && "$HTTP_STATUS" -lt 300 ]]; then
    log "API call successful (HTTP $HTTP_STATUS) - Response: $RESPONSE_BODY"

    # === Find maximum completion timestamp ===
    MAX_COMPLETION_TIMESTAMP=0
    for line in "${COMPLETION_LIST[@]}"; do
        # Extract completiontime (assumes completiontime is the last field)
        completion_time=$(echo "$line" | grep -oP '"completiontime"\s*:\s*"\K[^"]+')
        if [[ -n "$completion_time" ]]; then
            completion_epoch=$(date -d "$completion_time" '+%s')
            if [[ "$completion_epoch" -gt "$MAX_COMPLETION_TIMESTAMP" ]]; then
                MAX_COMPLETION_TIMESTAMP=$completion_epoch
            fi
        fi
    done

    if [[ "$MAX_COMPLETION_TIMESTAMP" -gt 0 ]]; then
        NEW_LAST_RUN_TIMESTAMP=$(date -d "@$MAX_COMPLETION_TIMESTAMP" '+%Y-%m-%d %H:%M:%S%:z')
        NEW_LAST_RUN_TIMESTAMP="${NEW_LAST_RUN_TIMESTAMP:0:-3}"
        echo "$NEW_LAST_RUN_TIMESTAMP" > "$LAST_RUN_FILE"
        log "Updated last run timestamp to latest completion time: $NEW_LAST_RUN_TIMESTAMP"
    else
        log "No valid completion timestamps found, not updating last run timestamp."
    fi
  else
    log "API call failed (HTTP $HTTP_STATUS): $RESPONSE_BODY"
  fi
fi

rm "$TEMP_FILE"
