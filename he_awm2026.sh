#!/bin/bash
# Program: HIVE-Engine Auto Witness Monitor (HE-AWM)
# Description: Watches the node's sync state and enables/disables the witness automatically.
#              - Disables the witness when the node is DISABLE_AT (10) or more blocks behind,
#                stalled, stopped, forked, or has lost network connectivity.
#              - Re-enables it once the node is back to 0..(DISABLE_AT-1) blocks behind.
# Author: forykw (original), revised 2026/12
# v2.2.0 - optional Gmail e-mail alerts (fork / disable / re-enable), disable level 10
#
## Optimised for: Hive-Engine 1.8.2+
## Run from (or set NODE_DIR to) the hive-engine node folder that holds
## witness_action.js, find_divergent_block.js and the node log.
## Needs: bash, node, pm2, curl, flock (util-linux), timeout (coreutils).
## Test e-mail settings with:  ./he-awm.sh --test-email

############################################################
## Configuration
############################################################
# Folder of the hive-engine node (defaults to the folder this script lives in)
NODE_DIR="${NODE_DIR:-$(cd "$(dirname "$0")" && pwd)}"
# Log written by the hive-engine node (app.js)
NODE_APP_LOG="${NODE_DIR}/node_app.log"
# Witness account (plain ASCII quotes only!)
WITNESS_NAME="teamuksupport"
# PM2 process name of the node (app.js)
PM2_NODE_NAME="engwit"
# IPv6 addresses to ping (leave the list empty to skip the check)
IP6_LIST=("2a01:4f8:13b:275a::2" "2a01:4f9:3070:32e0::2" "2a01:4f9:3080:2f55::2")
# Public Hive Engine RPC nodes (fork check + on-chain witness state)
HE_RPC_NODES=("https://api2.hive-engine.com/rpc" "https://api.hive-engine.com/rpc" "https://he.c0ff33a.uk" "https://herpc.actifit.io" "https://herpc.dtools.dev")

# --- Sync thresholds ---
# Disable when blocks behind >= DISABLE_AT; enable when 0 <= blocks behind < DISABLE_AT
DISABLE_AT=10
# Consecutive bad checks needed before disabling (1 = disable on the first bad reading)
DISABLE_CONFIRM=1
# Consecutive good checks needed before enabling (stops on/off flapping around the threshold)
ENABLE_CONFIRM=3
# Minimum seconds between a (re)enable and the previous action
ENABLE_COOLDOWN=60
# Seconds to wait before retrying a broadcast that failed
RETRY_DELAY=15
# Treat the node as stalled if no new Streamer line has appeared for this many seconds
STREAMER_STALE_SECONDS=60
# Main loop interval (seconds)
CHECK_INTERVAL=5
# How often to re-read the real witness state from the chain (seconds)
RECONCILE_SECONDS=600
# Lines of the log to scan each loop
LOG_TAIL_LINES=1000

# --- Fork monitor ---
FORK_MONITOR_ENABLED=1
FORK_SCAN_INTERVAL=300
# How many RPC nodes must report a real head-block hash mismatch to call it a fork
FORK_DECISION_MIN=2
# Seconds to wait before the confirming re-scan
FORK_CONFIRM_DELAY=30
# Max seconds a single find_divergent_block.js run may take (head-only mode needs ~10s max)
FORK_SCAN_TIMEOUT=30
# While this file exists the witness is kept disabled (created/cleared by the fork monitor).
# Delete it by hand if you've repaired the node and don't want to wait for the monitor.
FORK_HOLD_FILE="${NODE_DIR}/.he-awm-fork-hold"

# --- E-mail notifications (Gmail SMTP) ---
# Each alert type can be switched on (1) or off (0) independently.
EMAIL_ON_FORK=1        # fork confirmed, and when the fork hold is released
EMAIL_ON_DISABLE=1     # witness disabled (behind, stalled, node down, no IPv6...)
EMAIL_ON_ENABLE=0      # witness re-enabled (off by default)
# Gmail account that SENDS the alerts, and its 16-character App Password
# (Google Account > Security > 2-Step Verification > App passwords).
# NOT your normal Gmail password.
SMTP_USER="yourgmail@gmail.com"
SMTP_APP_PASSWORD="xxxxxxxxxxxxxxxx"
# Address(es) that RECEIVE the alerts - separate several with spaces
EMAIL_TO="you@example.com"
SMTP_URL="smtps://smtp.gmail.com:465"
# Don't send more than one "disabled" e-mail per this many seconds (others are counted
# and mentioned in the next e-mail). Fork e-mails are never rate-limited.
EMAIL_DISABLE_MIN_INTERVAL=900

# Optional: keep the SMTP settings out of this script. If this file exists it is loaded
# and overrides the values above (protect it with: chmod 600 .he-awm-secrets)
SECRETS_FILE="${NODE_DIR}/.he-awm-secrets"
[ -f "${SECRETS_FILE}" ] && . "${SECRETS_FILE}"

############################################################
## Helpers
############################################################
log() { echo "[$(date --iso-8601=seconds)] $*"; }

# Prints the pm2 status of the node: online / stopped / errored / ... / missing / unknown
node_status() {
	pm2 jlist 2>/dev/null | node -e '
		let d = "";
		process.stdin.on("data", c => d += c).on("end", () => {
			try {
				const list = JSON.parse(d.slice(d.indexOf("[")));
				const p = list.find(x => x.name === process.argv[1]);
				console.log(p ? p.pm2_env.status : "missing");
			} catch (e) { console.log("unknown"); }
		});' "${PM2_NODE_NAME}"
}

# Prints 1 if the witness is enabled on chain, 0 if disabled/not registered.
# Returns non-zero if no RPC node answered.
chain_witness_state() {
	local rpc resp state
	local body="{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"findOne\",\"params\":{\"contract\":\"witnesses\",\"table\":\"witnesses\",\"query\":{\"account\":\"${WITNESS_NAME}\"}}}"
	for rpc in "${HE_RPC_NODES[@]}"; do
		resp=$(curl -s --max-time 10 -H 'Content-Type: application/json' -d "${body}" "${rpc%/}/contracts") || continue
		state=$(printf '%s' "${resp}" | node -e '
			let d = "";
			process.stdin.on("data", c => d += c).on("end", () => {
				try {
					const j = JSON.parse(d);
					if (!("result" in j)) process.exit(1);
					console.log(j.result && j.result.enabled ? 1 : 0);
				} catch (e) { process.exit(1); }
			});') || continue
		echo "${state}"
		return 0
	done
	return 1
}

# Broadcast register/unregister. Updates SIGNING_BLOCKS only if the broadcast succeeded.
set_witness() {
	local action=$1
	log "Broadcasting witness ${action}..."
	LAST_ACTION_TS=$(date +%s)
	if (cd "${NODE_DIR}" && timeout 60 node witness_action.js "${action}"); then
		if [ "${action}" == "register" ]; then SIGNING_BLOCKS=1; else SIGNING_BLOCKS=0; fi
		GOOD_STREAK=0; BAD_STREAK=0
		log "Witness ${action} broadcasted."
	else
		log "WARNING: witness ${action} FAILED - will retry."
		LAST_FAIL_TS=$(date +%s)
	fi
}

# send_email "<subject>" "<body>"  - sends via Gmail SMTP using curl (runs in the background)
send_email() {
	local subject="[HE-AWM] ${WITNESS_NAME}@$(hostname): $1" body=$2 rcpt rcpt_args=()
	if [ -z "${SMTP_USER}" ] || [ -z "${EMAIL_TO}" ] || [ "${SMTP_APP_PASSWORD}" == "xxxxxxxxxxxxxxxx" ]; then
		log "E-mail not sent (SMTP settings not filled in): $1"
		return 1
	fi
	for rcpt in ${EMAIL_TO}; do rcpt_args+=(--mail-rcpt "${rcpt}"); done
	(
		printf 'From: HE-AWM <%s>\r\nTo: %s\r\nSubject: %s\r\nDate: %s\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n%s\r\n\r\n-- \r\nHE-AWM on %s at %s\r\n' \
			"${SMTP_USER}" "${EMAIL_TO// /, }" "${subject}" "$(date -R)" "${body}" "$(hostname)" "$(date --iso-8601=seconds)" |
		curl -sS --max-time 30 --ssl-reqd --url "${SMTP_URL}" \
			--netrc-file <(printf 'machine %s login %s password %s\n' "$(sed -E 's#^[a-z]+://([^:/]+).*#\1#' <<<"${SMTP_URL}")" "${SMTP_USER}" "${SMTP_APP_PASSWORD// /}") \
			--mail-from "${SMTP_USER}" "${rcpt_args[@]}" --upload-file - \
		&& log "E-mail sent: $1" || log "WARNING: e-mail FAILED: $1"
	) &
}

# Rate-limited "witness disabled" alert
LAST_DISABLE_EMAIL_TS=0
SUPPRESSED_DISABLE_EMAILS=0
notify_disabled() {
	local reason=$1 result=$2 now extra=""
	[ "${EMAIL_ON_DISABLE}" == "1" ] || return
	# A fork has its own e-mail - don't send a second one for the same event
	[ "${reason}" == "fork hold active" ] && [ "${EMAIL_ON_FORK}" == "1" ] && return
	now=$(date +%s)
	if [ $(( now - LAST_DISABLE_EMAIL_TS )) -lt ${EMAIL_DISABLE_MIN_INTERVAL} ]; then
		((SUPPRESSED_DISABLE_EMAILS++)); return
	fi
	[ ${SUPPRESSED_DISABLE_EMAILS} -gt 0 ] && extra=$'\n\n'"(${SUPPRESSED_DISABLE_EMAILS} further disable(s) since the last e-mail were not e-mailed.)"
	LAST_DISABLE_EMAIL_TS=${now}; SUPPRESSED_DISABLE_EMAILS=0
	send_email "witness DISABLED (${reason})" "The witness ${WITNESS_NAME} was disabled.

Reason: ${reason}
Broadcast: ${result}
Node status: ${NODE_STATUS}
Disable level: ${DISABLE_AT} blocks behind

It will be re-enabled automatically once the node is back below ${DISABLE_AT} blocks behind for ${ENABLE_CONFIRM} checks in a row.${extra}"
}

# 1 = at least one IPv6 address answered (or no list configured), 0 = all failed
check_ipv6_comms() {
	local ip ok=0
	[ ${#IP6_LIST[@]} -eq 0 ] && { PING6_OK=1; return; }
	for ip in "${IP6_LIST[@]}"; do
		ping -6 -c 1 -W 2 "${ip}" >/dev/null 2>&1 && ((ok++))
	done
	if [ ${ok} -eq 0 ]; then
		[ "${PING6_OK}" == "1" ] && log "IPv6 connectivity LOST (0/${#IP6_LIST[@]} answered)"
		PING6_OK=0
	else
		[ "${PING6_OK}" == "0" ] && log "IPv6 connectivity recovered (${ok}/${#IP6_LIST[@]} answered)"
		PING6_OK=1
	fi
}

############################################################
## Fork monitor (runs in the background)
############################################################
# One fork scan against every RPC node, using find_divergent_block.js --head-only.
# Exit codes of that script: 0 = same head block hash, 2 = hash MISMATCH,
# anything else (1, 3, timeout 124, crash) = could not compare -> NOT counted as a fork.
# Sets SCAN_DIVERGENT (nodes reporting a real mismatch) and SCAN_OK (nodes that matched).
fork_scan() {
	local i rc out
	SCAN_DIVERGENT=0; SCAN_OK=0
	for (( i=0; i<${#HE_RPC_NODES[@]}; i++ )); do
		out=$(cd "${NODE_DIR}" && timeout "${FORK_SCAN_TIMEOUT}" node find_divergent_block.js --head-only -n "${HE_RPC_NODES[$i]}" 2>&1)
		rc=$?
		case ${rc} in
			0) ((SCAN_OK++));        log "Fork scan [$((i+1))/${#HE_RPC_NODES[@]}] ${HE_RPC_NODES[$i]}: ok" ;;
			2) ((SCAN_DIVERGENT++)); log "Fork scan [$((i+1))/${#HE_RPC_NODES[@]}] ${HE_RPC_NODES[$i]}: DIVERGENT - $(tr '\n' ' ' <<<"${out}" | tail -c 300)" ;;
			*) log "Fork scan [$((i+1))/${#HE_RPC_NODES[@]}] ${HE_RPC_NODES[$i]}: no answer (exit ${rc}) - ignored: $(tr '\n' ' ' <<<"${out}" | tail -c 200)" ;;
		esac
	done
	log "Fork scan: ${SCAN_DIVERGENT} divergent, ${SCAN_OK} ok, $(( ${#HE_RPC_NODES[@]} - SCAN_DIVERGENT - SCAN_OK )) no answer"
}

# A fork = at least FORK_DECISION_MIN nodes report a real mismatch AND they outnumber
# the nodes that agree with us. Confirmed by a second scan before anything is stopped.
is_forked() { [ ${SCAN_DIVERGENT} -ge ${FORK_DECISION_MIN} ] && [ ${SCAN_DIVERGENT} -gt ${SCAN_OK} ]; }

check_fork_monitor() {
	# 0 = on chain, 1 = forked & node stopped, 2 = node restarted, verifying
	local state=0
	[ -f "${FORK_HOLD_FILE}" ] && state=1
	log "Fork monitor started (state ${state})..."
	# First scan runs immediately (so a leftover fork hold is re-checked straight away),
	# then every FORK_SCAN_INTERVAL seconds
	local first=1
	while true; do
		[ ${first} -eq 1 ] && first=0 || sleep "${FORK_SCAN_INTERVAL}"
		log "Scanning for forks..."
		fork_scan

		if is_forked; then
			if [ ${state} -ne 1 ]; then
				log "Possible fork - re-checking in ${FORK_CONFIRM_DELAY}s before acting..."
				sleep "${FORK_CONFIRM_DELAY}"
				fork_scan
				if is_forked; then
					log "FORK CONFIRMED - disabling witness and stopping node (${PM2_NODE_NAME})"
					touch "${FORK_HOLD_FILE}"
					(cd "${NODE_DIR}" && timeout 60 node witness_action.js unregister) && local ures="succeeded" || local ures="FAILED - check the witness manually!"
					pm2 stop "${PM2_NODE_NAME}"
					state=1
					[ "${EMAIL_ON_FORK}" == "1" ] && send_email "FORK DETECTED - witness disabled, node stopped" "A fork was detected and confirmed by a second scan.

${SCAN_DIVERGENT} of ${#HE_RPC_NODES[@]} RPC nodes report a different head block hash (${SCAN_OK} agree).
Witness disable broadcast: ${ures}
Node ${PM2_NODE_NAME} has been stopped.

The monitor keeps scanning every ${FORK_SCAN_INTERVAL}s. If the head block matches the main chain again
(e.g. after restoring the database), it restarts the node and re-enables the witness once verified.
Fork scan details are in the monitor's log."
				else
					log "Fork NOT confirmed on re-check - no action taken"
				fi
			fi
		elif [ ${SCAN_OK} -ge 1 ]; then
			# Only treat as clean if at least one node actually agreed with us
			case ${state} in
				1)	log "Head block matches the main chain again - restarting node (${PM2_NODE_NAME}), witness held until next clean scan"
					pm2 start "${PM2_NODE_NAME}"
					state=2 ;;
				2)	log "Node verified on the main chain - releasing fork hold"
					rm -f "${FORK_HOLD_FILE}"
					state=0
					[ "${EMAIL_ON_FORK}" == "1" ] && send_email "fork cleared - node back on the main chain" "The node's head block matches the main chain again (${SCAN_OK} RPC nodes agree).
The fork hold has been released; the witness will be re-enabled once the node is in sync." ;;
			esac
		else
			log "Fork scan inconclusive (no RPC node could be compared) - no change"
		fi
	done
}

############################################################
## Start-up
############################################################
cd "${NODE_DIR}" || { echo "Cannot cd to ${NODE_DIR}"; exit 1; }

if [ "$1" == "--test-email" ]; then
	send_email "test e-mail" "This is a test e-mail from HE-AWM. If you can read this, notifications work." || exit 1
	wait; exit 0
fi

# Only one copy of the monitor at a time
exec 9>"${NODE_DIR}/.he-awm.lock"
flock -n 9 || { echo "HE-AWM is already running."; exit 1; }

# Stop the background fork monitor when this script exits
trap 'kill $(jobs -p) 2>/dev/null' EXIT
trap 'exit 0' INT TERM

# State
SIGNING_BLOCKS=-1          # -1 unknown, 0 disabled, 1 enabled (believed on-chain state)
GOOD_STREAK=0
BAD_STREAK=0
LAST_ACTION_TS=0
LAST_FAIL_TS=0
LAST_RECONCILE_TS=0
PING6_OK=1
PREV_NODE_STATUS=""
LAST_STREAMER_LINE=""
LAST_STREAMER_TS=$(date +%s)
BLOCKS_BEHIND=""
LAST_ROUND_INFO=""

if STATE=$(chain_witness_state); then
	SIGNING_BLOCKS=${STATE}
	log "On-chain witness state for ${WITNESS_NAME}: $([ "${STATE}" == "1" ] && echo ENABLED || echo DISABLED)"
else
	log "WARNING: could not read on-chain witness state; first decision will broadcast regardless"
fi
LAST_RECONCILE_TS=$(date +%s)

[ "${FORK_MONITOR_ENABLED}" == "1" ] && check_fork_monitor &

############################################################
## Main loop
############################################################
while true; do
	NOW=$(date +%s)
	HEALTH="unknown"   # good / bad / unknown
	REASON=""

	NODE_STATUS=$(node_status)
	if [ "${NODE_STATUS}" != "${PREV_NODE_STATUS}" ]; then
		log "Node (${PM2_NODE_NAME}) status: ${NODE_STATUS}"
		if [ "${NODE_STATUS}" == "online" ]; then
			# Fresh start: ignore old Streamer lines, give the node a grace period
			BLOCKS_BEHIND=""
			LAST_STREAMER_TS=${NOW}
		fi
		PREV_NODE_STATUS=${NODE_STATUS}
	fi

	# Read the log once per loop
	LOG_TAIL=$(tail -n "${LOG_TAIL_LINES}" "${NODE_APP_LOG}" 2>/dev/null)

	# Latest "Hive blockchain is N blocks ahead" line from the Streamer
	STREAMER_LINE=$(grep Streamer <<<"${LOG_TAIL}" | grep 'blocks ahead' | tail -n 1)
	if [ -n "${STREAMER_LINE}" ] && [ "${STREAMER_LINE}" != "${LAST_STREAMER_LINE}" ]; then
		LAST_STREAMER_LINE=${STREAMER_LINE}
		LAST_STREAMER_TS=${NOW}
		BLOCKS_BEHIND=$(grep -oE -- '-?[0-9]+ blocks ahead' <<<"${STREAMER_LINE}" | awk '{print $1}')
	fi
	STREAMER_AGE=$(( NOW - LAST_STREAMER_TS ))

	check_ipv6_comms

	# ---- Health decision (order matters) ----
	if [ -f "${FORK_HOLD_FILE}" ]; then
		HEALTH="bad"; REASON="fork hold active"
	elif [ "${NODE_STATUS}" != "online" ]; then
		HEALTH="bad"; REASON="node is ${NODE_STATUS}"
	elif [ "${PING6_OK}" == "0" ]; then
		HEALTH="bad"; REASON="no IPv6 connectivity"
	elif [ ${STREAMER_AGE} -gt ${STREAMER_STALE_SECONDS} ]; then
		HEALTH="bad"; REASON="no new Streamer output for ${STREAMER_AGE}s (stalled?)"
	elif [ -z "${BLOCKS_BEHIND}" ]; then
		HEALTH="unknown"; REASON="waiting for Streamer output"
	elif [ "${BLOCKS_BEHIND}" -ge "${DISABLE_AT}" ]; then
		HEALTH="bad"; REASON="${BLOCKS_BEHIND} blocks behind"
	else
		HEALTH="good"; REASON="${BLOCKS_BEHIND} blocks behind"
	fi

	case ${HEALTH} in
		good) BAD_STREAK=0; ((GOOD_STREAK++)) ;;
		bad)  GOOD_STREAK=0; ((BAD_STREAK++)) ;;
	esac

	# Round / signing info, printed only when it changes
	CURRENT_ROUND=$(grep P2P <<<"${LOG_TAIL}" | grep currentRound | tail -n 1 | cut -d " " -f 6)
	if [ -n "${CURRENT_ROUND}" ]; then
		ROUND_INFO=$(grep -F "${WITNESS_NAME}" <<<"${LOG_TAIL}" | grep -F "${CURRENT_ROUND}" | grep -E 'scheduled|signed' | tail -n 1)
		if [ -n "${ROUND_INFO}" ] && [ "${ROUND_INFO}" != "${LAST_ROUND_INFO}" ]; then
			log "Round[${CURRENT_ROUND}] ${ROUND_INFO}"
			LAST_ROUND_INFO=${ROUND_INFO}
		fi
	fi

	log "Witness[${SIGNING_BLOCKS}] ${HEALTH^^}: ${REASON} (good ${GOOD_STREAK}/${ENABLE_CONFIRM}, bad ${BAD_STREAK}/${DISABLE_CONFIRM})"

	# ---- Act ----
	SINCE_ACTION=$(( NOW - LAST_ACTION_TS ))
	if [ "${SIGNING_BLOCKS}" != "0" ] && [ ${BAD_STREAK} -ge ${DISABLE_CONFIRM} ] && [ $(( NOW - LAST_FAIL_TS )) -ge ${RETRY_DELAY} ]; then
		log "Disabling witness: ${REASON}"
		set_witness unregister
		if [ "${SIGNING_BLOCKS}" == "0" ]; then notify_disabled "${REASON}" "succeeded"; else notify_disabled "${REASON}" "FAILED - retrying"; fi
	elif [ "${SIGNING_BLOCKS}" != "1" ] && [ ${GOOD_STREAK} -ge ${ENABLE_CONFIRM} ] && [ ${SINCE_ACTION} -ge ${ENABLE_COOLDOWN} ]; then
		log "Enabling witness: ${REASON}"
		set_witness register
		[ "${EMAIL_ON_ENABLE}" == "1" ] && [ "${SIGNING_BLOCKS}" == "1" ] && send_email "witness re-enabled (${REASON})" "The witness ${WITNESS_NAME} was re-enabled. Node is ${REASON}."
	fi

	# ---- Periodically re-sync with the real on-chain state ----
	# (skipped shortly after an action, while the transaction is still being processed)
	if [ $(( NOW - LAST_RECONCILE_TS )) -ge ${RECONCILE_SECONDS} ] && [ $(( NOW - LAST_ACTION_TS )) -ge 120 ]; then
		LAST_RECONCILE_TS=${NOW}
		if STATE=$(chain_witness_state) && [ "${STATE}" != "${SIGNING_BLOCKS}" ]; then
			log "On-chain witness state is ${STATE}, local state was ${SIGNING_BLOCKS} - correcting"
			SIGNING_BLOCKS=${STATE}
		fi
	fi

	sleep "${CHECK_INTERVAL}"
done
