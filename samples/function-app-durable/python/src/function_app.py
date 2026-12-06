"""Durable Functions on Azure Functions: an HTTP starter, orchestrators, activities, a timer and an external event.

The app shows what the Durable Functions extension adds to Azure Functions, in the Python v2 programming model:

* ``StartOrchestration`` (HTTP POST ``/api/orchestrators/{functionName}``, Durable client binding): the HTTP starter. It
  starts the orchestrator the path names, with the JSON body as its input, and answers 202 with the check-status
  response, whose links are the instance status and management HTTP API of the extension (status query, send event,
  terminate, suspend, resume, restart, purge);
* ``ScheduledHello`` (timer trigger, every minute and at startup, Durable client binding): starts the ``HelloCities``
  orchestration by itself, so that the app is busy without a caller;
* ``HelloCities`` (orchestrator): function chaining, three activity calls in a sequence;
* ``FanOutFanIn`` (orchestrator): fan-out/fan-in, an activity per number of the input in parallel and the sum of the
  results;
* ``DurableTimer`` (orchestrator): a durable timer, then an activity;
* ``ApprovalWorkflow`` (orchestrator): an external event raced against a durable timer, the human interaction pattern;
* ``SayHello`` and ``SquareNumber`` (activities): the work the orchestrators schedule.

The task hub, which holds the state of every instance, lives in the storage account of the app (``AzureWebJobsStorage``),
as queues, tables and blob containers named after the hub of the ``TASK_HUB_NAME`` app setting.
"""

import logging
import os
from datetime import timedelta

import azure.durable_functions as df
import azure.functions as func
from opentelemetry import metrics

# The logger of the functions. With the APPLICATIONINSIGHTS_CONNECTION_STRING app setting, telemetryMode set to
# OpenTelemetry in host.json and PYTHON_APPLICATIONINSIGHTS_ENABLE_TELEMETRY set to true, the Python worker sends to
# Application Insights the records of the logger that PYTHON_APPLICATIONINSIGHTS_LOGGER_NAME names (traces), the
# exceptions it logs, the custom events and the custom metric below.
LOGGER_NAME = "function_app"
logger = logging.getLogger(LOGGER_NAME)
logger.setLevel(logging.INFO)

# The custom metric: the number of orchestrations started, by the source that started them (http, timer) and by
# orchestrator (customMetrics table)
orchestrations_started = metrics.get_meter(LOGGER_NAME).create_counter(
    "orchestrations_started",
    unit="{orchestration}",
    description="The number of orchestrations started, by source and orchestrator.",
)

CITIES = ("Tokyo", "Seattle", "London")
DEFAULT_FAN_OUT_COUNT = 5
DEFAULT_TIMER_SECONDS = 5
DEFAULT_APPROVAL_TIMEOUT_SECONDS = 120

app = df.DFApp(http_auth_level=func.AuthLevel.FUNCTION)


def track_orchestration_started(source: str, orchestrator: str, instance_id: str) -> None:
    """Send the OrchestrationStarted custom event (customEvents table) and count the orchestration in the custom
    metric."""
    # The worker sends a log record that carries the microsoft.custom_event.name attribute as a custom event named after
    # its value, with the other attributes as its custom dimensions
    logger.info(
        f"OrchestrationStarted: {orchestrator} {instance_id}",
        extra={
            "microsoft.custom_event.name": "OrchestrationStarted",
            "orchestration.name": orchestrator,
            "orchestration.id": instance_id,
            "orchestration.source": source,
        },
    )
    orchestrations_started.add(1, {"source": source, "orchestrator": orchestrator})


# ------------------------------------------------------------------------------------------------------------------
# Clients: the HTTP starter and the timer
# ------------------------------------------------------------------------------------------------------------------


@app.function_name(name="StartOrchestration")
@app.route(route="orchestrators/{functionName}", methods=["POST"])
@app.durable_client_input(client_name="client")
async def start_orchestration(req: func.HttpRequest, client: df.DurableOrchestrationClient) -> func.HttpResponse:
    """Start the orchestrator the path names. The optional JSON body is its input, and the optional instanceId query
    parameter its instance id. The answer is 202 with the check-status response: its Location header and statusQueryGetUri
    point to the status of the instance, and the other links manage it."""
    function_name = req.route_params["functionName"]
    try:
        client_input = req.get_json()
    except ValueError:
        client_input = None
    instance_id = await client.start_new(function_name, req.params.get("instanceId"), client_input)
    logger.info("[StartOrchestration] Started orchestration %s with id = %s.", function_name, instance_id)
    track_orchestration_started("http", function_name, instance_id)
    return client.create_check_status_response(req, instance_id)


@app.function_name(name="ScheduledHello")
@app.timer_trigger(schedule="%TIMER_SCHEDULE%", arg_name="timer", run_on_startup=True)
@app.durable_client_input(client_name="client")
async def scheduled_hello(timer: func.TimerRequest, client: df.DurableOrchestrationClient) -> None:
    """Start the HelloCities orchestration, every minute and when the host starts."""
    instance_id = await client.start_new("HelloCities")
    logger.info("[ScheduledHello] Started orchestration HelloCities with id = %s.", instance_id)
    track_orchestration_started("timer", "HelloCities", instance_id)


# ------------------------------------------------------------------------------------------------------------------
# Orchestrators
# ------------------------------------------------------------------------------------------------------------------


@app.function_name(name="HelloCities")
@app.orchestration_trigger(context_name="context")
def hello_cities(context: df.DurableOrchestrationContext):
    """Function chaining: call the SayHello activity for each city, one after the other, and return the greetings."""
    greetings = []
    for city in CITIES:
        greeting = yield context.call_activity("SayHello", city)
        greetings.append(greeting)
    return greetings


@app.function_name(name="FanOutFanIn")
@app.orchestration_trigger(context_name="context")
def fan_out_fan_in(context: df.DurableOrchestrationContext):
    """Fan-out/fan-in: call the SquareNumber activity for each number from 1 to the input in parallel, wait for all of
    them, and return the squares and their total."""
    count = context.get_input() or DEFAULT_FAN_OUT_COUNT
    squares = yield context.task_all([context.call_activity("SquareNumber", number) for number in range(1, count + 1)])
    return {"results": squares, "total": sum(squares)}


@app.function_name(name="DurableTimer")
@app.orchestration_trigger(context_name="context")
def durable_timer(context: df.DurableOrchestrationContext):
    """A durable timer: sleep for the number of seconds of the input, then call the SayHello activity. The orchestrator
    is unloaded while the timer runs."""
    seconds = context.get_input() or DEFAULT_TIMER_SECONDS
    context.set_custom_status("sleeping")
    yield context.create_timer(context.current_utc_datetime + timedelta(seconds=seconds))
    context.set_custom_status("awake")
    greeting = yield context.call_activity("SayHello", "Timer")
    return {"slept_seconds": seconds, "greeting": greeting}


@app.function_name(name="ApprovalWorkflow")
@app.orchestration_trigger(context_name="context")
def approval_workflow(context: df.DurableOrchestrationContext):
    """Human interaction: wait for the Approval external event, raced against a durable timer. The input is
    {"timeout_seconds": n}. Raise the event with the sendEventPostUri link of the check-status response."""
    timeout_seconds = (context.get_input() or {}).get("timeout_seconds", DEFAULT_APPROVAL_TIMEOUT_SECONDS)
    context.set_custom_status("waiting-for-approval")
    approval = context.wait_for_external_event("Approval")
    timeout = context.create_timer(context.current_utc_datetime + timedelta(seconds=timeout_seconds))
    winner = yield context.task_any([approval, timeout])
    if winner == approval:
        # The timer is cancelled, or the instance would stay Running until it fires
        timeout.cancel()
        return {"outcome": "approved", "payload": approval.result}
    return {"outcome": "timed-out"}


# ------------------------------------------------------------------------------------------------------------------
# Activities
# ------------------------------------------------------------------------------------------------------------------


@app.function_name(name="SayHello")
@app.activity_trigger(input_name="name")
def say_hello(name: str) -> str:
    """Greet a name."""
    logger.info("[SayHello] Saying hello to %s.", name)
    return f"Hello {name}!"


@app.function_name(name="SquareNumber")
@app.activity_trigger(input_name="number")
def square_number(number: int) -> int:
    """Square a number."""
    logger.info("[SquareNumber] Squaring %d.", number)
    return number * number


# The task hub the app uses, for the log: the host reads the same app setting in host.json
logger.info("The task hub of the app is [%s].", os.environ.get("TASK_HUB_NAME", "the default one"))
