# Azure Durable Functions Sample with LocalStack for Azure

This sample demonstrates [Durable Functions](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview), the extension of [Azure Functions](https://learn.microsoft.com/en-us/azure/azure-functions/functions-overview) that writes stateful workflows as code, built with Python and running against [LocalStack for Azure](https://docs.localstack.cloud/azure/). A function app with the Durable Functions extension runs its orchestrations end to end on the emulator, as it does on Azure: the HTTP starter, the orchestrator and activity functions, the instance status and management HTTP APIs, external events, durable timers and fan-out/fan-in, with the task hub kept in the storage account of the app.

> [!NOTE]
> Durable Functions on the emulator are supported for **Python** function apps with the Azure Storage task hub. The Durable Task Scheduler, Netherite and Microsoft SQL Server (MSSQL) backends and entities are not supported. The .NET version of this sample runs the same app in .NET: see its [README](../dotnet/README.md).

## Overview

The sample implements the patterns that Durable Functions are made for:

- **Function chaining**: the `HelloCities` orchestrator calls the `SayHello` activity for three cities, one after the other
- **Fan-out/fan-in**: the `FanOutFanIn` orchestrator runs the `SquareNumber` activity for a number of inputs in parallel and sums the results
- **Durable timers**: the `DurableTimer` orchestrator sleeps for a number of seconds without holding a worker, then calls an activity
- **External events (human interaction)**: the `ApprovalWorkflow` orchestrator waits for an `Approval` event raced against a durable timer
- **Instance management**: the check-status response of the HTTP starter links to the status and management HTTP API of the extension: query the status, raise an event, terminate, suspend, resume, restart and purge an instance
- **A timer that starts an orchestration**: the `ScheduledHello` timer function starts `HelloCities` when the host starts and every minute, so that the app is busy without a caller
- **Runs entirely locally** using LocalStack for Azure emulation

## Architecture

The following diagram illustrates the architecture of the sample: the function app, its App Service plan and its storage account, which holds the task hub, and the monitoring resources.

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 50, "rankSpacing": 70}}}%%
flowchart LR
    client((Client))

    subgraph plan["App Service plan (Linux, Basic B1)"]
        subgraph functionapp["Function App (Python)"]
            direction TB
            starter["StartOrchestration<br/>POST /api/orchestrators/{functionName}"]
            timer["ScheduledHello<br/>timer · every minute"]
            orchestrators["Orchestrators<br/>HelloCities · FanOutFanIn<br/>DurableTimer · ApprovalWorkflow"]
            activities["Activities<br/>SayHello · SquareNumber"]
            starter --> orchestrators
            timer --> orchestrators
            orchestrators <--> activities
        end
    end

    subgraph storage["Storage account"]
        direction TB
        hub["Task hub<br/>control and work item queues<br/>Instances · History · Partitions tables<br/>lease containers"]
    end

    insights["Application Insights<br/>workspace-based"]
    workspace[("Log Analytics<br/>workspace")]
    insights --> |"stores its telemetry in"| workspace

    client --> |"1: POST /api/orchestrators/{name}"| starter
    starter --> |"2: 202 + status and management links"| client
    client --> |"3: GET status · POST event · terminate · purge<br/>/runtime/webhooks/durabletask"| functionapp
    functionapp <--> |"orchestration state<br/>(AzureWebJobsStorage)"| hub
    functionapp --> |"requests · traces · errors<br/>custom events · custom metrics"| insights
    functionapp -. "diagnostic settings:<br/>resource logs · platform metrics" .-> workspace
    plan -. "platform metrics" .-> workspace
    storage -. "blob · queue · table logs<br/>platform metrics" .-> workspace

    style plan fill:#ffffff,stroke:#999999,color:#333333
    style functionapp fill:#ffffff,stroke:#999999,color:#333333
    style storage fill:#ffffff,stroke:#999999,color:#333333
```

The life of an orchestration: the client calls the HTTP starter, which asks the extension to schedule the orchestrator and answers `202 Accepted` with the check-status response → the extension writes a message to a control queue of the task hub and a row to the `Instances` table → the Functions host runs the orchestrator, which schedules activities, timers or waits for events, each one a message in the queues of the hub, and the orchestrator is unloaded between its steps → every step is appended to the `History` table, and the orchestrator is replayed from it when the next message arrives → the client follows the `statusQueryGetUri` link until the instance is `Completed`, `Failed` or `Terminated`.

The functions are written with the [Python v2 programming model](https://learn.microsoft.com/en-us/azure/azure-functions/functions-reference-python) and run on Python 3.13, on a Linux App Service plan of the Basic (B1) tier with Always On turned on, so that the timer function and the queue polling of the extension keep running. The Durable Functions extension comes from the extension bundle that `host.json` declares. For monitoring, the sample adds:

- **Azure Application Insights**: Collects the invocations and the log records of the functions and of the Functions host, the exceptions the functions log, their `OrchestrationStarted` custom events and their `orchestrations_started` custom metric. See [Application Insights](#application-insights).
- **Azure Log Analytics Workspace**: Stores the telemetry of Application Insights, and the logs and metrics that the diagnostic settings of the function app, its App Service plan, the storage account and its blob, queue and table services, and the workspace itself send to it. See [Logs and metrics](#logs-and-metrics).

## Azure Functions Triggers and Bindings

### Triggers Used

| Trigger Type                                                                                                       | Function             | Description                                                                         |
| ------------------------------------------------------------------------------------------------------------------ | -------------------- | ----------------------------------------------------------------------------------- |
| [HttpTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/functions-bindings-http-webhook-trigger)     | `StartOrchestration` | POST endpoint, the HTTP starter: `/api/orchestrators/{functionName}`                |
| [TimerTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/functions-bindings-timer)                   | `ScheduledHello`     | Starts the `HelloCities` orchestration every minute and when the host starts        |
| [OrchestrationTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-trigger) | `HelloCities`        | Function chaining: three activity calls in a sequence                               |
| [OrchestrationTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-trigger) | `FanOutFanIn`        | Fan-out/fan-in: parallel activity calls and their total                             |
| [OrchestrationTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-trigger) | `DurableTimer`       | A durable timer, then an activity call                                              |
| [OrchestrationTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-trigger) | `ApprovalWorkflow`   | An `Approval` external event raced against a durable timer                          |
| [ActivityTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#activity-trigger)         | `SayHello`           | Greets a name                                                                       |
| [ActivityTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#activity-trigger)         | `SquareNumber`       | Squares a number                                                                    |

### Bindings Used

| Binding Type                                                                                                    | Usage                                    | Description                                                                  |
| --------------------------------------------------------------------------------------------------------------- | ---------------------------------------- | ---------------------------------------------------------------------------- |
| [DurableClient](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-client) | `StartOrchestration`, `ScheduledHello`   | The client that schedules orchestrations and builds the check-status response |

The extension also serves the instance status and management HTTP API under `/runtime/webhooks/durabletask`, which needs no function: the links of the check-status response point to it.

## Function Details

This section describes individual functions used in the sample. For more information, see [Azure Functions Methods Documentation](./METHODS.md).

### 1. StartOrchestration
- **Route**: `POST /api/orchestrators/{functionName}`
- **Purpose**: The HTTP starter: starts the orchestrator the path names
- **Input**: the name of the orchestrator in the route, an optional JSON body, which is the input of the orchestrator, and an optional `instanceId` query parameter
- **Response**: `202 Accepted` with the check-status response: the `id` of the instance and the links `statusQueryGetUri`, `sendEventPostUri`, `terminatePostUri`, `rewindPostUri`, `purgeHistoryDeleteUri`, `restartPostUri`, `suspendPostUri` and `resumePostUri`, and a `Location` header that holds the status link

### 2. ScheduledHello (Timer Function)
- **Schedule**: Every minute (`0 */1 * * * *`) + runs on startup
- **Purpose**: Starts the `HelloCities` orchestration without a caller
- **Workflow**: starts the orchestration through the Durable client binding, logs the start and sends the `OrchestrationStarted` custom event

### 3. HelloCities (Orchestrator)
- **Pattern**: Function chaining
- **Workflow**: calls `SayHello` for `Tokyo`, `Seattle` and `London`, one after the other
- **Output**: `["Hello Tokyo!", "Hello Seattle!", "Hello London!"]`

### 4. FanOutFanIn (Orchestrator)
- **Pattern**: Fan-out/fan-in
- **Input**: a number *n* (5 by default)
- **Workflow**: calls `SquareNumber` for 1 to *n* in parallel and waits for all of them
- **Output**: `{"results": [1, 4, 9, 16, 25], "total": 55}` for 5

### 5. DurableTimer (Orchestrator)
- **Pattern**: Durable timer
- **Input**: a number of seconds (5 by default)
- **Workflow**: sets the custom status `sleeping`, creates a durable timer, sets the custom status `awake` when it fires and calls `SayHello`
- **Output**: `{"slept_seconds": 5, "greeting": "Hello Timer!"}` for 5

### 6. ApprovalWorkflow (Orchestrator)
- **Pattern**: Human interaction, an external event with a timeout
- **Input**: `{"timeout_seconds": n}` (120 by default)
- **Workflow**: sets the custom status `waiting-for-approval`, then waits for the `Approval` event or for a durable timer of *n* seconds, whichever comes first, and cancels the timer when the event wins
- **Output**: `{"outcome": "approved", "payload": <the data of the event>}`, or `{"outcome": "timed-out"}`

### 7. SayHello and SquareNumber (Activities)
- **Purpose**: The work the orchestrators schedule. Each logs a trace, which [Application Insights](#application-insights) holds.

## Configuration

The sample uses the following settings, in `local.settings.json` locally and in the app settings of the function app when deployed:

```json
{
  "AzureWebJobsStorage": "Connection string of the storage account that holds the task hub",
  "TASK_HUB_NAME": "The task hub, which host.json names with %TASK_HUB_NAME%",
  "TIMER_SCHEDULE": "0 */1 * * * *"
}
```

The `extensions.durableTask` section of `host.json` names the task hub (`hubName`) and the storage provider (`AzureStorage`, with the `AzureWebJobsStorage` connection). The hub name starts with a letter and has only letters and digits. Each deployment gives the hub its own name, `<prefix>hub<suffix>`, and its own storage account: an app that shares a hub with another app waits for the lease of the other.

## Prerequisites

- [lstk CLI](https://docs.localstack.cloud/aws/developer-tools/running-localstack/lstk/): LocalStack command-line interface.
- [LocalStack for Azure](https://docs.localstack.cloud/azure/) for Azure services emulation.
- [Visual Studio Code](https://code.visualstudio.com/) installed on one of the [supported platforms](https://code.visualstudio.com/docs/supporting/requirements#_platforms).
- [Azure Functions Core Tools](https://learn.microsoft.com/en-us/azure/azure-functions/functions-run-local) let you develop and test your functions on your local computer.
- [Bicep extension](https://marketplace.visualstudio.com/items?itemName=ms-azuretools.vscode-bicep), if you plan to install the sample via Bicep.
- [Terraform](https://developer.hashicorp.com/terraform/downloads), if you plan to install the sample via Terraform.
- [Python 3.13](https://www.python.org/downloads/), to run the functions locally with the Azure Functions Core Tools. The deployments don't need it: they upload the code, and a remote build installs the packages of `requirements.txt`.
- [Docker](https://docs.docker.com/get-docker/) necessary as container runtime for LocalStack.
- [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli) necessary to work with LocalStack.
- [lstk CLI](https://docs.localstack.cloud/aws/developer-tools/running-localstack/lstk/) is a high-performance command-line interface for LocalStack.
- [jq](https://jqlang.org/) is a JSON processor for scripting, and the call script reads the links of the check-status response with it.
- [zip](https://infozip.sourceforge.net/) packages the code of the functions.

> [!IMPORTANT]
> **Macs with Apple silicon**: the function app runs natively on arm64, but the emulator builds each deployment with Microsoft's Oryx build image, which Microsoft publishes for amd64 only ([microsoft/Oryx#2133](https://github.com/microsoft/Oryx/issues/2133) asks for arm64).
> Docker Desktop runs that build under amd64 emulation: in Docker Desktop's settings, under **General**, select the **Apple Virtualization framework** as the Virtual Machine Manager and turn on **Use Rosetta for x86_64/amd64 emulation on Apple Silicon**.
> Under QEMU, which Docker Desktop uses otherwise (Rosetta off, or Docker VMM, which has no Rosetta), the build can crash, because Oryx is a .NET app and [.NET does not support QEMU](https://github.com/dotnet/core/blob/main/release-notes/8.0/supported-os.md).

## Deployment

1. You can set up the Azure emulator by utilizing LocalStack for Azure Docker image. Before starting, ensure you have a valid `LOCALSTACK_AUTH_TOKEN` to access the Azure emulator. Refer to the [Auth Token guide](https://docs.localstack.cloud/getting-started/auth-token/) to obtain your Auth Token and specify it in the `LOCALSTACK_AUTH_TOKEN` environment variable. The Azure Docker image is available on the [LocalStack Docker Hub](https://hub.docker.com/r/localstack/localstack-azure). To pull the Azure Docker image, execute the following command:

   ```bash
   docker pull localstack/localstack-azure
   ```

2. Start the LocalStack Azure emulator with the lstk CLI:

   ```bash
   export LOCALSTACK_AUTH_TOKEN=<your_auth_token>
   lstk start --type azure
   ```

3. Deploy the application to LocalStack for Azure using one of the following methods:

    - [Azure CLI Deployment](./scripts/README.md)
    - [Bicep Deployment](./bicep/README.md)
    - [Terraform Deployment](./terraform/README.md)

All deployment methods have been fully tested against Azure and the LocalStack for Azure local emulator.

> [!NOTE]
> The first time you run Azure Functions on LocalStack for Azure, the emulator downloads a ZIP archive of the selected version of the [Azure Functions Core Tools](https://github.com/Azure/azure-functions-core-tools/tags) to build the container image that hosts your functions. By default, version 4.15.1 is used (4.13.0 on an arm64 host). You can override this by setting the `LS_AZURE_FUNCTIONS_CORE_TOOLS_VERSION` environment variable on the emulator. The archive is large (over 500 MB), so the initial download may take several minutes. Subsequent runs will use the cached copy.

## Test

Use the [call-http-triggers.sh](./scripts/call-http-triggers.sh) script to run the orchestrations of the sample through the HTTP starter and the status and management HTTP API of the extension. The script waits for the function app to answer, then:

1. Starts `HelloCities` and checks that the output holds the three greetings in order.
2. Starts `FanOutFanIn` with the input `5` and checks that the output holds the five squares and their total, `55`.
3. Starts `DurableTimer` with the input `5` and checks that the timer held the instance for at least four seconds before it completed.
4. Starts `ApprovalWorkflow` with a timeout of 300 seconds, waits for its custom status `waiting-for-approval`, raises the `Approval` event through the `sendEventPostUri` link and checks that the event won the race and that its payload is the output.
5. Starts `ApprovalWorkflow` with a timeout of 5 seconds and no event, and checks that the timer won the race.
6. Starts `ApprovalWorkflow`, ends the waiting instance through the `terminatePostUri` link and waits for the status `Terminated`.
7. Purges the terminated instance through the `purgeHistoryDeleteUri` link and checks that its status is gone (`404`).

Each step prints the check-status response of the start (the system key of the extension in the `code` query parameter of its links is replaced by `<system key>`) and the status document of the end. An instance is `Pending` and then `Running` while it works: the status link answers `202` until the instance ends and `200` after it. An orchestration is a sequence of messages through the queues of the task hub, and a durable timer fires at the next poll of the queues, which backs off up to thirty seconds when the hub is idle, so every wait of the script is a bounded poll (`RETRY_COUNT` attempts, `SLEEP` seconds apart).

The script calls the function app on its default host name, `<function-app-name>.azurewebsites.azure.localhost.localstack.cloud:4566` on the emulator, over HTTP, and the links of the check-status response name the same host. On Azure, where the function app runs in no container on your machine, the script calls it over HTTPS instead, with the default function key of the function app, which the `Function` authorization level of the HTTP starter requires.

You can also call the starter yourself and follow its links:

```bash
curl -X POST "http://<function-app-name>.azurewebsites.azure.localhost.localstack.cloud:4566/api/orchestrators/FanOutFanIn" \
  -H "Content-Type: application/json" -d 5

# the statusQueryGetUri of the answer
curl "<statusQueryGetUri>"
```

## Application Insights

The function app sends its telemetry to `<prefix>-insights-<suffix>`, a workspace-based [Application Insights](https://learn.microsoft.com/en-us/azure/azure-monitor/app/app-insights-overview) resource that stores it in the `<prefix>-log-analytics-<suffix>` [Log Analytics workspace](https://learn.microsoft.com/en-us/azure/azure-monitor/logs/log-analytics-workspace-overview). The `APPLICATIONINSIGHTS_CONNECTION_STRING` app setting holds the connection string of the resource: the Azure CLI script passes `--app-insights <prefix>-insights-<suffix>` to `az functionapp create`, which sets it, and the Bicep and Terraform modules set it themselves. The app uses [OpenTelemetry with Azure Functions](https://learn.microsoft.com/en-us/azure/azure-functions/opentelemetry-howto):

- `host.json` sets `"telemetryMode": "OpenTelemetry"`, so that the Functions host exports its own telemetry through OpenTelemetry.
- `requirements.txt` adds `azure-monitor-opentelemetry`, and the `PYTHON_APPLICATIONINSIGHTS_ENABLE_TELEMETRY` app setting, set to `true`, has the Python worker send the telemetry of the functions itself, instead of the host forwarding its log records.
- The `PYTHON_APPLICATIONINSIGHTS_LOGGER_NAME` app setting, set to `function_app`, has the worker send the records of the functions' logger only. Without it the worker sends the records of every logger, its own and the OpenTelemetry exporter's HTTP requests included.

The HTTP starter and the timer function send an `OrchestrationStarted` [custom event](https://learn.microsoft.com/en-us/azure/azure-monitor/app/opentelemetry-add-modify#send-custom-events) for each orchestration they start, with the orchestrator, the instance id and the source of the start (`http` or `timer`) in `orchestration.name`, `orchestration.id` and `orchestration.source`, and count the orchestrations started in the `orchestrations_started` [custom metric](https://learn.microsoft.com/en-us/azure/azure-monitor/app/opentelemetry-add-modify#add-custom-metrics), by `source` and `orchestrator`. The worker sends a log record that carries the `microsoft.custom_event.name` attribute as a custom event named after its value, with the other attributes as its custom dimensions:

```python
orchestrations_started = metrics.get_meter("function_app").create_counter(
    "orchestrations_started",
    unit="{orchestration}",
    description="The number of orchestrations started, by source and orchestrator.",
)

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
```

The workspace keeps the telemetry in these tables:

| Table           | What the function app sends                                                                                                                                       |
| --------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `AppRequests`   | The invocations of the functions, such as those of the `ScheduledHello` timer function, which runs when the host starts and then every minute, and of the orchestrator and activity functions (`orchestration:HelloCities`, `activity:SayHello`), and the HTTP requests to the instance status and management API |
| `AppTraces`     | The log records of the functions and of the Functions host                                                                                                        |
| `AppEvents`     | The `OrchestrationStarted` custom events, with the orchestrator, the instance id and the source of the start in `orchestration.name`, `orchestration.id` and `orchestration.source` |
| `AppMetrics`    | The `orchestrations_started` custom metric, with the source of the start and the orchestrator in `source` and `orchestrator` |
| `AppExceptions` | The exceptions the functions log with their stack trace                                                                                                           |

The `az monitor log-analytics query` command of the `log-analytics` extension of the Azure CLI reads them, given the workspace id (`customerId`) of the workspace:

```bash
az extension add --name log-analytics

WORKSPACE_ID=$(az monitor log-analytics workspace show \
  --resource-group local-rg \
  --workspace-name local-log-analytics-test \
  --query customerId \
  --output tsv)

az monitor log-analytics query \
  --workspace "$WORKSPACE_ID" \
  --analytics-query "AppRequests | summarize Invocations = count(), Failed = countif(Success == false) by Name | order by Name asc" \
  --output table
```

[`scripts/query-telemetry.sh`](./scripts/query-telemetry.sh) reads these tables back, retrying until their records arrive: the timer keeps the function app busy by itself, so the script calls nothing. It shows the exceptions without waiting for them: a healthy run has none. It exits with a non-zero code when a query still lacks its records after `RETRY_COUNT` attempts (30 by default) made `SLEEP` seconds apart (10 by default).

### Query the telemetry on the Logs page

The functions log a trace at the start of each step, such as `[ScheduledHello] Started orchestration HelloCities with id = <id>.` and `[SayHello] Saying hello to <name>.`, and the Durable Functions extension logs the life cycle of each instance (scheduled, started, awaited, completed). [`scripts/query-telemetry.sh`](./scripts/query-telemetry.sh) waits for the traces of the activities that the orchestrations call.

To query the telemetry yourself, open the `<prefix>-insights-<suffix>` Application Insights resource and select **Logs** under **Monitoring**:

- On Azure, open the resource in the [Azure portal](https://portal.azure.com).
- On the emulator, open the emulated Azure portal at `http://localhost:4566/_localstack/portal/` (see [Azure Portal Emulator](https://docs.localstack.cloud/azure/developer-tools/portal/)) and select **Sign in**: the sign-in is a mock and asks for no credentials. Then select **Resource groups**, `local-rg`, the `local-insights-test` resource and **Logs**.

Type a query in the [Kusto Query Language](https://docs.localstack.cloud/azure/developer-tools/kusto-query-language/) (KQL) and select **Run**: the **Results** tab lists the records, and the **Chart** tab draws the chart of a query that ends with `render`. The Logs page of an Application Insights resource reads the classic Application Insights tables, which hold the same records as the tables of the Log Analytics workspace under other names:

| Application Insights | Log Analytics workspace | Records                                       |
| -------------------- | ----------------------- | --------------------------------------------- |
| `requests`           | `AppRequests`           | The invocations of the functions              |
| `dependencies`       | `AppDependencies`       | The calls to other services                   |
| `traces`             | `AppTraces`             | The records of the loggers                    |
| `exceptions`         | `AppExceptions`         | The exceptions logged, with their stack trace |
| `customEvents`       | `AppEvents`             | The custom events                             |
| `customMetrics`      | `AppMetrics`            | The custom metrics                            |

Their columns are renamed too, for example `timestamp` (`TimeGenerated`), `name` (`Name`), `success` (`Success`), `duration` (`DurationMs`), `resultCode` (`ResultCode`), `operation_Id` (`OperationId`), `operation_Name` (`OperationName`), `cloud_RoleName` (`AppRoleName`), `severityLevel` (`SeverityLevel`), `message` (`Message`), `type` (`ExceptionType`), `valueSum` (`Sum`) and `customDimensions` (`Properties`). To run the queries below on the workspace, with its **Logs** page or `az monitor log-analytics query`, use the names in parentheses.

The `customDimensions` column holds the custom properties of each record: the `OrchestrationStarted` events carry the orchestrator, the instance id and the source in `orchestration.name`, `orchestration.id` and `orchestration.source`, and the `orchestrations_started` metric carries the source and the orchestrator in `source` and `orchestrator`. Read a property with `tostring(customDimensions["<name>"])`, for example in the latest `OrchestrationStarted` events:

```kusto
customEvents
| where timestamp > ago(1h) and name == "OrchestrationStarted"
| project timestamp, Orchestrator = tostring(customDimensions["orchestration.name"]), Source = tostring(customDimensions["orchestration.source"])
| order by timestamp desc
```

These queries read the telemetry and draw charts of it:

- **Requests and failures over time.** The requests and the failed requests (`success == false`) in 5-second buckets, to spot traffic spikes and error regressions:

  ```kusto
  requests
  | where timestamp > ago(6h)
  | summarize
      TotalRequests = count(),
      FailedRequests = countif(success == false)
      by bin(timestamp, 5s)
  | render timechart
  ```

- **Latency percentiles per function.** The 50th, 95th and 99th percentiles of the duration of each function, which show the slow requests that an average hides:

  ```kusto
  requests
  | where timestamp > ago(24h)
  | summarize
      RequestCount = count(),
      P50_ms = percentile(duration, 50),
      P95_ms = percentile(duration, 95),
      P99_ms = percentile(duration, 99)
      by name
  | where RequestCount > 1
  | top 10 by P95_ms desc
  | project name, P50_ms, P95_ms, P99_ms
  | render columnchart
  ```

- **Status codes over time.** The `2xx`, `4xx` and `5xx` responses over time, to tell client errors from server faults:

  ```kusto
  requests
  | where timestamp > ago(12h)
  | extend StatusBucket = strcat(substring(resultCode, 0, 1), "xx")
  | summarize Count = count() by bin(timestamp, 15m), StatusBucket
  | render columnchart with (kind=stacked)
  ```

- **Top exceptions.** The exceptions by type and by the operation that raised them, to find the most frequent failures:

  ```kusto
  exceptions
  | where timestamp > ago(24h)
  | summarize ExceptionCount = count() by type, operation_Name
  | top 10 by ExceptionCount desc
  | render barchart
  ```

- **Traces by severity.** The records of the loggers by severity level (`0` Verbose, `1` Information, `2` Warning, `3` Error, `4` Critical), to catch a storm of warnings before requests start failing:

  ```kusto
  traces
  | where timestamp > ago(6h)
  | extend Severity = case(
      severityLevel == 0, "Verbose",
      severityLevel == 1, "Information",
      severityLevel == 2, "Warning",
      severityLevel == 3, "Error",
      severityLevel == 4, "Critical",
      "Unknown")
  | summarize LogCount = count() by bin(timestamp, 5m), Severity
  | render areachart with (kind=stacked)
  ```

- **The invocations of the timer function.** The invocations of `ScheduledHello`:

  ```kusto
  requests
  | where name startswith "ScheduledHello"
  | project timestamp, name, success, duration
  ```

- **Traces that start with a text.** The traces of the last 30 minutes whose message starts with a given text, here the starts of the orchestrations by the timer function:

  ```kusto
  let text = "[ScheduledHello] Started";
  traces
  | where timestamp > ago(30m) and message startswith text
  | project timestamp, message
  ```

- **Orchestrations and activities.** The invocations of the orchestrator and activity functions, which the extension names `orchestration:<name>` and `activity:<name>`, by function and result:

  ```kusto
  requests
  | where name startswith "orchestration:" or name startswith "activity:"
  | summarize Invocations = count() by name, success
  | render columnchart with (kind=stacked)
  ```

- **Requests by name.** The number of requests of each name:

  ```kusto
  requests
  | summarize Count = count() by Name = name
  | render scatterchart
  ```

- **Custom events per minute.** The custom events per minute, by name:

  ```kusto
  customEvents
  | summarize Count = count() by bin(timestamp, 1m), Name = name
  | render timechart
  ```

- **Custom metric.** The `orchestrations_started` custom metric per minute, by source:

  ```kusto
  customMetrics
  | where timestamp > ago(6h) and name == "orchestrations_started"
  | summarize Total = sum(valueSum) by bin(timestamp, 1m), Source = tostring(customDimensions["source"])
  | render columnchart with (kind=stacked)
  ```

## Logs and metrics

Each resource that offers [diagnostic settings](https://learn.microsoft.com/en-us/azure/azure-monitor/data-collection/diagnostic-settings) has one named `default` that sends its resource logs and its platform metrics to the same workspace:

| Resource                       | Log categories                                 | Tables in the workspace                                                   | What the function app leaves there                                                                                                                                                                                            |
| ------------------------------ | ---------------------------------------------- | ------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Function App                   | `FunctionAppLogs`                              | `FunctionAppLogs`                                                         | The records the Functions host writes when an invocation of a function starts and completes, whose category names the function (`Function.ScheduledHello`)                                                                        |
| App Service plan               | None: metrics only                             | `AzureMetrics`                                                            | The CPU and memory use of its instances                                                                                                                                                                                       |
| Storage account                | None: metrics only                             | `AzureMetrics`                                                            | The transactions of the account                                                                                                                                                                                               |
| Blob, queue and table services | `StorageRead`, `StorageWrite`, `StorageDelete` | `StorageBlobLogs`, `StorageQueueLogs`, `StorageTableLogs`, `AzureMetrics` | Each request to the blobs, the queues and the tables: the Durable Functions extension keeps the task hub there, its messages in the queues, the instances and their history in the tables and its leases in the containers, all with the account key (`AccountKey`), and the Functions host keeps its own data there too |
| Log Analytics workspace        | `Audit`                                        | `LAQueryLogs`, `AzureMetrics`                                             | The queries run on the workspace, such as the ones of the scripts below                                                                                                                                                       |

The Application Insights resource has no diagnostic setting: its telemetry is already in the workspace it's based on, and a diagnostic setting of a workspace-based Application Insights resource [can't send to that workspace](https://learn.microsoft.com/en-us/azure/azure-monitor/app/export-telemetry#diagnostic-settings-based-export).

The platform metrics of the function app land in the `AzureMetrics` table too. On Azure these are its memory, I/O and HTTP metrics, such as `MemoryWorkingSet`, but not the executions of its functions (`FunctionExecutionCount`), which only the metrics API serves (observed on Azure on 2026-11-16). A few queries to try:

```kusto
// The records of the invocations of the timer function
FunctionAppLogs
| where Category == "Function.ScheduledHello"
| project TimeGenerated, EventName, Level, Message

// The records of the invocations, counted per function
FunctionAppLogs
| where Category startswith "Function."
| summarize Records = count() by FunctionName

// The requests to the queues of the task hub, counted per operation and queue
StorageQueueLogs
| summarize Requests = count() by OperationName, ObjectKey

// The memory the function app uses, minute by minute
AzureMetrics
| where MetricName == "MemoryWorkingSet"
| project TimeGenerated, Average
```

The platform metrics need no diagnostic setting: the Azure Monitor metrics API serves them directly, for example with `az monitor metrics list --resource <function-app-id> --metrics FunctionExecutionCount --aggregation Total`.

[`scripts/query-logs-and-metrics.sh`](./scripts/query-logs-and-metrics.sh) does all of this in one go: it lists the diagnostic settings of every resource, reads the invocation records, the requests to the blobs, the queues and the tables of the task hub, the exported platform metrics and the audit records of the queries until their records arrive, and prints the executions of the function app and the transactions of the storage account from the metrics API. It exits with a non-zero code when a query still lacks its records after `RETRY_COUNT` attempts. On Azure an execution can be counted in the minute after the one in which it ran.

### Delivery times

On the emulator the records are queryable within seconds, and the platform metrics (`AzureMetrics`) once their one-minute window is over. On Azure the telemetry of Application Insights takes a few minutes, and the first records of a new diagnostic setting can take [up to 90 minutes](https://learn.microsoft.com/en-us/azure/azure-monitor/data-collection/diagnostic-settings#expected-latency-after-creating-a-diagnostic-setting): run the queries again later, or raise `RETRY_COUNT` for the scripts. The exported platform metrics (`AzureMetrics`) are the exception: Azure exports them late and irregularly, so on Azure `query-logs-and-metrics.sh` reads them once, shows those that arrived and notes how many are still missing, without failing. On Azure the records of what the app did while it started can be missing for good when its diagnostic setting was created shortly before: the scripts read the latest records, which their own calls produced.

## Storage Contents

The task hub of the app lives in its storage account. The Durable Functions extension creates its queues, tables and blob containers when the host starts, all named after the hub (`<hub>` is `<prefix>hub<suffix>`, in lowercase for the queues and the containers):

| Kind       | Name                                                     | What it holds                                                                  |
| ---------- | -------------------------------------------------------- | ------------------------------------------------------------------------------ |
| Queues     | `<hub>-control-00` to `<hub>-control-03`                 | The messages that drive the orchestrators, one queue per partition             |
| Queue      | `<hub>-workitems`                                        | The messages that schedule the activities                                      |
| Tables     | `<Hub>Instances`                                         | One row per orchestration instance: its status, input, output and custom status |
| Table      | `<Hub>History`                                           | The history events of each instance, from which an orchestrator is replayed    |
| Table      | `<Hub>Partitions`                                        | The partitions of the hub and the worker that owns each one                    |
| Containers | `<hub>-leases`, `<hub>-applease`, `<hub>-appleaseinfo`   | The leases of the partitions and of the app                                    |

List them with the Azure CLI, given the name of the storage account (`<prefix>storage<suffix>`):

```bash
az storage queue list --account-name <storage-account-name> --query "[].name" --output tsv
az storage table list --account-name <storage-account-name> --query "[].name" --output tsv
az storage container list --account-name <storage-account-name> --query "[].name" --output tsv

# The instances of the hub with their status
az storage entity query --account-name <storage-account-name> --table-name <Hub>Instances \
  --select Name RuntimeStatus --output table
```

[`scripts/validate.sh`](./scripts/validate.sh) lists the containers, the queues and the tables of the storage account as well. On the emulator you can also use [Azure Storage Explorer](https://learn.microsoft.com/en-us/azure/storage/storage-explorer/vs-azure-tools-storage-manage-with-storage-explorer) to browse them: connect to the emulated storage account with its name and the primary key that the emulator generated.

## References

Explore the following resources to deepen your understanding of Azure Functions, LocalStack for Azure, and Durable Functions featured in this sample:

### Azure Documentation

- [Azure Functions Documentation](https://docs.microsoft.com/en-us/azure/azure-functions/)
- [Azure Functions Python developer guide](https://learn.microsoft.com/en-us/azure/azure-functions/functions-reference-python)
- [Azure Functions Triggers and Bindings](https://docs.microsoft.com/en-us/azure/azure-functions/functions-triggers-bindings)
- [Durable Functions overview](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview)
- [Durable Functions application patterns](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview#application-patterns)
- [HTTP API reference of Durable Functions](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-http-api)
- [Durable timers](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-timers)
- [Handling external events in Durable Functions](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-external-events)
- [Task hubs in Durable Functions](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-task-hubs)
- [Azure Storage provider of Durable Functions](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-azure-storage-provider)
- [Application Insights overview](https://learn.microsoft.com/en-us/azure/azure-monitor/app/app-insights-overview)
- [Monitor executions in Azure Functions](https://learn.microsoft.com/en-us/azure/azure-functions/functions-monitoring)
- [Diagnostic settings in Azure Monitor](https://learn.microsoft.com/en-us/azure/azure-monitor/data-collection/diagnostic-settings)
- [Log Analytics workspace overview](https://learn.microsoft.com/en-us/azure/azure-monitor/logs/log-analytics-workspace-overview)

### LocalStack for Azure

- [LocalStack for Azure - Introduction](https://azure.localstack.cloud/introduction/)
- [LocalStack for Azure - Getting Started](https://azure.localstack.cloud/getting-started/)
- [LocalStack for Azure - Azure Functions](https://azure.localstack.cloud/user-guide/azure-functions/)
- [LocalStack for Azure - Storage Services](https://azure.localstack.cloud/user-guide/storage/)
- [lstk CLI](https://docs.localstack.cloud/aws/developer-tools/running-localstack/lstk/)
- [lstk GitHub repository](https://github.com/localstack/lstk)
