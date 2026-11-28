namespace Sunrise.WebApp;

/// <summary>What the running instance reports about itself.</summary>
public sealed record AppInfo(string Version, string Host, string Environment, DateTimeOffset StartedAt)
{
    /// <summary>
    /// APP_VERSION is baked into the image by the Dockerfile from the image tag
    /// (develop-&lt;sha&gt; or vX.Y). Running from source it falls back to "dev".
    /// </summary>
    public static AppInfo From(IConfiguration configuration, IHostEnvironment hostEnvironment) => new(
        Version: configuration["APP_VERSION"] is { Length: > 0 } version ? version : "dev",
        Host: System.Environment.MachineName,
        Environment: hostEnvironment.EnvironmentName,
        StartedAt: DateTimeOffset.UtcNow);
}
