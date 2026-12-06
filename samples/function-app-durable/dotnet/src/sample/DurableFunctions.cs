using System.Text.Json;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.DurableTask;
using Microsoft.DurableTask.Client;
using Microsoft.Extensions.Logging;

namespace LocalStack.Azure.Samples;

/// <summary>
/// Durable Functions on Azure Functions: an HTTP starter, orchestrators, activities, a timer and an external event.
///
/// <list type="bullet">
/// <item><c>StartOrchestration</c> (HTTP POST <c>/api/orchestrators/{functionName}</c>, Durable client binding): the HTTP
/// starter. It starts the orchestrator the path names, with the JSON body as its input, and answers 202 with the
/// check-status response, whose links are the instance status and management HTTP API of the extension (status query, send
/// event, terminate, suspend, resume, restart, purge).</item>
/// <item><c>ScheduledHello</c> (timer trigger, every minute and at startup, Durable client binding): starts the
/// <c>HelloCities</c> orchestration by itself, so that the app is busy without a caller.</item>
/// <item><c>HelloCities</c> (orchestrator): function chaining, three activity calls in a sequence.</item>
/// <item><c>FanOutFanIn</c> (orchestrator): fan-out/fan-in, an activity per number of the input in parallel and the sum of
/// the results.</item>
/// <item><c>DurableTimer</c> (orchestrator): a durable timer, then an activity.</item>
/// <item><c>ApprovalWorkflow</c> (orchestrator): an external event raced against a durable timer, the human interaction
/// pattern.</item>
/// <item><c>SayHello</c> and <c>SquareNumber</c> (activities): the work the orchestrators schedule.</item>
/// </list>
///
/// The task hub, which holds the state of every instance, lives in the storage account of the app
/// (<c>AzureWebJobsStorage</c>), as queues, tables and blob containers named after the hub of the
/// <c>TASK_HUB_NAME</c> app setting.
/// </summary>
public class DurableFunctions
{
    private static readonly string[] Cities = ["Tokyo", "Seattle", "London"];
    private const int DefaultFanOutCount = 5;
    private const int DefaultTimerSeconds = 5;

    private readonly ILogger _logger;

    public DurableFunctions(ILoggerFactory loggerFactory)
    {
        _logger = loggerFactory.CreateLogger<DurableFunctions>();
    }

    // ------------------------------------------------------------------------------------------------------------
    // Clients: the HTTP starter and the timer
    // ------------------------------------------------------------------------------------------------------------

    /// <summary>
    /// Starts the orchestrator the path names. The optional JSON body is its input, and the optional instanceId query
    /// parameter its instance id. The answer is 202 with the check-status response: its Location header and
    /// statusQueryGetUri point to the status of the instance, and the other links manage it.
    /// </summary>
    [Function("StartOrchestration")]
    public async Task<HttpResponseData> StartOrchestration(
        [HttpTrigger(AuthorizationLevel.Function, "post", Route = "orchestrators/{functionName}")] HttpRequestData req,
        [DurableClient] DurableTaskClient client,
        string functionName)
    {
        object? input = null;
        string body = await new StreamReader(req.Body).ReadToEndAsync();
        if (!string.IsNullOrWhiteSpace(body))
        {
            try
            {
                input = JsonSerializer.Deserialize<JsonElement>(body);
            }
            catch (JsonException)
            {
                _logger.LogWarning("[StartOrchestration] The body is not JSON: starting without an input.");
            }
        }

        string? requestedId = System.Web.HttpUtility.ParseQueryString(req.Url.Query)["instanceId"];
        var options = string.IsNullOrEmpty(requestedId) ? null : new StartOrchestrationOptions { InstanceId = requestedId };
        string instanceId = await client.ScheduleNewOrchestrationInstanceAsync(functionName, input, options);

        _logger.LogInformation("[StartOrchestration] Started orchestration {Orchestrator} with id = {InstanceId}.", functionName, instanceId);
        OrchestrationTelemetry.TrackOrchestrationStarted(_logger, "http", functionName, instanceId);
        return await client.CreateCheckStatusResponseAsync(req, instanceId);
    }

    /// <summary>Starts the HelloCities orchestration, every minute and when the host starts.</summary>
    [Function("ScheduledHello")]
    public async Task ScheduledHello(
        [TimerTrigger("%TIMER_SCHEDULE%", RunOnStartup = true)] TimerInfo timer,
        [DurableClient] DurableTaskClient client)
    {
        string instanceId = await client.ScheduleNewOrchestrationInstanceAsync("HelloCities");
        _logger.LogInformation("[ScheduledHello] Started orchestration HelloCities with id = {InstanceId}.", instanceId);
        OrchestrationTelemetry.TrackOrchestrationStarted(_logger, "timer", "HelloCities", instanceId);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Orchestrators
    // ------------------------------------------------------------------------------------------------------------

    /// <summary>Function chaining: calls the SayHello activity for each city, one after the other, and returns the greetings.</summary>
    [Function("HelloCities")]
    public static async Task<List<string>> HelloCities([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        var greetings = new List<string>();
        foreach (string city in Cities)
        {
            greetings.Add(await context.CallActivityAsync<string>("SayHello", city));
        }

        return greetings;
    }

    /// <summary>
    /// Fan-out/fan-in: calls the SquareNumber activity for each number from 1 to the input in parallel, waits for all of
    /// them, and returns the squares and their total.
    /// </summary>
    [Function("FanOutFanIn")]
    public static async Task<FanOutFanInResult> FanOutFanIn([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        int count = context.GetInput<int?>() ?? DefaultFanOutCount;
        var tasks = Enumerable.Range(1, count).Select(number => context.CallActivityAsync<int>("SquareNumber", number));
        int[] squares = await Task.WhenAll(tasks);
        return new FanOutFanInResult(squares, squares.Sum());
    }

    /// <summary>
    /// A durable timer: sleeps for the number of seconds of the input, then calls the SayHello activity. The orchestrator
    /// is unloaded while the timer runs.
    /// </summary>
    [Function("DurableTimer")]
    public static async Task<DurableTimerResult> DurableTimer([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        int seconds = context.GetInput<int?>() ?? DefaultTimerSeconds;
        context.SetCustomStatus("sleeping");
        await context.CreateTimer(context.CurrentUtcDateTime.AddSeconds(seconds), CancellationToken.None);
        context.SetCustomStatus("awake");
        string greeting = await context.CallActivityAsync<string>("SayHello", "Timer");
        return new DurableTimerResult(seconds, greeting);
    }

    /// <summary>
    /// Human interaction: waits for the Approval external event, raced against a durable timer. The input is
    /// {"timeout_seconds": n}. Raise the event with the sendEventPostUri link of the check-status response.
    /// </summary>
    [Function("ApprovalWorkflow")]
    public static async Task<ApprovalResult> ApprovalWorkflow([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        ApprovalInput input = context.GetInput<ApprovalInput>() ?? new ApprovalInput();
        context.SetCustomStatus("waiting-for-approval");

        using var timerCancellation = new CancellationTokenSource();
        Task<JsonElement> approval = context.WaitForExternalEvent<JsonElement>("Approval");
        Task timeout = context.CreateTimer(context.CurrentUtcDateTime.AddSeconds(input.TimeoutSeconds), timerCancellation.Token);

        Task winner = await Task.WhenAny(approval, timeout);
        if (winner == approval)
        {
            // The timer is cancelled, or the instance would stay Running until it fires
            timerCancellation.Cancel();
            return new ApprovalResult("approved", approval.Result);
        }

        return new ApprovalResult("timed-out");
    }

    // ------------------------------------------------------------------------------------------------------------
    // Activities
    // ------------------------------------------------------------------------------------------------------------

    /// <summary>Greets a name.</summary>
    [Function("SayHello")]
    public string SayHello([ActivityTrigger] string name)
    {
        _logger.LogInformation("[SayHello] Saying hello to {Name}.", name);
        return $"Hello {name}!";
    }

    /// <summary>Squares a number.</summary>
    [Function("SquareNumber")]
    public int SquareNumber([ActivityTrigger] int number)
    {
        _logger.LogInformation("[SquareNumber] Squaring {Number}.", number);
        return number * number;
    }
}
