#!/bin/bash

# Usage: call-http-triggers.sh [function-app-name]
#
# Runs the demo of the Durable Functions sample against the deployed function app: it starts orchestrations through the
# HTTP starter (POST /api/start/{orchestrator}), follows the status links that the 202 response returns, and drives
# the instance status and management HTTP API of the Durable Functions extension:
#
#   1. an activity chain (hello_sequence), started through the function host name, the IP address of the container of
#      the function app and the host port of the container, when the emulator runs the app in a container;
#   2. fan-out/fan-in (fan_out_fan_in): five activities that run in parallel and are joined;
#   3. a durable timer (timer_wait): the instance stays Running for five seconds and then completes by itself;
#   4. an external event (approval_gate): the instance waits for the Approval event, which the script raises through
#      the sendEventPostUri link, and completes with the payload of the event;
#   5. a timeout (approval_gate): the same orchestrator, raced against a timer of five seconds, with no event raised;
#   6. the management API: the query of the instances, the termination of a waiting instance through the
#      terminatePostUri link and its purge through the purgeHistoryDeleteUri link.
#
# The function app to call is the one named by the first argument, else by FUNCTION_APP_NAME, else the only function app in the
# subscription. Name it when several are deployed.

get_docker_container_name_by_prefix() {
	local app_prefix="$1"
	local container_name

	# Check if Docker is running
	if ! docker info >/dev/null 2>&1; then
		echo "Error: Docker is not running" >&2
		return 1
	fi

	echo "Looking for containers with names starting with [$app_prefix]..." >&2

	# Find the container using grep
	container_name=$(docker ps --format "{{.Names}}" | grep "^${app_prefix}" | head -1)

	if [ -z "$container_name" ]; then
		echo "Error: No running container found with name starting with [$app_prefix]" >&2
		return 1
	fi

	echo "Found matching container [$container_name]" >&2
	echo "$container_name"
}

get_docker_container_ip_address_by_name() {
	local container_name="$1"
	local ip_address

	if [ -z "$container_name" ]; then
		echo "Error: Container name is required" >&2
		return 1
	fi

	# Get IP address
	ip_address=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$container_name")

	if [ -z "$ip_address" ]; then
		echo "Error: Container [$container_name] has no IP address assigned" >&2
		return 1
	fi

	echo "$ip_address"
}

get_docker_container_port_mapping() {
	local container_name="$1"
	local container_port="$2"
	local host_port

	if [ -z "$container_name" ] || [ -z "$container_port" ]; then
		echo "Error: Container name and container port are required" >&2
		return 1
	fi

	# Get host port mapping
	host_port=$(docker inspect -f "{{(index (index .NetworkSettings.Ports \"${container_port}/tcp\") 0).HostPort}}" "$container_name")

	if [ -z "$host_port" ]; then
		echo "Error: No host port mapping found for container [$container_name] port [$container_port]" >&2
		return 1
	fi

	echo "$host_port"
}

get_docker_container_app_port() {
	local container_name="$1"
	local container_port

	if [ -z "$container_name" ]; then
		echo "Error: Container name is required" >&2
		return 1
	fi

	# The emulator publishes the port the app listens on in its container, which is not necessarily 80:
	# an app listens on the port its WEBSITES_PORT app setting names. Read it from the container.
	container_port=$(docker inspect -f '{{range $port, $bindings := .NetworkSettings.Ports}}{{if $bindings}}{{println $port}}{{end}}{{end}}' "$container_name" | grep '/tcp$' | head -n 1)
	container_port="${container_port%/tcp}"

	if [ -z "$container_port" ]; then
		echo "Error: Container [$container_name] publishes no TCP port" >&2
		return 1
	fi

	echo "$container_port"
}


# The attempts and the seconds between them that the script gives the function host to answer the starter after a
# deployment (RETRY_COUNT, SLEEP), and the instances to reach a status (POLL_COUNT, POLL_SLEEP)
RETRY_COUNT="${RETRY_COUNT:-30}"
SLEEP="${SLEEP:-10}"
POLL_COUNT="${POLL_COUNT:-90}"
POLL_SLEEP="${POLL_SLEEP:-2}"
BODY_FILE=$(mktemp)
trap 'rm -f "$BODY_FILE"' EXIT

# Send an HTTP request; sets HTTP_STATUS and HTTP_BODY
# $1: the method
# $2: the URL
# $3: the JSON body of a POST request (empty when not given)
request() {
	local method=$1
	local url=$2
	local data=${3-}
	local args=(--max-time 60 -s -o "$BODY_FILE" -w "%{http_code}" -X "$method")

	if [[ $method == "POST" ]]; then
		args+=(-H "Content-Type: application/json" --data-binary "$data")
	fi
	HTTP_STATUS=$(curl "${args[@]}" "$url")
	HTTP_BODY=$(cat "$BODY_FILE")
}

# Start an orchestration through the HTTP starter, retrying while the function host, which starts after a deployment,
# does not answer 202 yet; sets STATUS_URI, SEND_EVENT_URI, TERMINATE_URI, PURGE_URI and INSTANCE_ID from the
# check-status response
# $1: the base URL of the function app
# $2: the name of the orchestrator
# $3: the JSON input of the orchestration (none when not given)
start_orchestration() {
	local base_url=$1
	local orchestrator=$2
	local input=${3-}
	local attempt

	echo "Starting orchestration [$orchestrator] with input [${input:-none}] via [$base_url/api/start/$orchestrator]..."
	for attempt in $(seq 1 "$RETRY_COUNT"); do
		request POST "$base_url/api/start/$orchestrator" "$input"
		if [[ $HTTP_STATUS == 202 ]]; then
			# The names of the links start with a capital letter in the response of the .NET isolated worker
			HTTP_BODY=$(jq 'with_entries(.key |= (.[0:1] | ascii_downcase) + .[1:])' <<<"$HTTP_BODY")
			INSTANCE_ID=$(jq -r '.id' <<<"$HTTP_BODY")
			STATUS_URI=$(jq -r '.statusQueryGetUri' <<<"$HTTP_BODY")
			SEND_EVENT_URI=$(jq -r '.sendEventPostUri' <<<"$HTTP_BODY")
			TERMINATE_URI=$(jq -r '.terminatePostUri' <<<"$HTTP_BODY")
			PURGE_URI=$(jq -r '.purgeHistoryDeleteUri' <<<"$HTTP_BODY")
			echo "Orchestration instance [$INSTANCE_ID] accepted (202). Check-status response:"
			jq . <<<"$HTTP_BODY"
			return 0
		fi
		if [ "$attempt" -lt "$RETRY_COUNT" ]; then
			echo "Attempt $attempt of $RETRY_COUNT: the starter answered [$HTTP_STATUS]. Waiting [$SLEEP] seconds before retry..."
			sleep "$SLEEP"
		fi
	done

	echo "Error: the starter of [$orchestrator] did not answer 202 after $RETRY_COUNT attempts (last status [$HTTP_STATUS])"
	exit 1
}

# Run the activity chain through an address of the container of the function app. The address is skipped, with a note,
# when this machine cannot connect to it at all, as when the Docker daemon runs on another machine than the script: the
# whole demo has already run through the function host name, which the emulator resolves.
# $1: the base URL of the function app
run_chain_if_reachable() {
	local base_url=$1

	if [ "$(curl --max-time 10 -s -o /dev/null -w "%{http_code}" "$base_url/")" == "000" ]; then
		echo "Note: [$base_url] cannot be reached from this machine (no connection), so the address is skipped."
		return 0
	fi
	start_orchestration "$base_url" hello_sequence
	wait_for_status "$STATUS_URI" Completed
	check_output '["Hello Tokyo!","Hello Seattle!","Hello London!"]'
}

# Poll the status link of an instance until it reaches a runtime status (and, when given, a custom status); sets
# HTTP_BODY to the status document. The status link answers 202 while the instance is running and 200 once it is done.
# $1: the status link
# $2: the runtime status to reach
# $3: the custom status to reach (any when not given)
wait_for_status() {
	local status_uri=$1
	local expected=$2
	local expected_custom=${3-}
	local attempt runtime_status custom_status

	for attempt in $(seq 1 "$POLL_COUNT"); do
		request GET "$status_uri"
		runtime_status=$(jq -r '.runtimeStatus // empty' <<<"$HTTP_BODY" 2>/dev/null)
		custom_status=$(jq -r '.customStatus // empty' <<<"$HTTP_BODY" 2>/dev/null)
		if [[ $runtime_status == "$expected" && ( -z $expected_custom || $custom_status == "$expected_custom" ) ]]; then
			echo "Instance reached runtime status [$runtime_status] after $attempt poll(s) (HTTP $HTTP_STATUS)"
			return 0
		fi
		if [[ $runtime_status =~ ^(Completed|Failed|Terminated)$ ]]; then
			echo "Error: the instance ended with runtime status [$runtime_status] instead of [$expected]"
			jq . <<<"$HTTP_BODY"
			exit 1
		fi
		sleep "$POLL_SLEEP"
	done

	echo "Error: the instance did not reach runtime status [$expected] after $POLL_COUNT polls (last [${runtime_status:-none}], HTTP $HTTP_STATUS)"
	exit 1
}

# Check that the output of the instance in HTTP_BODY is the expected JSON value, and print the status document
# $1: the expected output, as JSON
check_output() {
	local expected=$1

	if [[ $(jq -c '.output' <<<"$HTTP_BODY") != "$(jq -c . <<<"$expected")" ]]; then
		echo "Error: the output is [$(jq -c '.output' <<<"$HTTP_BODY")] instead of [$expected]"
		exit 1
	fi
	jq '{instanceId, name, runtimeStatus, customStatus, input, output, createdTime, lastUpdatedTime}' <<<"$HTTP_BODY"
}

# Check an HTTP status
# $1: the operation
# $2: the expected status
check_status() {
	if [[ $HTTP_STATUS != "$2" ]]; then
		echo "Error: $1 answered [$HTTP_STATUS] instead of [$2]: $HTTP_BODY"
		exit 1
	fi
	echo "$1 answered [$HTTP_STATUS]"
}

# The orchestrations of the demo, run against one base URL of the function app
# $1: the base URL of the function app
run_demo() {
	local base_url=$1
	local webhook_query webhook_base

	# 1. Function chaining: three activities, one after the other
	echo -e "\n== 1. Activity chain (hello_sequence) =="
	start_orchestration "$base_url" hello_sequence
	wait_for_status "$STATUS_URI" Completed
	check_output '["Hello Tokyo!","Hello Seattle!","Hello London!"]'

	# The management API of the extension: the status link names its base URL, its task hub and its connection
	webhook_base="${STATUS_URI%%/instances/*}"
	webhook_query="${STATUS_URI#*\?}"
	echo "Durable Functions management API: [$webhook_base] (task hub and connection: [${webhook_query%%&code=*}])"

	# 2. Fan-out/fan-in: five parallel activities, joined
	echo -e "\n== 2. Fan-out/fan-in (fan_out_fan_in) =="
	start_orchestration "$base_url" fan_out_fan_in 5
	wait_for_status "$STATUS_URI" Completed
	check_output '{"results":[1,4,9,16,25],"total":55}'
	request GET "$STATUS_URI&showHistory=true"
	echo "History events of the fan-out: $(jq -c '[.historyEvents[].EventType] | group_by(.) | map({(.[0]): length}) | add' <<<"$HTTP_BODY")"

	# 3. Durable timer: Running until it fires, with no request from the client
	echo -e "\n== 3. Durable timer (timer_wait) =="
	start_orchestration "$base_url" timer_wait 5
	request GET "$STATUS_URI"
	echo "Status right after the start: [$(jq -r '.runtimeStatus' <<<"$HTTP_BODY")] (HTTP $HTTP_STATUS)"
	wait_for_status "$STATUS_URI" Completed
	check_output '"timer-fired"'

	# 4. External event: the instance waits for the Approval event until the script raises it
	echo -e "\n== 4. External event (approval_gate) =="
	start_orchestration "$base_url" approval_gate '{"timeout_seconds": 300}'
	wait_for_status "$STATUS_URI" Running waiting-for-approval
	echo "Raising the Approval event through [${SEND_EVENT_URI//\{eventName\}/Approval}]..."
	request POST "${SEND_EVENT_URI//\{eventName\}/Approval}" '{"approved": true, "by": "tester"}'
	check_status "The event" 202
	wait_for_status "$STATUS_URI" Completed
	check_output '{"outcome":"approved","payload":{"approved":true,"by":"tester"}}'

	# 5. Timeout: the timer wins the race when no event arrives
	echo -e "\n== 5. Timeout of the external event (approval_gate) =="
	start_orchestration "$base_url" approval_gate '{"timeout_seconds": 5}'
	wait_for_status "$STATUS_URI" Completed
	check_output '{"outcome":"timed-out"}'

	# 6. Management API: query, terminate and purge
	echo -e "\n== 6. Management API: query, terminate and purge =="
	start_orchestration "$base_url" approval_gate '{"timeout_seconds": 300}'
	wait_for_status "$STATUS_URI" Running waiting-for-approval
	request GET "$webhook_base/instances?$webhook_query&runtimeStatus=Running&top=10"
	check_status "The query of the running instances" 200
	if ! jq -e --arg id "$INSTANCE_ID" 'any(.[]; .instanceId == $id)' <<<"$HTTP_BODY" >/dev/null; then
		echo "Error: the running instance [$INSTANCE_ID] is not in the query result"
		exit 1
	fi
	echo "Running instances: $(jq -c '[.[] | {instanceId, name, runtimeStatus}]' <<<"$HTTP_BODY")"
	request POST "${TERMINATE_URI//\{text\}/stopped-by-the-demo}"
	check_status "The termination" 202
	wait_for_status "$STATUS_URI" Terminated
	check_output '"stopped-by-the-demo"'
	request DELETE "$PURGE_URI"
	check_status "The purge" 200
	echo "Purge result: $HTTP_BODY"
	request GET "$STATUS_URI"
	check_status "The status of the purged instance" 404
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
		--output tsv)

	if [ -n "$function_host_name" ]; then
		echo "Function app default host name [$function_host_name] successfully retrieved."
	else
		echo "Error: No function app default host name found"
		exit 1
	fi

	# Only the LocalStack emulator runs the function app in a Docker container on this machine and serves it over HTTP.
	# On Azure, call the functions on the default host name over HTTPS: the starter and the status links need no key,
	# since the starter is anonymous and the links carry the system key of the Durable Functions extension.
	cloud_name=$(az cloud show --query name --output tsv | tr -d '\r')
	if [[ $cloud_name != "LocalStack" ]]; then
		echo -e "\nRunning the demo via function hostname [$function_host_name] on [$cloud_name]..."
		run_demo "https://$function_host_name"
		return 0
	fi

	# Get the Docker container name
	echo "Finding container name with prefix [ls-$function_app_name]..."
	container_name=$(get_docker_container_name_by_prefix "ls-$function_app_name")

	if [ $? -eq 0 ] && [ -n "$container_name" ]; then
		echo "Container [$container_name] found successfully"
	else
		echo "Failed to get container name"
		exit 1
	fi

	# Get the container IP address
	echo "Getting IP address for container [$container_name]..."
	container_ip=$(get_docker_container_ip_address_by_name "$container_name")

	if [ $? -eq 0 ] && [ -n "$container_ip" ]; then
		echo "IP address [$container_ip] retrieved successfully for container [$container_name]"
	else
		echo "Failed to get container IP address"
		exit 1
	fi

	# Get the port the function app listens on in its container
	echo "Getting the port the function app listens on in container [$container_name]..."
	container_port=$(get_docker_container_app_port "$container_name")

	if [ $? -eq 0 ] && [ -n "$container_port" ]; then
		echo "Function app listens on port [$container_port] in container [$container_name]"
	else
		echo "Failed to get the port the function app listens on in container [$container_name]"
	fi

	# Get the host port mapped to it
	echo "Getting the host port mapped to port [$container_port] in container [$container_name]..."
	host_port=$(get_docker_container_port_mapping "$container_name" "$container_port")

	if [ $? -eq 0 ] && [ -n "$host_port" ]; then
		echo "Mapped host port [$host_port] retrieved successfully for container [$container_name]"
	else
		echo "Failed to get mapped host port for container [$container_name]"
		exit 1
	fi

	# The whole demo runs via the function host name. The first orchestration is also started via the IP address of the
	# container and via the host port: the check-status links of each name the address the request came to.
	echo -e "\nRunning the demo via function hostname [$function_host_name]..."
	run_demo "http://$function_host_name"

	echo -e "\nStarting an orchestration via container IP address [$container_ip]..."
	run_chain_if_reachable "http://$container_ip:$container_port"

	echo -e "\nStarting an orchestration via host port [$host_port]..."
	run_chain_if_reachable "http://localhost:$host_port"
}

call_http_trigger_functions "${1:-${FUNCTION_APP_NAME:-}}"
