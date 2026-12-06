using System.Text.Json;
using System.Text.Json.Serialization;

namespace LocalStack.Azure.Samples;

/// <summary>The input of the ApprovalWorkflow orchestrator: how long it waits for the Approval event.</summary>
public record ApprovalInput(
    [property: JsonPropertyName("timeout_seconds")] int TimeoutSeconds = 120);

/// <summary>The output of the FanOutFanIn orchestrator: the squares and their total.</summary>
public record FanOutFanInResult(
    [property: JsonPropertyName("results")] int[] Results,
    [property: JsonPropertyName("total")] int Total);

/// <summary>The output of the DurableTimer orchestrator.</summary>
public record DurableTimerResult(
    [property: JsonPropertyName("slept_seconds")] int SleptSeconds,
    [property: JsonPropertyName("greeting")] string Greeting);

/// <summary>The output of the ApprovalWorkflow orchestrator: approved with the payload of the event, or timed out.</summary>
public record ApprovalResult(
    [property: JsonPropertyName("outcome")] string Outcome,
    [property: JsonPropertyName("payload"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] JsonElement? Payload = null);
