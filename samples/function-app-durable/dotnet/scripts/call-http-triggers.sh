#!/bin/bash

# Usage: call-http-triggers.sh [function-app-name]
#
# Shows what Durable Functions add to a function app, through the HTTP API of the extension: it starts orchestrations
# through the HTTP starter (StartOrchestration) and follows the links the check-status response returns.
#
#   1. HelloCities    function chaining: three activities in a sequence
#   2. FanOutFanIn    fan-out/fan-in: five activities in parallel and their total
#   3. DurableTimer   a durable timer of five seconds, then an activity
#   4. ApprovalWorkflow, approved    an external event, raised through the sendEventPostUri link, wins the race with the timer
#   5. ApprovalWorkflow, timed out   the timer wins the race when no event comes
#   6. ApprovalWorkflow, terminated  an instance ended through the terminatePostUri link
#   7. the purge of an instance through the purgeHistoryDeleteUri link
#
# The function app to call is the one named by the first argument, else by FUNCTION_APP_NAME, else the only function app in the
# sample's resource group (PREFIX) or in the subscription. Name it when several are deployed.
#
# An orchestration is a sequence of messages through the queues of the task hub in the storage account of the app, and a
# timer fires at the next poll of the queues, which backs off up to thirty seconds when the hub is idle: every wait is a
# bounded poll (RETRY_COUNT attempts, SLEEP seconds apart).

RETRY_COUNT="${RETRY_COUNT:-60}"
SLEEP="${SLEEP:-5}"
HTTP_STATUS=""
HTTP_BODY=""
FUNCTION_KEY_HEADER=()

# Call a URL and keep the status code and the body of the answer in HTTP_STATUS and HTTP_BODY
# $1: the HTTP method
# $2: the URL
# $3: the body, if any (JSON)
http_call() {
	local method="$1"
	local url="$2"
	local body="$3"
	local response
	local args=(--max-time 120 -s -w $'\n%{http_code}' -X "$method" "${FUNCTION_KEY_HEADER[@]}")

	if [ -n "$body" ]; then
		args+=(-H "Content-Type: application/json" -d "$body")
	fi

	response=$(curl "${args[@]}" "$url")
	HTTP_STATUS="${response##*$'\n'}"
	HTTP_BODY="${response%$'\n'*}"
}

# Start an orchestration through the HTTP starter until the function app answers 202 (the Functions host can take a
# while to be ready after a deployment), and keep the check-status response in CHECK_STATUS
# $1: the name of the orchestrator
# $2: the JSON input of the orchestrator, if any
# $3: the instance id, if any
start_orchestration() {
	local orchestrator="$1"
	local input="$2"
	local instance_id="$3"
	local url="$BASE_URL/api/orchestrators/$orchestrator"
	local attempt

	if [ -n "$instance_id" ]; then
		url="$url?instanceId=$instance_id"
	fi

	for attempt in $(seq 1 "$RETRY_COUNT"); do
		http_call POST "$url" "$input"
		if [[ $HTTP_STATUS == 202 ]]; then
			CHECK_STATUS="$HTTP_BODY"
			# The system key of the extension is the code query parameter of every link: it is not printed
			echo "Orchestration [$orchestrator] started with the instance id [$(jq -r .id <<<"$CHECK_STATUS")]. Check-status response:"
			jq 'map_values(sub("code=[^&]*"; "code=<system key>"))' <<<"$CHECK_STATUS"
			return 0
		fi
		if [ "$attempt" -lt "$RETRY_COUNT" ]; then
			echo "Attempt $attempt of $RETRY_COUNT: the starter of [$orchestrator] answered [$HTTP_STATUS]. Waiting [$SLEEP] seconds before retry..."
			sleep "$SLEEP"
		fi
	done

	echo "Error: the starter of [$orchestrator] still answers [$HTTP_STATUS] after $RETRY_COUNT attempts: $HTTP_BODY"
	exit 1
}

# Read the status of an instance through its statusQueryGetUri link until its runtime status is one of the given
# statuses, and keep the status document in STATUS_DOCUMENT. The extension answers 202 while the instance is Pending or
# Running, and 200 once it is Completed, Failed or Terminated.
# $1: the statusQueryGetUri link
# $2: the runtime statuses to wait for, separated by spaces
# $3: the custom status to wait for, if any
wait_for_status() {
	local status_uri="$1"
	local statuses="$2"
	local custom_status="$3"
	local attempt runtime_status

	for attempt in $(seq 1 "$RETRY_COUNT"); do
		http_call GET "$status_uri"
		runtime_status=$(jq -r '.runtimeStatus // empty' <<<"$HTTP_BODY" 2>/dev/null)
		if [[ " $statuses " == *" $runtime_status "* ]] \
			&& { [ -z "$custom_status" ] || [[ $(jq -r '.customStatus // empty' <<<"$HTTP_BODY") == "$custom_status" ]]; }; then
			STATUS_DOCUMENT="$HTTP_BODY"
			echo "Status of the instance [$(jq -r .instanceId <<<"$STATUS_DOCUMENT")]:"
			jq . <<<"$STATUS_DOCUMENT"
			return 0
		fi
		if [ "$attempt" -lt "$RETRY_COUNT" ]; then
			echo "Attempt $attempt of $RETRY_COUNT: the instance is [${runtime_status:-unknown}] (HTTP $HTTP_STATUS). Waiting [$SLEEP] seconds before retry..."
			sleep "$SLEEP"
		fi
	done

	echo "Error: the instance is still [${runtime_status:-unknown}] after $RETRY_COUNT attempts; expected [$statuses]: $HTTP_BODY"
	exit 1
}

# Check that a jq expression is true of the status document of an instance
# $1: what is checked
# $2: the jq expression
check_status_document() {
	if jq -e "$2" <<<"$STATUS_DOCUMENT" >/dev/null; then
		echo "OK: $1"
	else
		echo "Error: $1 is not true of the status document"
		exit 1
	fi
}

call_http_trigger_functions() {
	# The function app to call: the one the caller named, else the only one in the sample's resource group or the
	# subscription
	function_app_name="$1"
	if [ -z "$function_app_name" ]; then
		if [ -n "$PREFIX" ]; then
			# The samples runner gives every sample its own PREFIX, while the resource group of the sample before
			# can still be being deleted: look only in this sample's resource group
			echo "Getting the name of the only function app in the [${PREFIX}-rg] resource group..."
			function_app_count=$(az functionapp list --resource-group "${PREFIX}-rg" --query "length(@)" --output tsv)
			function_app_name=$(az functionapp list --resource-group "${PREFIX}-rg" --query "[0].name" --output tsv)
		else
			echo "Getting the name of the only function app in the subscription..."
			function_app_count=$(az functionapp list --query "length(@)" --output tsv)
			function_app_name=$(az functionapp list --query "[0].name" --output tsv)
		fi
		if [ "$function_app_count" != "1" ]; then
			echo "Error: Found [${function_app_count:-0}] function apps; name the one to call: $0 <function-app-name>"
			exit 1
		fi
	fi

	if [ -n "$function_app_name" ]; then
		echo "Function app [$function_app_name] successfully retrieved."
	else
		echo "Error: No function app found"
		exit 1
	fi

	# Get the resource group name
	echo "Getting resource group name for function app [$function_app_name]..."
	resource_group_name=$(az functionapp list --query "[?name=='${function_app_name}'] | [0].resourceGroup" --output tsv)

	if [ -n "$resource_group_name" ]; then
		echo "Resource group [$resource_group_name] successfully retrieved."
	else
		echo "Error: No resource group found for function app [$function_app_name]"
		exit 1
	fi

	# Get the the default host name of the function app
	echo "Getting the default host name of the function app [$function_app_name]..."
	function_host_name=$(az functionapp show \
		--name "$function_app_name" \
		--resource-group "$resource_group_name" \
		--query 'defaultHostName' \
		--output tsv | tr -d '\r')

	if [ -n "$function_host_name" ]; then
		echo "Function app default host name [$function_host_name] successfully retrieved."
	else
		echo "Error: No function app default host name found"
		exit 1
	fi

	# The LocalStack emulator serves the function app over HTTP on its host name, which carries the port of the
	# emulator. On Azure, call it over HTTPS with the default function key, which the Function authorization level of
	# the HTTP starter requires; the management links of the extension carry the system key of the extension in their
	# code query parameter.
	cloud_name=$(az cloud show --query name --output tsv | tr -d '\r')
	if [[ $cloud_name != "LocalStack" ]]; then
		BASE_URL="https://$function_host_name"
		# Azure reads the keys from the Functions host, which can answer with a timeout while it starts after a
		# deployment: ask again until it returns the default key
		local attempt function_key=""
		for attempt in $(seq 1 "$RETRY_COUNT"); do
			function_key=$(az functionapp keys list \
				--name "$function_app_name" \
				--resource-group "$resource_group_name" \
				--query 'functionKeys.default' \
				--output tsv 2>/dev/null | tr -d '\r')
			[ -n "$function_key" ] && break
			if [ "$attempt" -lt "$RETRY_COUNT" ]; then
				echo "Attempt $attempt of $RETRY_COUNT: no default function key yet for function app [$function_app_name]. Waiting [$SLEEP] seconds before retry..."
				sleep "$SLEEP"
			fi
		done
		if [ -z "$function_key" ]; then
			echo "Error: No default function key found for function app [$function_app_name]"
			exit 1
		fi
		FUNCTION_KEY_HEADER=(-H "x-functions-key: $function_key")
	else
		BASE_URL="http://$function_host_name"
	fi

	# 1. Function chaining
	echo -e "\n[1] HelloCities: function chaining, three activities in a sequence via [$BASE_URL]..."
	start_orchestration HelloCities
	wait_for_status "$(jq -r .statusQueryGetUri <<<"$CHECK_STATUS")" "Completed"
	check_status_document "the output holds the three greetings in order" \
		'.output == ["Hello Tokyo!", "Hello Seattle!", "Hello London!"]'

	# 2. Fan-out/fan-in
	echo -e "\n[2] FanOutFanIn: five activities in parallel and the total of their results..."
	start_orchestration FanOutFanIn 5
	wait_for_status "$(jq -r .statusQueryGetUri <<<"$CHECK_STATUS")" "Completed"
	check_status_document "the output holds the five squares and their total" \
		'.output == {"results": [1, 4, 9, 16, 25], "total": 55}'

	# 3. Durable timer
	echo -e "\n[3] DurableTimer: a durable timer of five seconds, then an activity..."
	start_orchestration DurableTimer 5
	wait_for_status "$(jq -r .statusQueryGetUri <<<"$CHECK_STATUS")" "Completed"
	check_status_document "the timer fired and the activity greeted" \
		'.output == {"slept_seconds": 5, "greeting": "Hello Timer!"} and .customStatus == "awake"'
	check_status_document "the timer held the instance for at least four seconds" \
		'((.lastUpdatedTime | fromdateiso8601) - (.createdTime | fromdateiso8601)) >= 4'

	# 4. External event: the human interaction pattern, approved in time
	echo -e "\n[4] ApprovalWorkflow: waiting for the Approval event, which the sendEventPostUri link raises..."
	start_orchestration ApprovalWorkflow '{"timeout_seconds": 300}'
	approved_status_uri=$(jq -r .statusQueryGetUri <<<"$CHECK_STATUS")
	send_event_uri=$(jq -r .sendEventPostUri <<<"$CHECK_STATUS")
	wait_for_status "$approved_status_uri" "Running" "waiting-for-approval"
	echo "Raising the Approval event..."
	http_call POST "${send_event_uri/\{eventName\}/Approval}" '{"approved": true, "by": "sample"}'
	if [[ $HTTP_STATUS != 202 ]]; then
		echo "Error: raising the Approval event answered [$HTTP_STATUS]: $HTTP_BODY"
		exit 1
	fi
	wait_for_status "$approved_status_uri" "Completed"
	check_status_document "the event won the race with the timer and its payload is the output" \
		'.output == {"outcome": "approved", "payload": {"approved": true, "by": "sample"}}'

	# 5. The timer wins when no event comes
	echo -e "\n[5] ApprovalWorkflow: no event comes, the timer of five seconds wins the race..."
	start_orchestration ApprovalWorkflow '{"timeout_seconds": 5}'
	wait_for_status "$(jq -r .statusQueryGetUri <<<"$CHECK_STATUS")" "Completed"
	check_status_document "the timer won the race" '.output == {"outcome": "timed-out"}'

	# 6. Terminate an instance through its management link
	echo -e "\n[6] ApprovalWorkflow: terminate an instance that waits, through the terminatePostUri link..."
	start_orchestration ApprovalWorkflow '{"timeout_seconds": 300}'
	terminated_status_uri=$(jq -r .statusQueryGetUri <<<"$CHECK_STATUS")
	terminate_uri=$(jq -r .terminatePostUri <<<"$CHECK_STATUS")
	purge_uri=$(jq -r .purgeHistoryDeleteUri <<<"$CHECK_STATUS")
	wait_for_status "$terminated_status_uri" "Running" "waiting-for-approval"
	http_call POST "${terminate_uri/\{text\}/terminated-by-the-sample}"
	if [[ $HTTP_STATUS != 202 ]]; then
		echo "Error: terminating the instance answered [$HTTP_STATUS]: $HTTP_BODY"
		exit 1
	fi
	wait_for_status "$terminated_status_uri" "Terminated"

	# 7. Purge the history of the terminated instance through its management link
	echo -e "\n[7] Purge the history of the terminated instance through the purgeHistoryDeleteUri link..."
	http_call DELETE "$purge_uri"
	if [[ $HTTP_STATUS != 200 ]]; then
		echo "Error: purging the instance answered [$HTTP_STATUS]: $HTTP_BODY"
		exit 1
	fi
	echo "Purge answer:"
	jq . <<<"$HTTP_BODY"
	http_call GET "$terminated_status_uri"
	if [[ $HTTP_STATUS == 404 ]]; then
		echo "OK: the purged instance is gone"
	else
		echo "Error: the status of the purged instance answered [$HTTP_STATUS]: $HTTP_BODY"
		exit 1
	fi

	echo -e "\nAll the orchestrations of the [$function_app_name] function app ran to the expected end."
}

call_http_trigger_functions "${1:-${FUNCTION_APP_NAME:-}}"
