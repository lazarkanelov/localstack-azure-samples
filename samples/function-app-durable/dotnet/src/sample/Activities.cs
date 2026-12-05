using Microsoft.Azure.Functions.Worker;
using Microsoft.DurableTask;
using Microsoft.Extensions.Logging;

namespace LocalStack.Azure.Samples;

/// <summary>
/// The activities that the orchestrators call.
/// </summary>
public class Activities(ILogger<Activities> logger)
{
    /// <summary>
    /// The activity of the chain: a greeting for a city.
    /// </summary>
    [Function("say_hello")]
    public string SayHello([ActivityTrigger] string city)
    {
        logger.LogInformation("Greeting [{City}]", city);
        return $"Hello {city}!";
    }

    /// <summary>
    /// The activity of the fan-out: the square of a number.
    /// </summary>
    [Function("square_number")]
    public int SquareNumber([ActivityTrigger] int number)
    {
        logger.LogInformation("Squaring [{Number}]", number);
        return number * number;
    }
}
