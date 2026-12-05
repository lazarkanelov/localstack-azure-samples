using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Azure.Functions.Worker;
using Microsoft.DurableTask;

namespace LocalStack.Azure.Samples;

/// <summary>
/// The result of the fan_out_fan_in orchestration.
/// </summary>
public record FanOutResult(
    [property: JsonPropertyName("results")] int[] Results,
    [property: JsonPropertyName("total")] int Total);

/// <summary>
/// The input of the approval_gate orchestration.
/// </summary>
public record ApprovalRequest(
    [property: JsonPropertyName("timeout_seconds")] int? TimeoutSeconds);

/// <summary>
/// The result of the approval_gate orchestration: approved, with the payload of the event, or timed out.
/// </summary>
public record ApprovalResult(
    [property: JsonPropertyName("outcome")] string Outcome,
    [property: JsonPropertyName("payload"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] JsonElement? Payload = null);

/// <summary>
/// The orchestrators: one for each pattern of Durable Functions the sample demonstrates.
/// </summary>
public static class Orchestrators
{
    private static readonly string[] Cities = ["Tokyo", "Seattle", "London"];

    /// <summary>
    /// Function chaining: the output of the orchestration is the list of the greetings, in order.
    /// </summary>
    [Function("hello_sequence")]
    public static async Task<List<string>> HelloSequenceAsync([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        var greetings = new List<string>();
        foreach (var city in Cities)
        {
            greetings.Add(await context.CallActivityAsync<string>("say_hello", city));
        }

        return greetings;
    }

    /// <summary>
    /// Fan-out/fan-in: the squares of 1 to the input run in parallel and are joined into their list and their sum.
    /// </summary>
    [Function("fan_out_fan_in")]
    public static async Task<FanOutResult> FanOutFanInAsync([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        var count = context.GetInput<int>();
        var tasks = Enumerable.Range(1, count).Select(n => context.CallActivityAsync<int>("square_number", n)).ToList();
        var squares = await Task.WhenAll(tasks);
        return new FanOutResult(squares, squares.Sum());
    }

    /// <summary>
    /// A durable timer: the orchestration stays Running until the timer fires, with no request from the client.
    /// </summary>
    [Function("timer_wait")]
    public static async Task<string> TimerWaitAsync([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        var seconds = context.GetInput<int>();
        await context.CreateTimer(context.CurrentUtcDateTime.AddSeconds(seconds), CancellationToken.None);
        return "timer-fired";
    }

    /// <summary>
    /// Human interaction: wait for the external event Approval, raced against a timeout (a durable timer).
    /// </summary>
    [Function("approval_gate")]
    public static async Task<ApprovalResult> ApprovalGateAsync([OrchestrationTrigger] TaskOrchestrationContext context)
    {
        var timeoutSeconds = context.GetInput<ApprovalRequest>()?.TimeoutSeconds ?? 60;
        context.SetCustomStatus("waiting-for-approval");

        // The timer is cancelled when the event wins, or the instance would stay Running until it fires
        using var timeoutCts = new CancellationTokenSource();
        var timeout = context.CreateTimer(context.CurrentUtcDateTime.AddSeconds(timeoutSeconds), timeoutCts.Token);
        var approval = context.WaitForExternalEvent<JsonElement>("Approval");

        if (await Task.WhenAny(approval, timeout) == approval)
        {
            timeoutCts.Cancel();
            return new ApprovalResult("approved", approval.Result);
        }

        return new ApprovalResult("timed-out");
    }
}
