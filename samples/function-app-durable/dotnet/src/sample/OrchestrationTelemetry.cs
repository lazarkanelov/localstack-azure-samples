using System.Diagnostics.Metrics;
using Microsoft.Extensions.Logging;

namespace LocalStack.Azure.Samples;

/// <summary>
/// The custom telemetry of the orchestrations: a custom event for each orchestration started, and a counter of the
/// orchestrations started, by the source that started them and by orchestrator. With the connection string of an
/// Application Insights resource, the OpenTelemetry exporter of Azure Monitor sends the events to the customEvents table
/// and the counter to the customMetrics table.
/// </summary>
public static class OrchestrationTelemetry
{
    /// <summary>The name of the meter, which <c>Program.cs</c> adds to the meters the exporter sends.</summary>
    public const string MeterName = "DurableOrchestrations";

    private static readonly Meter Meter = new(MeterName);

    private static readonly Counter<long> OrchestrationsStarted = Meter.CreateCounter<long>(
        "orchestrations_started",
        unit: "{orchestration}",
        description: "The number of orchestrations started, by source and orchestrator.");

    /// <summary>Sends the OrchestrationStarted custom event and counts the orchestration in the custom metric.</summary>
    public static void TrackOrchestrationStarted(ILogger logger, string source, string orchestrator, string instanceId)
    {
        // The exporter sends a log record whose message template carries the microsoft.custom_event.name attribute as a
        // custom event named after its value, with the other attributes as its custom dimensions.
        logger.LogInformation(
            "{microsoft.custom_event.name} {orchestration.name} {orchestration.id} {orchestration.source}",
            "OrchestrationStarted",
            orchestrator,
            instanceId,
            source);
        OrchestrationsStarted.Add(
            1,
            new KeyValuePair<string, object?>("source", source),
            new KeyValuePair<string, object?>("orchestrator", orchestrator));
    }
}
