using System.Text.Json;
using System.Web;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.DurableTask;
using Microsoft.DurableTask.Client;
using Microsoft.Extensions.Logging;

namespace LocalStack.Azure.Samples;

/// <summary>
/// The functions that start orchestrations: an HTTP starter and a timer.
/// </summary>
public class Starters(ILogger<Starters> logger)
{
    /// <summary>
    /// The HTTP starter (POST /api/start/{orchestrator}). It starts the orchestrator the path names, with the JSON body
    /// as its input and the optional instanceId query parameter as its id, and answers with the check-status response:
    /// the status, event, terminate, purge, restart, suspend and resume URIs of the new instance.
    /// </summary>
    [Function("start")]
    public async Task<HttpResponseData> StartAsync(
        [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "start/{orchestrator}")] HttpRequestData request,
        [DurableClient] DurableTaskClient client,
        string orchestrator)
    {
        // The body is optional, and a body that is not JSON is no input, as in the Python version of the sample
        JsonElement? input = null;
        using (var reader = new StreamReader(request.Body))
        {
            var body = await reader.ReadToEndAsync();
            if (!string.IsNullOrWhiteSpace(body))
            {
                try
                {
                    input = JsonDocument.Parse(body).RootElement.Clone();
                }
                catch (JsonException)
                {
                    input = null;
                }
            }
        }

        var instanceId = HttpUtility.ParseQueryString(request.Url.Query)["instanceId"];
        var options = string.IsNullOrEmpty(instanceId) ? null : new StartOrchestrationOptions { InstanceId = instanceId };
        var id = await client.ScheduleNewOrchestrationInstanceAsync(orchestrator, input, options);
        logger.LogInformation("Started orchestration [{InstanceId}] of [{Orchestrator}]", id, orchestrator);
        return await client.CreateCheckStatusResponseAsync(request, id);
    }

    /// <summary>
    /// Starts a hello_sequence orchestration when the host starts and then every minute, so that the function app is
    /// never idle.
    /// </summary>
    [Function("scheduled_start")]
    public async Task ScheduledStartAsync(
        [TimerTrigger("%TIMER_SCHEDULE%", RunOnStartup = true)] TimerInfo timer,
        [DurableClient] DurableTaskClient client)
    {
        var id = await client.ScheduleNewOrchestrationInstanceAsync("hello_sequence");
        logger.LogInformation("The timer started orchestration [{InstanceId}] of [hello_sequence]", id);
    }
}
