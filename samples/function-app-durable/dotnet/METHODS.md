# Azure Functions Methods Documentation

This document describes the functions of the .NET Durable Functions sample: the HTTP starter, the timer that starts orchestrations, the orchestrators and the activities. For the architecture and the deployment, see the [README](./README.md).

## Overview

The function app declares its functions with the attributes of the Durable Task SDK (`[OrchestrationTrigger]`, `[ActivityTrigger]` and `[DurableClient]`), from the `Microsoft.Azure.Functions.Worker.Extensions.DurableTask` package, and the Durable Functions extension of the Functions host runs them. The code is in `src/sample/Starters.cs`, `src/sample/Orchestrators.cs` and `src/sample/Activities.cs`.

### Triggers Used

| Trigger | Functions |
| ------- | --------- |
| HTTP trigger | `start` |
| Timer trigger | `scheduled_start` |
| Orchestration trigger | `hello_sequence`, `fan_out_fan_in`, `timer_wait`, `approval_gate` |
| Activity trigger | `say_hello`, `square_number` |

### Bindings Used

| Binding | Functions |
| ------- | --------- |
| Durable client input | `start`, `scheduled_start` |

## Functions

### 1. start (HTTP POST)

The HTTP starter.

- **Route**: `POST /api/start/{orchestrator}`
- **Authorization**: anonymous
- **Path parameter**: `orchestrator`, the name of the orchestrator function to start
- **Query parameter**: `instanceId`, optional: the id of the new instance, generated when absent
- **Body**: optional JSON, the input of the orchestration. A body that is not JSON is no input
- **Response**: `202 Accepted` with the check-status response, whose `Location` header is the `statusQueryGetUri` and whose `Retry-After` header tells the client when to poll:

```json
{
  "id": "5c2e1f0b7a9d4c33a1b2c3d4e5f60718",
  "statusQueryGetUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>?taskHub=<hub>&connection=<connection>&code=<system key>",
  "sendEventPostUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>/raiseEvent/{eventName}?taskHub=<hub>&connection=<connection>&code=<system key>",
  "terminatePostUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>/terminate?reason={text}&taskHub=<hub>&connection=<connection>&code=<system key>",
  "purgeHistoryDeleteUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>?taskHub=<hub>&connection=<connection>&code=<system key>",
  "restartPostUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>/restart?taskHub=<hub>&connection=<connection>&code=<system key>",
  "suspendPostUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>/suspend?reason={text}&taskHub=<hub>&connection=<connection>&code=<system key>",
  "resumePostUri": "http://<host>/runtime/webhooks/durabletask/instances/<id>/resume?reason={text}&taskHub=<hub>&connection=<connection>&code=<system key>"
}
```

### 2. scheduled_start (Timer Trigger)

- **Schedule**: the `TIMER_SCHEDULE` app setting, `0 */1 * * * *` (every minute) by default
- **Run on startup**: yes, so that the first orchestration starts when the host does
- **Behavior**: starts a `hello_sequence` orchestration with a generated instance id and logs `The timer started orchestration <id> of [hello_sequence]`

### 3. hello_sequence (Orchestrator)

Function chaining. It calls the `say_hello` activity for `Tokyo`, `Seattle` and `London`, one after the other, and returns the greetings.

- **Input**: none
- **Output**: `["Hello Tokyo!", "Hello Seattle!", "Hello London!"]`

### 4. fan_out_fan_in (Orchestrator)

Fan-out/fan-in. It calls the `square_number` activity for each number from 1 to its input, all at once, waits for every call and joins the results.

- **Input**: an integer `n`
- **Output**: `{"results": [1, 4, 9, 16, 25], "total": 55}` for `n` equal to 5

### 5. timer_wait (Orchestrator)

A durable timer. It creates a timer that fires as many seconds after the current time of the orchestrator as its input says. The instance stays `Pending` or `Running` meanwhile, and the extension resumes it when the timer fires.

- **Input**: an integer, the seconds to wait
- **Output**: `"timer-fired"`

### 6. approval_gate (Orchestrator)

Human interaction with a timeout. It sets the custom status `waiting-for-approval`, then waits for the external event `Approval` and for a durable timer of `timeout_seconds` seconds, and continues with whichever comes first. When the event wins it cancels the timer.

- **Input**: `{"timeout_seconds": 300}`, 60 seconds when absent
- **Event**: `Approval`, with any JSON payload, raised through the `sendEventPostUri` link
- **Output**: `{"outcome": "approved", "payload": <event data>}` or `{"outcome": "timed-out"}`

### 7. say_hello (Activity)

- **Input**: the name of a city
- **Output**: `Hello <city>!`, and a log record `Greeting [<city>]`

### 8. square_number (Activity)

- **Input**: an integer
- **Output**: its square, and a log record `Squaring [<number>]`

## The instance status and management API

The Durable Functions extension serves this API on the Functions host, under `/runtime/webhooks/durabletask`. The check-status response of the starter carries ready-made links for the instance; the other routes take the same `taskHub`, `connection` and `code` query parameters, which the links carry:

| Operation | Request | Success |
| --------- | ------- | ------- |
| Get the status of an instance | `GET instances/{instanceId}` (`showHistory`, `showInput`) | `200` when the instance is done, `202` while it runs, with `Location` and `Retry-After` headers; `404` when the instance does not exist |
| Query instances | `GET instances` (`runtimeStatus`, `createdTimeFrom`, `instanceIdPrefix`, `top`) | `200` with a JSON array, and a continuation token when there is another page |
| Raise an event | `POST instances/{instanceId}/raiseEvent/{eventName}` | `202`; `410` when the instance is done |
| Terminate | `POST instances/{instanceId}/terminate?reason={text}` | `202`; `410` when the instance is done |
| Suspend and resume | `POST instances/{instanceId}/suspend` and `.../resume` | `202` |
| Restart | `POST instances/{instanceId}/restart` | `202` with a check-status response |
| Purge | `DELETE instances/{instanceId}` | `200` with `{"instancesDeleted": 1}`; `412` while the instance runs |

## Data Models

The status document of an instance:

```json
{
  "name": "approval_gate",
  "instanceId": "5c2e1f0b7a9d4c33a1b2c3d4e5f60718",
  "runtimeStatus": "Completed",
  "input": {"timeout_seconds": 300},
  "customStatus": "waiting-for-approval",
  "output": {"outcome": "approved", "payload": {"approved": true, "by": "tester"}},
  "createdTime": "2026-12-05T10:00:00Z",
  "lastUpdatedTime": "2026-12-05T10:00:03Z"
}
```

`runtimeStatus` is `Pending`, `Running`, `Suspended`, `Completed`, `Failed` or `Terminated`. With `showHistory=true` the document adds `historyEvents`, an array of events such as `ExecutionStarted`, `TaskScheduled`, `TaskCompleted`, `TimerCreated`, `TimerFired`, `EventRaised` and `ExecutionCompleted`.

## Configuration Settings

| Setting | Purpose | Default |
| ------- | ------- | ------- |
| `AzureWebJobsStorage` | The storage account of the Functions host and of the Durable Functions task hub | The connection string of the storage account of the sample |
| `TASK_HUB_NAME` | The name of the task hub, which `host.json` reads with `"hubName": "%TASK_HUB_NAME%"` | `DurableSampleHub` |
| `TIMER_SCHEDULE` | The schedule of the `scheduled_start` timer function | `0 */1 * * * *` |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | The Application Insights resource the app sends its telemetry to | Set by the deployment |

## Processing Workflow

1. The client, or the `scheduled_start` timer, asks the Durable Functions extension to start an orchestrator. The extension writes the new instance to the `Instances` and `History` tables of the task hub and puts a start message on a control queue.
2. The extension polls the control queues, loads the history of the instance and runs the orchestrator function in the .NET worker. Each `await`, each `yield` and each call of a task of the Durable SDK ends the episode of the orchestrator and records what it scheduled.
3. For each activity the orchestrator calls, the extension puts a work item on the work-item queue, runs the activity function, and puts its result on the control queue of the instance.
4. A timer is a message that the extension makes visible on the control queue at its fire time; an external event is a message that the `raiseEvent` route puts on it.
5. The orchestrator is replayed from its history for each message, so it must be deterministic: it reads the time from the context, never from the clock.
6. When the orchestrator returns, the extension writes the output and the `Completed` status to the instance.
