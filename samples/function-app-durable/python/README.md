# Durable Functions Sample with LocalStack for Azure

This sample demonstrates [Durable Functions](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview), the extension of [Azure Functions](https://learn.microsoft.com/en-us/azure/azure-functions/functions-overview) that runs stateful workflows, called orchestrations, in code, as a Python function app that runs against [LocalStack for Azure](https://docs.localstack.cloud/azure/). The app starts orchestrations through an HTTP starter, chains activities, fans out and fans in, sleeps on durable timers, waits for external events, and answers the instance status and management HTTP API of the extension, while the task hub that holds the state of every orchestration lives in the storage account of the function app, in the emulator.

## Overview

The sample implements the main patterns of Durable Functions:

- **Starts orchestrations over HTTP**: the `start` function is the HTTP starter. It answers `202 Accepted` with the check-status response, the links of the instance status and management HTTP API of the extension.
- **Chains activities** (`hello_sequence`): three activities run one after the other, and the orchestrator returns their results.
- **Fans out and fans in** (`fan_out_fan_in`): activities run in parallel, and the orchestrator joins their results.
- **Sleeps on a durable timer** (`timer_wait`): the instance stays `Running` until the timer fires, with no request from the client.
- **Waits for an external event** (`approval_gate`): the instance waits for the `Approval` event, raced against a durable timer, and sets a custom status while it waits.
- **Starts orchestrations by itself**: the `scheduled_start` timer function starts a `hello_sequence` orchestration when the host starts and then every minute, so that the function app is never idle.
- **Is managed over HTTP**: the sample reads the status of the instances, queries them, terminates one and purges it through the management API.
- **Keeps its task hub in the storage account of the function app**: see [Storage Contents](#storage-contents).

## Architecture

The following diagram shows the resources the sample deploys, and how a client, the Durable Functions extension and the task hub work together:

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 50, "rankSpacing": 70}}}%%
flowchart LR
    client((Client))

    subgraph plan["App Service plan (Linux, B1)"]
        direction TB
        subgraph functionapp["Function App (Python)"]
            direction TB
            starter["start (HTTP)<br/>scheduled_start (timer)"]
            orchestrators["Orchestrators<br/>hello_sequence · fan_out_fan_in<br/>timer_wait · approval_gate"]
            activities["Activities<br/>say_hello · square_number"]
            extension["Durable Functions extension<br/>/runtime/webhooks/durabletask"]
        end
    end

    subgraph storage["Storage account (task hub)"]
        direction TB
        queues["Queues<br/>control · work items"]
        tables["Tables<br/>Instances · History"]
        containers["Containers<br/>leases · app lease"]
    end

    insights["Application Insights<br/>workspace-based"]
    workspace[("Log Analytics<br/>workspace")]
    insights -->|"stores its telemetry in"| workspace

    client -->|"1: POST /api/start/{orchestrator}"| starter
    starter -->|"2: starts"| extension
    extension -->|"3: 202 + status links"| client
    client -->|"4: GET status · POST event<br/>POST terminate · DELETE purge"| extension
    extension <-->|"state of every instance"| storage
    extension -->|"schedules"| orchestrators
    orchestrators -->|"call"| activities
    functionapp -->|"requests · traces · errors"| insights
    functionapp -. "diagnostic settings:<br/>resource logs · platform metrics" .-> workspace
    storage -. "diagnostic settings:<br/>logs · metrics" .-> workspace
    plan -. "platform metrics" .-> workspace

    style plan fill:#ffffff,stroke:#999999,color:#333333
    style functionapp fill:#ffffff,stroke:#999999,color:#333333
    style storage fill:#ffffff,stroke:#999999,color:#333333
```

The life of an orchestration: the client posts to `/api/start/{orchestrator}` → the `start` function asks the Durable Functions extension to schedule the orchestrator → the extension writes the instance to the task hub in the storage account and answers `202` with the status, event, terminate, purge, restart, suspend and resume links → the client follows the links, which name the host the client called, the task hub, the connection and the `durabletask_extension` system key as the `code` query parameter → the extension runs the orchestrator, which calls activities, timers and external events, and records every step in the history table.

The functions use the [Python v2 programming model](https://learn.microsoft.com/en-us/azure/azure-functions/functions-reference-python) with the [Durable Functions Python SDK](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview?tabs=python) (`azure-functions-durable`). They run on Python 3.13, on a Linux App Service plan of the Basic (B1) tier with Always On turned on, so that the timer trigger and the polling of the task hub keep running. For monitoring, the sample adds:

- **Azure Application Insights**: Collects the invocations and the log records of the functions and of the Functions host, and the exceptions the functions log. See [Application Insights](#application-insights).
- **Azure Log Analytics Workspace**: Stores the telemetry of Application Insights, and the logs and metrics that the diagnostic settings of the function app, its App Service plan, the storage account and its blob, queue and table services, and the workspace itself send to it. See [Logs and metrics](#logs-and-metrics).

The code is in `src/function_app.py`, and the [Durable Functions extension](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings) comes from the extension bundle that `host.json` declares, not from a package you install by hand.

## Azure Functions Triggers and Bindings

### Triggers Used

| Trigger Type | Function | Description |
| ------------ | -------- | ----------- |
| [HttpTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/functions-bindings-http-webhook-trigger) | `start` | POST endpoint, the HTTP starter: `/api/start/{orchestrator}` |
| [TimerTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/functions-bindings-timer) | `scheduled_start` | Starts a `hello_sequence` orchestration when the host starts and then every minute |
| [OrchestrationTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-trigger) | `hello_sequence`, `fan_out_fan_in`, `timer_wait`, `approval_gate` | The orchestrator functions |
| [ActivityTrigger](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#activity-trigger) | `say_hello`, `square_number` | The activity functions the orchestrators call |

### Bindings Used

| Binding Type | Usage | Description |
| ------------ | ----- | ----------- |
| [Durable client](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-bindings#orchestration-client) | `start`, `scheduled_start` | Starts orchestrations and builds the check-status response |

## Function Details

This section describes individual functions used in the sample. For more information, see [Azure Functions Methods Documentation](./METHODS.md).

### 1. start
- **Route**: `POST /api/start/{orchestrator}`
- **Input**: the name of the orchestrator in the path, an optional JSON body as the input of the orchestration and an optional `instanceId` query parameter
- **Output**: `202 Accepted` with the check-status response: `id`, `statusQueryGetUri`, `sendEventPostUri`, `terminatePostUri`, `purgeHistoryDeleteUri`, `restartPostUri`, `suspendPostUri` and `resumePostUri`

### 2. scheduled_start (Timer Function)
- **Schedule**: the `TIMER_SCHEDULE` app setting, every minute by default, and once when the host starts
- **Purpose**: starts a `hello_sequence` orchestration, which keeps the telemetry flowing with no client

### 3. hello_sequence
- **Pattern**: function chaining
- **Output**: `["Hello Tokyo!", "Hello Seattle!", "Hello London!"]`, from three calls of `say_hello`

### 4. fan_out_fan_in
- **Pattern**: fan-out/fan-in
- **Input**: an integer `n`
- **Output**: `{"results": [1, 4, 9, 16, 25], "total": 55}` for `n` equal to 5, from `n` parallel calls of `square_number`

### 5. timer_wait
- **Pattern**: durable timer
- **Input**: the seconds to sleep
- **Output**: `"timer-fired"`

### 6. approval_gate
- **Pattern**: human interaction, external events and timeouts
- **Input**: `{"timeout_seconds": 300}`
- **Custom status**: `"waiting-for-approval"` while the orchestrator waits
- **Output**: `{"outcome": "approved", "payload": <event data>}` when the `Approval` event arrives first, and `{"outcome": "timed-out"}` when the timer does

## Orchestration Data Model

The orchestrations exchange JSON documents. A client reads the status document of an instance (`instanceId`, `name`, `runtimeStatus`, `input`, `customStatus`, `output`, `createdTime`, `lastUpdatedTime`, and with `showHistory=true` the `historyEvents`) at the `statusQueryGetUri` link, whose `runtimeStatus` is `Pending`, `Running`, `Suspended`, `Completed`, `Failed` or `Terminated`. See [Data Models](./METHODS.md#data-models).

### Configuration

The sample uses the following settings, in `local.settings.json` and as app settings:

```json
{
  "AzureWebJobsStorage": "Storage account connection string",
  "TASK_HUB_NAME": "DurableSampleHub",
  "TIMER_SCHEDULE": "0 */1 * * * *"
}
```

`host.json` names the task hub with `"hubName": "%TASK_HUB_NAME%"`. Without a `hubName` the task hub is named after the function app. The storage account that `AzureWebJobsStorage` names holds the task hub.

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
- [jq](https://jqlang.org/) is a JSON processor for scripting.
- [zip](https://infozip.sourceforge.net/) packages the code of the functions.
- [curl](https://curl.se/) calls the HTTP starter and the management API of the extension.
- [Azure Storage Explorer](https://learn.microsoft.com/en-us/azure/storage/storage-explorer/vs-azure-tools-storage-manage-with-storage-explorer) for viewing the task hub in the storage account.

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

> [!NOTE]
> The first time you run Azure Functions on LocalStack for Azure, the emulator downloads a ZIP archive of the selected version of the [Azure Functions Core Tools](https://github.com/Azure/azure-functions-core-tools/tags) to build the container image that hosts your functions. By default, version 4.15.1 is used (4.13.0 on an arm64 host). You can override this by setting the `LS_AZURE_FUNCTIONS_CORE_TOOLS_VERSION` environment variable on the emulator. The archive is large (over 500 MB), so the initial download may take several minutes. Subsequent runs will use the cached copy.

> [!NOTE]
> The Durable Functions extension holds the task hub with a lease on the storage account: a function app that is deployed again on the same task hub and storage account can wait for minutes, up to the acquire interval of the extension, before it runs work. Give each function app its own task hub name or storage account, as the deployments of the sample do by deriving every name from `PREFIX` and `SUFFIX`.

## Test

Use the [call-http-triggers.sh](./scripts/call-http-triggers.sh) script to run the demo of the sample: it starts orchestrations through the HTTP starter, follows the status links that the `202` response returns, and checks the output of each one:

1. **An activity chain** (`hello_sequence`), started through the default hostname `<function-app-name>.azurewebsites.azure.localhost.localstack.cloud:4566`, through the IP address of the container of the function app, and through the host port mapped to the container's port: the check-status links of each name the address the request came to. The script skips an address, with a note, when the machine it runs on cannot connect to it at all (the Docker daemon runs on another machine): the demo has already run through the hostname.
2. **Fan-out/fan-in** (`fan_out_fan_in`): five parallel activities, joined into `{"results": [1, 4, 9, 16, 25], "total": 55}`, with the `TaskScheduled` and `TaskCompleted` events of the history.
3. **A durable timer** (`timer_wait`): the instance is `Pending` or `Running` right after the start and completes five seconds later with `"timer-fired"`.
4. **An external event** (`approval_gate`): the instance reaches `Running` with the custom status `waiting-for-approval`, the script posts the `Approval` event to the `sendEventPostUri` link, and the instance completes with `approved` and the payload of the event.
5. **A timeout** (`approval_gate`): with a timeout of five seconds and no event, the timer wins and the instance completes with `timed-out`.
6. **The management API**: the script queries the running instances, terminates a waiting instance through the `terminatePostUri` link (its status becomes `Terminated`, with the reason as output), and purges it through the `purgeHistoryDeleteUri` link, after which its status answers `404`.

You can start an orchestration yourself and follow its links:

```bash
curl -s -X POST "http://<function-app-name>.azurewebsites.azure.localhost.localstack.cloud:4566/api/start/hello_sequence" | jq .

# Read the status of the instance: 202 while it runs, 200 once it is done
curl -s "<statusQueryGetUri>" | jq .
```

On Azure, where the function app runs in no container on your machine, the script calls the functions on its default host name over HTTPS instead. The starter is anonymous, and the links carry the system key of the extension.

## Application Insights

The function app sends its telemetry to `<prefix>-insights-<suffix>`, a workspace-based [Application Insights](https://learn.microsoft.com/en-us/azure/azure-monitor/app/app-insights-overview) resource that stores it in the `<prefix>-log-analytics-<suffix>` [Log Analytics workspace](https://learn.microsoft.com/en-us/azure/azure-monitor/logs/log-analytics-workspace-overview). The `APPLICATIONINSIGHTS_CONNECTION_STRING` app setting holds the connection string of the resource: the Azure CLI script passes `--app-insights <prefix>-insights-<suffix>` to `az functionapp create`, which sets it, and the Bicep and Terraform modules set it themselves. The app uses [OpenTelemetry with Azure Functions](https://learn.microsoft.com/en-us/azure/azure-functions/opentelemetry-howto):

- `host.json` sets `"telemetryMode": "OpenTelemetry"`, so that the Functions host exports its own telemetry through OpenTelemetry.
- `requirements.txt` adds `azure-monitor-opentelemetry`, and the `PYTHON_APPLICATIONINSIGHTS_ENABLE_TELEMETRY` app setting, set to `true`, has the Python worker send the telemetry of the functions itself, instead of the host forwarding its log records.
- The `PYTHON_APPLICATIONINSIGHTS_LOGGER_NAME` app setting, set to `function_app`, has the worker send the records of the functions' logger only. Without it the worker sends the records of every logger, its own and the OpenTelemetry exporter's HTTP requests included.

The workspace keeps the telemetry in these tables:

| Table | What the function app sends |
| ----- | --------------------------- |
| `AppRequests` | The invocations of the functions: the `scheduled_start` timer function, which runs when the host starts and then every minute, the `start` function, and the orchestrator and activity functions that the extension runs |
| `AppTraces` | The log records of the functions and of the Functions host, such as `The timer started orchestration <id> of [hello_sequence]` and `Greeting [Tokyo]` |
| `AppExceptions` | The exceptions the functions log with their stack trace |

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

The functions log a trace when they start an orchestration (`Started orchestration <id> of <orchestrator>`, `The timer started orchestration <id> of [hello_sequence]`) and when an activity runs (`Greeting [Tokyo]`, `Squaring [3]`). [`scripts/query-telemetry.sh`](./scripts/query-telemetry.sh) waits for the traces of the orchestrations that the timer function starts.

To query the telemetry yourself, open the `<prefix>-insights-<suffix>` Application Insights resource and select **Logs** under **Monitoring**:

- On Azure, open the resource in the [Azure portal](https://portal.azure.com).
- On the emulator, open the emulated Azure portal at `http://localhost:4566/_localstack/portal/` (see [Azure Portal Emulator](https://docs.localstack.cloud/azure/developer-tools/portal/)) and select **Sign in**: the sign-in is a mock and asks for no credentials. Then select **Resource groups**, `local-rg`, the `local-insights-test` resource and **Logs**.

Type a query in the [Kusto Query Language](https://docs.localstack.cloud/azure/developer-tools/kusto-query-language/) (KQL) and select **Run**. The Logs page of an Application Insights resource reads the classic Application Insights tables, which hold the same records as the tables of the Log Analytics workspace under other names:

| Application Insights | Log Analytics workspace | Records |
| -------------------- | ----------------------- | ------- |
| `requests` | `AppRequests` | The invocations of the functions |
| `traces` | `AppTraces` | The records of the loggers |
| `exceptions` | `AppExceptions` | The exceptions logged, with their stack trace |

Their columns are renamed too, for example `timestamp` (`TimeGenerated`), `name` (`Name`), `success` (`Success`), `duration` (`DurationMs`), `resultCode` (`ResultCode`), `severityLevel` (`SeverityLevel`) and `message` (`Message`). To run the queries below on the workspace, with its **Logs** page or `az monitor log-analytics query`, use the names in parentheses. The invocations of the functions, per function:

```kusto
requests
| where timestamp > ago(1h)
| summarize Invocations = count(), Failed = countif(success == false) by name
| order by name asc
```

The orchestrations the timer started, from the traces:

```kusto
traces
| where timestamp > ago(1h) and message startswith "The timer started orchestration"
| project timestamp, message
| order by timestamp desc
```

## Logs and metrics

Each resource that offers [diagnostic settings](https://learn.microsoft.com/en-us/azure/azure-monitor/data-collection/diagnostic-settings) has one named `default` that sends its resource logs and its platform metrics to the same workspace:

| Resource | Log categories | Tables in the workspace | What the function app leaves there |
| -------- | -------------- | ----------------------- | ---------------------------------- |
| Function App | `FunctionAppLogs` | `FunctionAppLogs` | The records the Functions host writes when an invocation of a function starts and completes, whose category names the function (`Function.scheduled_start`, `Function.hello_sequence`) |
| App Service plan | None: metrics only | `AzureMetrics` | The CPU and memory use of its instances |
| Storage account | None: metrics only | `AzureMetrics` | The transactions of the account |
| Blob, queue and table services | `StorageRead`, `StorageWrite`, `StorageDelete` | `StorageBlobLogs`, `StorageQueueLogs`, `StorageTableLogs`, `AzureMetrics` | Each request to the blobs, the queues and the tables: the Durable Functions extension polls the queues of the task hub and writes its instances and history, all with the account key (`AccountKey`), and the Functions host keeps its own data there too |
| Log Analytics workspace | `Audit` | `LAQueryLogs`, `AzureMetrics` | The queries run on the workspace, such as the ones of the scripts below |

The Application Insights resource has no diagnostic setting: its telemetry is already in the workspace it's based on, and a diagnostic setting of a workspace-based Application Insights resource [can't send to that workspace](https://learn.microsoft.com/en-us/azure/azure-monitor/app/export-telemetry#diagnostic-settings-based-export).

A few queries to try:

```kusto
// The records of the invocations of the timer function
FunctionAppLogs
| where Category == "Function.scheduled_start"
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

[`scripts/query-logs-and-metrics.sh`](./scripts/query-logs-and-metrics.sh) does all of this in one go: it lists the diagnostic settings of every resource, reads the invocation records, the requests to the blobs, the queues and the tables, the exported platform metrics and the audit records of the queries until their records arrive, and prints the executions of the function app and the transactions of the storage account from the metrics API. It exits with a non-zero code when a query still lacks its records after `RETRY_COUNT` attempts.

### Delivery times

On the emulator the records are queryable within seconds, and the platform metrics (`AzureMetrics`) once their one-minute window is over. On Azure the telemetry of Application Insights takes a few minutes, and the first records of a new diagnostic setting can take [up to 90 minutes](https://learn.microsoft.com/en-us/azure/azure-monitor/data-collection/diagnostic-settings#expected-latency-after-creating-a-diagnostic-setting): run the queries again later, or raise `RETRY_COUNT` for the scripts. The exported platform metrics (`AzureMetrics`) are the exception: Azure exports them late and irregularly, so on Azure `query-logs-and-metrics.sh` reads them once, shows those that arrived and notes how many are still missing, without failing.

## Storage Contents

The task hub of the Durable Functions extension is not in the function app: it lives in the storage account that `AzureWebJobsStorage` names, which the extension creates and reads through the storage service of the emulator. For the task hub `DurableSampleHub` it holds:

| Kind | Name | What it holds |
| ---- | ---- | ------------- |
| Queues | `durablesamplehub-control-00` to `durablesamplehub-control-03` | The messages of the orchestrator instances, partitioned by instance id |
| Queue | `durablesamplehub-workitems` | The work items of the activities |
| Tables | `DurableSampleHubInstances` | The current state of every instance: status, input, output and custom status |
| Tables | `DurableSampleHubHistory` | The history events of every instance, such as `ExecutionStarted`, `TaskScheduled`, `TimerCreated` and `ExecutionCompleted` |
| Tables | `DurableSampleHubPartitions` | The ownership of the control queues |
| Containers | `durablesamplehub-leases`, `durablesamplehub-applease`, `durablesamplehub-appleaseinfo` | The leases of the partitions and of the app |

You can read them with the [`validate.sh`](./scripts/validate.sh) script, which lists the containers, queues and tables of the storage account, or with [Azure Storage Explorer](https://learn.microsoft.com/en-us/azure/storage/storage-explorer/vs-azure-tools-storage-manage-with-storage-explorer): expand **Emulator & Attached**, right-click **Storage Accounts**, select **Connect to Azure Storage...** and enter the name of the emulated storage account and the published ports.

> [!TIP]
> When sending commands to an emulated storage account, make sure to use the primary key generated by the emulator itself. For convenience, if you're connecting to the storage account directly with Azure Storage Explorer, you can use the default Azurite password. For more details, see [Connect to Azurite with SDKs and tools](https://learn.microsoft.com/en-us/azure/storage/common/storage-connect-azurite).

The `<hub>Instances` table is where an orchestration's status is read from: a purged instance (`DELETE` on `purgeHistoryDeleteUri`) leaves no row in it and none in the history table.

## References

Explore the following resources to deepen your understanding of Durable Functions, Azure Functions, LocalStack for Azure, and the storage services that hold the task hub:

### Azure Documentation

- [Azure Functions Documentation](https://docs.microsoft.com/en-us/azure/azure-functions/)
- [Azure Functions Python developer guide](https://learn.microsoft.com/en-us/azure/azure-functions/functions-reference-python)
- [Durable Functions Python SDK](https://github.com/Azure/azure-functions-durable-python)
- [Durable Functions overview](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview)
- [Durable Functions application patterns](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-overview#application-patterns)
- [Durable Functions HTTP API reference](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-http-api)
- [Durable Functions task hubs](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-task-hubs)
- [Durable Functions timers](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-timers)
- [Durable Functions external events](https://learn.microsoft.com/en-us/azure/azure-functions/durable/durable-functions-external-events)
- [Azure Functions Triggers and Bindings](https://docs.microsoft.com/en-us/azure/azure-functions/functions-triggers-bindings)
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
