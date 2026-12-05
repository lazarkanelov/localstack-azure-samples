"""Durable Functions on Azure Functions: an HTTP starter, orchestrators, activities and a timer that starts an orchestration.

The Durable Functions extension keeps the state of every orchestration, its task hub, in the storage account of the
function app (``AzureWebJobsStorage``): control and work-item queues, the instances and history tables and the lease
containers. The extension also serves the instance status and management HTTP API under
``/runtime/webhooks/durabletask``, which the 202 response of the starter links to.

* ``start`` (HTTP POST ``/api/start/{orchestrator}``): the HTTP starter. It starts the orchestrator the path names, with
  the JSON body as its input and the optional ``instanceId`` query parameter as its id, and answers with the check-status
  response: the status, event, terminate, purge, restart, suspend and resume URIs of the new instance;
* ``scheduled_start`` (timer trigger, every minute and at startup): starts ``hello_sequence`` by itself, so the function
  app is never idle;
* ``hello_sequence`` (orchestrator): an activity chain, which calls ``say_hello`` for three cities one after the other;
* ``fan_out_fan_in`` (orchestrator): fans out one ``square_number`` activity for each number from 1 to the input and
  fans in their results;
* ``timer_wait`` (orchestrator): sleeps on a durable timer for as many seconds as its input;
* ``approval_gate`` (orchestrator): waits for the external event ``Approval``, raced against a durable timer, and sets a
  custom status while it waits.
"""

import logging
from datetime import timedelta

import azure.durable_functions as df
import azure.functions as func

# The logger of the functions. With the APPLICATIONINSIGHTS_CONNECTION_STRING app setting, telemetryMode set to
# OpenTelemetry in host.json and PYTHON_APPLICATIONINSIGHTS_ENABLE_TELEMETRY set to true, the Python worker sends to
# Application Insights the records of the logger that PYTHON_APPLICATIONINSIGHTS_LOGGER_NAME names (traces) and the
# exceptions it logs.
LOGGER_NAME = "function_app"
logger = logging.getLogger(LOGGER_NAME)
logger.setLevel(logging.INFO)

CITIES = ("Tokyo", "Seattle", "London")

app = df.DFApp(http_auth_level=func.AuthLevel.ANONYMOUS)


@app.route(route="start/{orchestrator}", methods=["POST"])
@app.durable_client_input(client_name="client")
async def start(req: func.HttpRequest, client: df.DurableOrchestrationClient) -> func.HttpResponse:
    """Start the orchestrator the path names, with the JSON body as its input and ``instanceId`` as its id."""
    try:
        client_input = req.get_json()
    except ValueError:
        client_input = None
    orchestrator = req.route_params["orchestrator"]
    instance_id = await client.start_new(orchestrator, req.params.get("instanceId"), client_input)
    logger.info("Started orchestration [%s] of [%s]", instance_id, orchestrator)
    return client.create_check_status_response(req, instance_id)


@app.timer_trigger(schedule="%TIMER_SCHEDULE%", arg_name="timer", run_on_startup=True)
@app.durable_client_input(client_name="client")
async def scheduled_start(timer: func.TimerRequest, client: df.DurableOrchestrationClient) -> None:
    """Start a ``hello_sequence`` orchestration when the host starts and then every minute."""
    instance_id = await client.start_new("hello_sequence")
    logger.info("The timer started orchestration [%s] of [hello_sequence]", instance_id)


@app.activity_trigger(input_name="city")
def say_hello(city: str) -> str:
    """The activity of the chain: a greeting for a city."""
    logger.info("Greeting [%s]", city)
    return f"Hello {city}!"


@app.activity_trigger(input_name="number")
def square_number(number: int) -> int:
    """The activity of the fan-out: the square of a number."""
    logger.info("Squaring [%s]", number)
    return number * number


@app.orchestration_trigger(context_name="context")
def hello_sequence(context: df.DurableOrchestrationContext):
    """Function chaining: the output of the orchestration is the list of the greetings, in order."""
    greetings = []
    for city in CITIES:
        greeting = yield context.call_activity("say_hello", city)
        greetings.append(greeting)
    return greetings


@app.orchestration_trigger(context_name="context")
def fan_out_fan_in(context: df.DurableOrchestrationContext):
    """Fan-out/fan-in: the squares of 1 to the input run in parallel and are joined into their list and their sum."""
    count = context.get_input()
    squares = yield context.task_all([context.call_activity("square_number", n) for n in range(1, count + 1)])
    return {"results": squares, "total": sum(squares)}


@app.orchestration_trigger(context_name="context")
def timer_wait(context: df.DurableOrchestrationContext):
    """A durable timer: the orchestration stays Running until the timer fires, with no request from the client."""
    seconds = context.get_input()
    yield context.create_timer(context.current_utc_datetime + timedelta(seconds=seconds))
    return "timer-fired"


@app.orchestration_trigger(context_name="context")
def approval_gate(context: df.DurableOrchestrationContext):
    """Human interaction: wait for the external event ``Approval``, raced against a timeout (a durable timer)."""
    timeout_seconds = (context.get_input() or {}).get("timeout_seconds", 60)
    context.set_custom_status("waiting-for-approval")
    approval = context.wait_for_external_event("Approval")
    timeout = context.create_timer(context.current_utc_datetime + timedelta(seconds=timeout_seconds))
    winner = yield context.task_any([approval, timeout])
    if winner == approval:
        # The timer is cancelled, or the instance would stay Running until it fires
        timeout.cancel()
        return {"outcome": "approved", "payload": approval.result}
    return {"outcome": "timed-out"}
